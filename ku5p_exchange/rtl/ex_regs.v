`timescale 1ns / 1ps
// ku5p_exchange trading registers, BAR0 0xE00..0xFFC (ku5p_exchange/README.md), and the core-side
// control: CTRL messages into the engine stream, the SNAP_MS snapshot timer, the 100 ms stats
// record, the counters.
//
// user_clk side (the PCIe register bus, 1-cycle reads like spi_regs):
//   - RW registers are kept here; reads never depend on the core clock or the engine:
//     LOG_COUNT / LOG_DATA come from the logger's user-clock side, LOG_SEQ through a continuous
//     Gray crossing, everything else from shadows refreshed every 2^12 core cycles (26 us). If the
//     shadows stop arriving for ~1 ms (core clock not running) those reads return 0xDEADBEEF.
//   - every write to a RW/WO register in 0xE00..0xFFC crosses to the core (16-entry async FIFO)
//     and is logged there (kind 0x20 code 0x0100, peer_ip = offset, aux = value) after it took
//     effect; RO / reserved offsets are ignored and not logged.
// core side:
//   - CLEAR ("CLR!") -> CTRL 'K'; BAND_BASE[s] -> 'B' (sym @4, base @12); HALT[s] -> 'H' (sym @4,
//     byte 1 = 1 if the value is nonzero); SNAP_MS timer -> 'S'. CTRL messages queue in a 16-entry
//     FIFO in front of the merge (which never drops them). A snapshot tick with the queue full is
//     skipped.
//   - applied band bases / halts follow the engine's state records (0x20 codes 2 and 3) on the
//     tapped log stream, so BAND_BASE / HALT reads show what the engine applied.
//   - stats record (kind 0x40 code 1) every 100 ms.
`default_nettype none
module ex_regs (
    // ---- user_clk ----
    input  wire         uclk, urst,
    input  wire         req, we,
    input  wire [11:2]  addr,
    input  wire [31:0]  wdata,
    output wire [31:0]  rdata,                  // valid the cycle after req; 0 outside 0xE00..0xFFC
    output wire         log_rd_count, log_rd_data,
    input  wire [31:0]  log_rdata,
    output wire         log_clear_u,             // LOG_CLEAR, user side (the logger starts draining)
    input  wire [4*256-1:0] port_st,            // ku5p_10g per-lane MAC counters (user_clk): bad FCS
    // ---- core clock ----
    input  wire         clk, rst,
    input  wire [63:0]  now_cyc,
    // CTRL messages to the merge
    output wire         c_valid,
    output wire [255:0] c_msg,
    input  wire         c_ready,
    // log: register-write and stats records (port), LOG_CLEAR to the logger
    output reg          lg_push = 1'b0,
    output reg  [511:0] lg_rec = 512'd0,
    input  wire         lg_room,
    output reg          log_clr_v = 1'b0,
    output reg  [511:0] log_clr_rec = 512'd0,
    output reg  [8:0]   kind_en = 9'h1FF,
    input  wire [31:0]  log_drops, log_seq,
    // engine state records seen on the tap (to follow band / halt)
    input  wire         st_v,
    input  wire [511:0] st_rec,
    // configuration to the back end
    output reg  [4*97-1:0] md_dst = 0,
    // counters: event pulses
    input  wire         c_oe_in, c_acc, c_rej, c_fill, c_canc, c_md, c_rest_inc, c_rest_dec,
    input  wire [3:0]   c_rej_i,
    input  wire         c_in_drop,
    input  wire [3:0]   c_lane_rx, c_lane_tx, c_lane_drop,
    input  wire [3:0]   c_tx_abort,       // per lane: a TX frame ended early by the cut-through gate
    input  wire         c_dg_in, c_dg_out,
    input  wire [4:0]   sessions,
    input  wire [31:0]  md_seq,
    input  wire [7:0]   epoch
);
    `include "ex_defs.vh"

    // ======================= user side =======================
    localparam [31:0] MAGIC = 32'h45584348;
    // reset MD destinations (README): lane 1 -> K7 SFP A, lane 2 -> zlab ens6
    localparam [96:0] DST1 = {1'b1, 48'h024B3700006E, 32'h0A140001, 16'd9100};
    localparam [96:0] DST2 = {1'b1, 48'h248A076E19B0, 32'h0A1E0002, 16'd9100};
    localparam [96:0] DST0 = {1'b0, 48'd0, 32'd0, 16'd9100};
    localparam [96:0] DST3 = {1'b0, 48'd0, 32'd0, 16'd9100};
    reg  [31:0] rdata_r = 32'd0;
    reg         log_q = 1'b0;                // the previous cycle was a LOG_COUNT / LOG_DATA read
    // the logger's read data is valid the cycle after its strobe, like ours
    assign rdata = log_q ? log_rdata : rdata_r;
    reg  [8:0]  u_logctrl = 9'h1FF;
    reg  [31:0] u_snap = 32'd1;
    reg  [4*97-1:0] u_dst = {DST3, DST2, DST1, DST0};

    wire [11:0] off = {addr, 2'b00};
    wire        tr  = off[11:9] == 3'b111;                       // 0xE00..0xFFC
    // RW / WO registers (logged on write)
    wire w_logctrl = off == 12'hE0C, w_clear = off == 12'hE10, w_snap = off == 12'hE14;
    wire w_band = off[11:6] == 6'b1110_01 && off[3:0] == 4'h0;   // 0xE40 + 0x10 s
    wire w_halt = off[11:6] == 6'b1110_01 && off[3:0] == 4'h4;
    wire w_dst  = off[11:6] == 6'b1110_10;                       // 0xE80..0xEBC
    wire w_log  = tr & we & (w_logctrl | w_clear | w_snap | w_band | w_halt | w_dst);
    assign log_clear_u = req & we & w_logctrl & wdata[31];
    assign log_rd_count = req & ~we & (off == 12'hE00);
    assign log_rd_data  = req & ~we & (off == 12'hE04);

    // write events to the core
    wire wf_full, wf_wbusy, wf_empty, wf_rbusy;  wire [43:0] wf_q;  wire wf_rd;
    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("distributed"), .FIFO_WRITE_DEPTH(16), .WRITE_DATA_WIDTH(44), .READ_DATA_WIDTH(44),
        .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .USE_ADV_FEATURES("0000"), .CDC_SYNC_STAGES(2),
        .ECC_MODE("no_ecc"), .RELATED_CLOCKS(0), .DOUT_RESET_VALUE("0"), .FULL_RESET_VALUE(0),
        .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(10), .RD_DATA_COUNT_WIDTH(5), .WR_DATA_COUNT_WIDTH(5),
        .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0)
    ) wf (
        .wr_clk(uclk), .rst(urst), .wr_en(req & w_log & ~wf_full & ~wf_wbusy), .din({off, wdata}),
        .full(wf_full), .wr_rst_busy(wf_wbusy),
        .rd_clk(clk), .rd_en(wf_rd), .dout(wf_q), .empty(wf_empty), .rd_rst_busy(wf_rbusy),
        .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
        .overflow(), .prog_full(), .wr_data_count(), .almost_full(), .wr_ack(), .underflow(), .prog_empty(),
        .almost_empty(), .data_valid(), .sbiterr(), .dbiterr(), .rd_data_count()
    );

    // shadows from the core (toggle handshake), and the liveness timeout
    localparam integer NSH = 48;                 // 32-bit words
    wire [32*NSH-1:0] sh_c;
    reg  [32*NSH-1:0] sh_u = 0;
    reg               sh_t = 1'b0;               // core side toggle
    (* ASYNC_REG = "TRUE" *) reg [2:0] sh_s = 3'd0;
    reg  [17:0]       alive = 18'd0;             // user cycles since the last shadow (250 MHz: 1 ms = 250000)
    wire              dead = alive[17] & alive[16];   // > ~196k cycles, ~0.8 ms
    wire [31:0] seq_u;
    xpm_cdc_gray #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(0), .REG_OUTPUT(1), .SIM_ASSERT_CHK(0),
                   .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(32))
        seq_cdc (.src_clk(clk), .src_in_bin(log_seq), .dest_clk(uclk), .dest_out_bin(seq_u));
    function [31:0] S(input integer i); S = sh_u[32*i +: 32]; endfunction
    integer z;
    always @(posedge uclk) begin
        sh_s <= {sh_s[1:0], sh_t};
        if (sh_s[2] != sh_s[1]) begin sh_u <= sh_c; alive <= 18'd0; end
        else if (!dead) alive <= alive + 1'b1;
        // writes
        if (req && we && tr) begin
            if (w_logctrl) u_logctrl <= wdata[8:0];
            if (w_snap)    u_snap <= (wdata > 32'd1000) ? 32'd1000 : wdata;
            if (w_dst) case (off[3:2])
                2'd0: u_dst[97*off[5:4] + 16 +: 32] <= wdata;                      // IP
                2'd1: u_dst[97*off[5:4] + 48 +: 32] <= wdata;                      // MAC[31:0]
                2'd2: begin u_dst[97*off[5:4] + 80 +: 16] <= wdata[15:0];          // MAC[47:32]
                            u_dst[97*off[5:4] + 96] <= wdata[31]; end              // enable
                2'd3: u_dst[97*off[5:4] +: 16] <= wdata[15:0];                     // port
            endcase
        end
        // reads
        rdata_r <= 32'd0;
        log_q <= req & ~we & (off == 12'hE00 || off == 12'hE04);
        if (req && !we && tr) begin
            if (off == 12'hE00 || off == 12'hE04) rdata_r <= 32'd0;
            else if (off == 12'hE34) rdata_r <= seq_u;
            else if (off == 12'hE0C) rdata_r <= {23'd0, u_logctrl};
            else if (off == 12'hE14) rdata_r <= u_snap;
            else if (off == 12'hE28) rdata_r <= MAGIC;
            else if (w_dst) case (off[3:2])
                2'd0: rdata_r <= u_dst[97*off[5:4] + 16 +: 32];
                2'd1: rdata_r <= u_dst[97*off[5:4] + 48 +: 32];
                2'd2: rdata_r <= {u_dst[97*off[5:4] + 96], 15'd0, u_dst[97*off[5:4] + 80 +: 16]};
                2'd3: rdata_r <= {16'd0, u_dst[97*off[5:4] +: 16]};
            endcase
            else if (dead && (off == 12'hE08 || off == 12'hE38 || w_band || w_halt || off[11:8] == 4'hF))
                rdata_r <= 32'hDEADBEEF;
            else if (off == 12'hE08) rdata_r <= S(0);                           // LOG_DROPS
            else if (off == 12'hE38) rdata_r <= S(1);                           // EPOCH
            else if (w_band) rdata_r <= S(2 + off[5:4]);                        // applied base
            else if (w_halt) rdata_r <= S(6 + off[5:4]);                        // applied halt
            else if (off[11:8] == 4'hF && off[7:6] == 2'b00 && off[5:2] <= 4'd9) rdata_r <= S(10 + off[5:2]);  // 0xF00..0xF24
            else if (off[11:6] == 6'b1111_01) begin                           // 0xF40 + 0x10 l: RX TX DROP FCS
                // RX / TX frames and bad FCS: the lane MAC's own counters (user clock); DROP: shell
                case (off[3:2])
                    2'd0: rdata_r <= port_st[256*off[5:4] +: 32];          // RX_GOOD
                    2'd1: rdata_r <= port_st[256*off[5:4] + 224 +: 32];    // TX_FRAMES
                    2'd2: rdata_r <= S(22 + 3*off[5:4]);
                    2'd3: rdata_r <= port_st[256*off[5:4] + 32 +: 32];     // RX_BAD_FCS
                endcase
            end
            else if (off[11:6] == 6'b1111_10 && off[5:2] <= 4'd8) rdata_r <= S(32 + off[5:2]);   // 0xF80 + 4 i
            else if (off == 12'hF28) rdata_r <= S(41);                                          // CNT_TX_ABORT
        end
        if (urst) begin
            u_logctrl <= 9'h1FF;  u_snap <= 32'd1;  u_dst <= {DST3, DST2, DST1, DST0};  alive <= 18'd0;
        end
    end

    // quasi-static configuration into the core
    (* ASYNC_REG = "TRUE" *) reg [4*97-1:0] dst_s1 = 0;
    (* ASYNC_REG = "TRUE" *) reg [31:0] snap_s1 = 32'd1, snap_s2 = 32'd1;
    always @(posedge clk) begin
        dst_s1 <= u_dst;  md_dst <= dst_s1;
        snap_s1 <= u_snap;  snap_s2 <= snap_s1;
    end

    // ======================= core side =======================
    // CTRL queue
    reg         cq_push = 1'b0;  reg [255:0] cq_d = 256'd0;  wire cq_room, cq_v;  wire [255:0] cq_q;
    ex_lfifo #(.W(256), .AW(4)) cq (.clk(clk), .rst(rst), .push(cq_push), .d(cq_d), .room(cq_room),
        .valid(cq_v), .q(cq_q), .pop(c_ready & cq_v));
    assign c_valid = cq_v;
    assign c_msg   = cq_q;

    // counters
    reg [31:0] n_oe_in = 0, n_acc = 0, n_rej = 0, n_fill = 0, n_canc = 0, n_rest = 0, n_md = 0, n_indrop = 0;
    reg [31:0] n_rej_i [0:8];
    reg [31:0] n_lrx [0:3], n_ltx [0:3], n_ldrop [0:3];
    reg [31:0] n_dgin = 0, n_dgout = 0, n_drops_all = 0, n_txabort = 0;
    reg [31:0] band_app [0:3];
    reg        halt_app [0:3];
    initial begin
        for (z = 0; z < 9; z = z + 1) n_rej_i[z] = 0;
        for (z = 0; z < 4; z = z + 1) begin n_lrx[z] = 0; n_ltx[z] = 0; n_ldrop[z] = 0; band_app[z] = 32'd10000; halt_app[z] = 1'b0; end
    end

    reg         st_snap_pend = 1'b0, stats_pend = 1'b0;
    // write events from the user side
    assign wf_rd = ~wf_empty & ~wf_rbusy & ~log_clr_v & cq_room & lg_room & ~st_snap_pend & ~stats_pend;
    wire [11:0] w_off = wf_q[43:32];
    wire [31:0] w_val = wf_q[31:0];
    reg  [17:0] tick = 18'd0;                   // core cycles in the current ms (156250)
    reg  [9:0]  ms = 10'd0;                     // ms since the last snapshot
    reg  [6:0]  ms100 = 7'd0;                   // ms since the last stats record
    reg  [11:0] shc = 12'd0;
    reg  [32*NSH-1:0] sh_r = 0;
    assign sh_c = sh_r;

    always @(posedge clk) begin
        cq_push <= 1'b0;  lg_push <= 1'b0;  log_clr_v <= 1'b0;
        // ---- register writes: effect, then the record ----
        if (wf_rd) begin
            if (w_off == 12'hE0C) begin
                kind_en <= w_val[8:0];
                if (w_val[31]) begin
                    log_clr_v <= 1'b1;
                    log_clr_rec <= lrec(K_STATE, 2'd0, S_PCIE_WRITE, 16'd0, {20'd0, w_off}, 16'd0, w_val, 256'd0);
                end
            end
            if (w_off == 12'hE10 && w_val == 32'h434C5221) begin cq_push <= 1'b1; cq_d <= {248'd0, 8'h4B}; end
            if (w_off[11:6] == 6'b1110_01 && w_off[3:0] == 4'h0) begin
                cq_push <= 1'b1;  cq_d <= {128'd0, w_val, 48'd0, 14'd0, w_off[5:4], 24'd0, 8'h42};   // 'B' sym @4, base @12
            end
            if (w_off[11:6] == 6'b1110_01 && w_off[3:0] == 4'h4) begin
                cq_push <= 1'b1;  cq_d <= {208'd0, 14'd0, w_off[5:4], 16'd0, 7'd0, w_val != 32'd0, 8'h48};   // 'H' sym @4, flag @1
            end
            // the record (LOG_CLEAR's goes through the logger's clear path instead)
            if (!(w_off == 12'hE0C && w_val[31])) begin
                lg_push <= 1'b1;
                lg_rec <= lrec(K_STATE, 2'd0, S_PCIE_WRITE, 16'd0, {20'd0, w_off}, 16'd0, w_val, 256'd0);
            end
        end
        // ---- ms timebase: snapshots and stats ----
        tick <= (tick == 18'd156249) ? 18'd0 : tick + 1'b1;
        if (tick == 18'd156249) begin
            ms <= ms + 1'b1;
            ms100 <= (ms100 == 7'd99) ? 7'd0 : ms100 + 1'b1;
            if (snap_s2 != 0 && ms + 1'b1 >= snap_s2[9:0]) begin ms <= 10'd0; st_snap_pend <= 1'b1; end
            if (ms100 == 7'd99) stats_pend <= 1'b1;
        end
        if (st_snap_pend && !wf_rd) begin
            st_snap_pend <= 1'b0;
            if (cq_room) begin cq_push <= 1'b1; cq_d <= {248'd0, 8'h53}; end   // 'S' (skipped if full)
        end else if (stats_pend && !wf_rd && lg_room) begin
            stats_pend <= 1'b0;
            lg_push <= 1'b1;
            lg_rec <= lrec(K_STATS, 2'd0, 16'd1, 16'd0, n_oe_in, {11'd0, sessions}, n_drops_all,
                           {n_dgout, n_dgin, md_seq, n_rest, n_rej, n_canc, n_fill, n_acc});
        end
        // ---- engine state records: applied band / halt ----
        if (st_v && st_rec[79:72] == K_STATE && st_rec[71:64] == 8'd1) begin
            if (st_rec[111:96] == 16'd2 && st_rec[193:192] < 4) band_app[st_rec[193:192]] <= st_rec[191:160];
            if (st_rec[111:96] == 16'd3 && st_rec[193:192] < 4) halt_app[st_rec[193:192]] <= st_rec[160];
        end
        // ---- counters ----
        if (c_oe_in) n_oe_in <= n_oe_in + 1'b1;
        if (c_acc)   n_acc   <= n_acc + 1'b1;
        if (c_rej)   begin n_rej <= n_rej + 1'b1; n_rej_i[c_rej_i] <= n_rej_i[c_rej_i] + 1'b1; end
        if (c_fill)  n_fill  <= n_fill + 1'b1;
        if (c_canc)  n_canc  <= n_canc + 1'b1;
        if (c_md)    n_md    <= n_md + 1'b1;
        if (c_in_drop) n_indrop <= n_indrop + 1'b1;
        if (c_rest_inc && !c_rest_dec) n_rest <= n_rest + 1'b1;
        else if (c_rest_dec && !c_rest_inc && n_rest != 0) n_rest <= n_rest - 1'b1;
        for (z = 0; z < 4; z = z + 1) begin
            if (c_lane_rx[z])   n_lrx[z]   <= n_lrx[z] + 1'b1;
            if (c_lane_tx[z])   n_ltx[z]   <= n_ltx[z] + 1'b1;
            if (c_lane_drop[z]) n_ldrop[z] <= n_ldrop[z] + 1'b1;
        end
        if (c_dg_in)  n_dgin  <= n_dgin + 1'b1;
        if (c_dg_out) n_dgout <= n_dgout + 1'b1;
        if (c_in_drop || (|c_lane_drop)) n_drops_all <= n_drops_all + 1'b1;
        n_txabort <= n_txabort + c_tx_abort[0] + c_tx_abort[1] + c_tx_abort[2] + c_tx_abort[3];
        // ---- shadows every 2^12 cycles ----
        shc <= shc + 1'b1;
        if (shc == 12'd0) begin
            sh_r[32*0 +: 32] <= log_drops;
            sh_r[32*1 +: 32] <= {24'd0, epoch};
            for (z = 0; z < 4; z = z + 1) begin
                sh_r[32*(2+z) +: 32] <= band_app[z];
                sh_r[32*(6+z) +: 32] <= {31'd0, halt_app[z]};
                sh_r[32*(20+3*z) +: 32] <= n_lrx[z];
                sh_r[32*(21+3*z) +: 32] <= n_ltx[z];
                sh_r[32*(22+3*z) +: 32] <= n_ldrop[z];
            end
            sh_r[32*10 +: 32] <= n_oe_in;  sh_r[32*11 +: 32] <= n_acc;   sh_r[32*12 +: 32] <= n_rej;
            sh_r[32*13 +: 32] <= n_fill;   sh_r[32*14 +: 32] <= n_canc;  sh_r[32*15 +: 32] <= n_rest;
            sh_r[32*16 +: 32] <= md_seq;   sh_r[32*17 +: 32] <= n_md;    sh_r[32*18 +: 32] <= n_indrop;
            sh_r[32*19 +: 32] <= {27'd0, sessions};
            for (z = 0; z < 9; z = z + 1) sh_r[32*(32+z) +: 32] <= n_rej_i[z];
            sh_r[32*41 +: 32] <= n_txabort;
        end
        if (shc == 12'd2) sh_t <= ~sh_t;          // data stable for 2 cycles before the toggle
        if (rst) begin kind_en <= 9'h1FF; st_snap_pend <= 1'b0; stats_pend <= 1'b0; end
    end
endmodule
`default_nettype wire
