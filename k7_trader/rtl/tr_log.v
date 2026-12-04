// k7_trader event log, v1 PIO transport (protocol.md "Logging").
// tx_clk side: NS source ports, each with a small FIFO; a fixed-priority arbiter takes one
// record per cycle, applies the kind enables, fills in component 2 and the log sequence number,
// and writes it into a 4096 x 64-byte async FIFO (BRAM). A full FIFO drops the record and counts
// it in `drops`; its log seq is used up, so the gap shows where. Ports with STAMP[i] = 1 get
// their ts filled in at push (now_ns), the others bring their own.
// Port 0 carries the input datagram header records and input-message copies in order; port 1
// only the copy of a datagram's first message, pushed in the same cycle as its header (bit 512
// set on the header). Port 1's head goes out right after such a header, so a datagram's header
// record immediately precedes its first message record.
// Register-write records (kind 0x20 code 0x0100) are always logged, whatever kind_en says.
// LOG_CLEAR: the user side starts draining at once; the clk side, when the write arrives (clr_v),
// zeroes `drops`, writes a marker record (kind 0xFF, no log seq) and right after it the LOG_CLEAR
// write record (clr_rec). The drain stops after popping the marker, so the LOG_CLEAR record is
// the first record after the log seq gap it caused.
// user_clk side: LOG_COUNT / LOG_DATA reads (16 words per record, popped on the 16th; reading
// LOG_COUNT restarts a partial record at word 0), or the log DMA (tr_logdma) takes whole records.
// LOG_COUNT = records written (markers excluded, Gray-crossed) minus records popped, as ex_log.
`default_nettype none
module tr_log #(
    parameter integer NS    = 6,
    parameter [NS-1:0] STAMP = 0
) (
    input  wire              clk, rst,           // tx_clk
    input  wire [63:0]       now_ns,
    input  wire [NS-1:0]     push,
    input  wire [NS*513-1:0] rec,                // port i at [513i +: 513]
    output wire [NS-1:0]     room,
    input  wire [8:0]        kind_en,            // 0x01 0x02 0x03 0x04 0x05 0x10 0x20 0x30 0x40
    input  wire              clr_v,              // LOG_CLEAR write arrived (one cycle)
    input  wire [511:0]      clr_rec,            //   its register-write record (ts filled in here)
    output wire              clr_busy,
    output reg  [31:0]       drops = 32'd0,      // incl. records pushed into a full source FIFO
    output reg  [31:0]       seq_last = 32'd0,
    // user_clk side
    input  wire              uclk, urst,
    input  wire              rd_count,           // read strobe of LOG_COUNT
    input  wire              rd_data,            // read strobe of LOG_DATA
    input  wire              clear,              // LOG_CLEAR
    output reg  [31:0]       rdata = 32'd0,      // valid the cycle after the strobe
    output wire [31:0]       u_seq, u_drops,     // uclk: live LOG_SEQ / LOG_DROPS (handshake CDC, < 0.1 us old)
    // uclk: log DMA (tr_logdma, logdma.md). While dma_mode, LOG_DATA reads return 0 and pop nothing.
    input  wire              dma_mode,
    output wire              dma_ready,          // the head record may be taken
    output wire [511:0]      dma_data,           //   the head record
    input  wire              dma_take            //   pop it (one cycle, only while dma_ready)
);
    // live copy of {seq_last, drops} into uclk: a free-running handshake
    wire        hs_rcv;
    reg         hs_send = 1'b0;
    reg [63:0]  hs_d = 64'd0;
    wire [63:0] hs_q;
    always @(posedge clk) begin
        if (!hs_send && !hs_rcv) begin hs_send <= 1'b1;  hs_d <= {seq_last, drops}; end
        else if (hs_send && hs_rcv) hs_send <= 1'b0;
    end
    xpm_cdc_handshake #(.DEST_EXT_HSK(0), .DEST_SYNC_FF(2), .SRC_SYNC_FF(2), .WIDTH(64), .INIT_SYNC_FF(0),
        .SIM_ASSERT_CHK(0)) u_hs (
        .src_clk(clk), .src_in(hs_d), .src_send(hs_send), .src_rcv(hs_rcv),
        .dest_clk(uclk), .dest_req(), .dest_ack(1'b0), .dest_out(hs_q));
    assign u_seq = hs_q[63:32];
    assign u_drops = hs_q[31:0];
    `include "tr_defs.vh"

    wire [NS-1:0]       hv;
    wire [NS*513-1:0]   hq;
    reg  [NS-1:0]       pop;
    genvar g;
    generate for (g = 0; g < NS; g = g + 1) begin : src
        wire [512:0] d = STAMP[g] ? {rec[513*g + 64 +: 449], now_ns} : rec[513*g +: 513];
        tr_lfifo #(.W(513), .AW(4)) f (.clk(clk), .rst(rst), .push(push[g]), .d(d), .room(room[g]),
            .valid(hv[g]), .q(hq[513*g +: 513]), .pop(pop[g]));
    end endgenerate

    function kind_on(input [7:0] k, input [8:0] en);
        case (k)
            K_OE_IN: kind_on = en[0];  K_OE_OUT: kind_on = en[1];  K_MD_OUT: kind_on = en[2];
            K_MD_IN: kind_on = en[3];  K_HDR: kind_on = en[4];  K_DECISION: kind_on = en[5];
            K_STATE: kind_on = en[6];  K_ERROR: kind_on = en[7];  K_STATS: kind_on = en[8];
            default: kind_on = 1'b1;
        endcase
    endfunction
    function [3:0] cnt4(input [NS-1:0] x);
        integer k; begin cnt4 = 0; for (k = 0; k < NS; k = k + 1) cnt4 = cnt4 + x[k]; end
    endfunction
    function rec_on(input [511:0] r, input [8:0] en);
        rec_on = (r[79:72] == K_STATE && r[111:96] == S_PCIE_WRITE) || kind_on(r[79:72], en);
    endfunction

    reg [1:0]   cl_st = 2'd0;            // 3: wait for a header/message pair to finish, 1: marker, 2: record
    reg [511:0] cl_rec;
    assign clr_busy = (cl_st != 2'd0) | clr_v;

    // arbiter: one record per cycle. Port 1 is only taken right after a port-0 record with
    // bit 512 set (they were pushed in the same cycle, so it is there); otherwise port 0 first,
    // then the others from port 2 up.
    reg          hdr_done = 1'b0;
    wire         wr_busy;                    // the log FIFO's write side in reset (below)
    reg          sel_v;
    reg [511:0]  sel_r;
    integer i;
    // The FIFO's write side is busy for a while after every reset (xpm wr_rst_busy: the shell's reset, e.g. a GT
    // soft reset / vio_rst). Nothing is taken from the source queues then: they hold (and back-pressure their
    // writers) instead of the record being written into a busy FIFO and dropped. Before this, every shell reset lost
    // the first records after it, the parameter replay's (verif-am on HW: 2-3 with the HLS core, 5 with the RTL
    // core, a LOG_DROPS step and a log_seq gap each time).
`ifdef MUT_LOG_NOHOLD
    wire         hold = 1'b0;
`else
    wire         hold = wr_busy;
`endif
    always @* begin
        pop = 0;  sel_v = 1'b0;  sel_r = 512'd0;
        if (hold) begin
            pop = 0;                                    // FIFO write side still in reset
        end else if (cl_st == 2'd1 || cl_st == 2'd2 || clr_v) begin
            pop = 0;                                    // marker / LOG_CLEAR record go in
        end else if (hdr_done) begin
            pop[1] = hv[1];  sel_v = hv[1];  sel_r = hq[513 +: 512];
        end else if (cl_st == 2'd3) begin
            pop = 0;                                    // a header / message pair is complete
        end else if (hv[0]) begin
            pop[0] = 1'b1;  sel_v = 1'b1;  sel_r = hq[0 +: 512];
        end else begin
            for (i = NS - 1; i >= 2; i = i - 1)
                if (hv[i]) begin pop = 0; pop[i] = 1'b1; sel_v = 1'b1; sel_r = hq[513*i +: 512]; end
        end
    end
    always @(posedge clk) begin
        if (pop[0]) hdr_done <= hq[512];
        else if (pop[1]) hdr_done <= 1'b0;
        if (rst) hdr_done <= 1'b0;
    end

    // stamp and write
    reg          w_en = 1'b0, w_mark = 1'b0;
    reg [511:0]  w_d;
    wire         full;
    always @(posedge clk) begin
        w_en <= 1'b0;  w_mark <= 1'b0;
        if (clr_v) begin
            cl_st <= 2'd3;  cl_rec <= {clr_rec[511:64], now_ns};  drops <= 32'd0;
        end else if (cl_st == 2'd3) begin
            if (!hdr_done) cl_st <= 2'd1;
            if (sel_v && rec_on(sel_r, kind_en)) begin      // the pair's message, if any
                w_en <= 1'b1;
                w_d  <= {sel_r[511:160], seq_last + 1'b1, sel_r[127:72], 8'd2, sel_r[63:0]};
                seq_last <= seq_last + 1'b1;
            end
        end else if (cl_st == 2'd1) begin
            if (!full && !wr_busy) begin
                w_en <= 1'b1;  w_mark <= 1'b1;  w_d <= {432'd0, 8'hFF, 72'd0};  cl_st <= 2'd2;
            end
        end else if (cl_st == 2'd2) begin
            w_en <= 1'b1;
            w_d  <= {cl_rec[511:160], seq_last + 1'b1, cl_rec[127:72], 8'd2, cl_rec[63:0]};
            seq_last <= seq_last + 1'b1;
            cl_st <= 2'd0;
        end else if (sel_v && rec_on(sel_r, kind_en)) begin
            w_en <= 1'b1;
            w_d  <= {sel_r[511:160], seq_last + 1'b1, sel_r[127:72], 8'd2, sel_r[63:0]};
            seq_last <= seq_last + 1'b1;
        end
        if (!clr_v) drops <= drops + ((w_en && !w_mark && (full || wr_busy)) ? 32'd1 : 32'd0)
                                    + {28'd0, cnt4(push & ~room)};
        if (rst) begin w_en <= 1'b0; end
    end

    wire [511:0] dout;
    wire         empty, rd_busy;
    wire [12:0]  rcount;
    reg          rd_en = 1'b0;
    // four 128-bit quarters in lockstep: each read / write pointer drives a quarter of the BRAMs (with
    // two 256-bit halves one read-pointer bit drove 36 BRAM18 address pins, 3.35 ns of route: the
    // 799433f build's worst userclk path, +0.072 ns)
    localparam integer NQ = 4, QW = 512 / NQ;
    wire [NQ-1:0]  full_h, wrb_h, empty_h, rdb_h;
    wire [13*NQ-1:0] rcount_h;
    genvar h;
    generate for (h = 0; h < NQ; h = h + 1) begin : half
        xpm_fifo_async #(
            .FIFO_MEMORY_TYPE("block"), .FIFO_WRITE_DEPTH(4096), .WRITE_DATA_WIDTH(QW),
            .READ_DATA_WIDTH(QW), .READ_MODE("fwft"), .FIFO_READ_LATENCY(0),
            .RD_DATA_COUNT_WIDTH(13), .WR_DATA_COUNT_WIDTH(13), .USE_ADV_FEATURES("0400"),
            .CDC_SYNC_STAGES(2), .ECC_MODE("no_ecc"), .RELATED_CLOCKS(0), .DOUT_RESET_VALUE("0"),
            .FULL_RESET_VALUE(0), .PROG_EMPTY_THRESH(10), .PROG_FULL_THRESH(10), .SIM_ASSERT_CHK(0),
            .WAKEUP_TIME(0)
        ) fifo (
            .wr_clk(clk), .rst(rst), .wr_en(w_en & ~full & ~wr_busy), .din(w_d[QW*h +: QW]),
            .full(full_h[h]), .wr_rst_busy(wrb_h[h]),
            .rd_clk(uclk), .rd_en(rd_en), .dout(dout[QW*h +: QW]), .empty(empty_h[h]),
            .rd_rst_busy(rdb_h[h]), .rd_data_count(rcount_h[13*h +: 13]),
            .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
            .overflow(), .prog_full(), .wr_data_count(), .almost_full(), .wr_ack(),
            .underflow(), .prog_empty(), .almost_empty(), .data_valid(), .sbiterr(), .dbiterr()
        );
    end endgenerate
    assign full    = |full_h;
    assign wr_busy = |wrb_h;
    assign empty   = |empty_h;
    assign rd_busy = |rdb_h;
    assign rcount  = rcount_h[12:0];

    // LOG_COUNT, as ex_log: records written (markers excluded, counted in the core clock and
    // Gray-crossed, so it can only lag the FIFO's own read side) minus records popped. The FIFO's
    // rd_data_count would also count markers, so a stray marker behind the counted records could
    // make a reader take a record that isn't there.
    reg  [15:0] n_wr = 16'd0, n_rd = 16'd0;
    wire [15:0] n_wr_u;
    always @(posedge clk) begin
        if (w_en & ~full & ~wr_busy & ~w_mark) n_wr <= n_wr + 1'b1;
        if (rst) n_wr <= 16'd0;
    end
    xpm_cdc_gray #(.DEST_SYNC_FF(8), .INIT_SYNC_FF(0), .REG_OUTPUT(1), .SIM_ASSERT_CHK(0),
                   .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(16))
        cnt_cdc (.src_clk(clk), .src_in_bin(n_wr), .dest_clk(uclk), .dest_out_bin(n_wr_u));
    wire [15:0] n_avail = n_wr_u - n_rd;

    // user side
    // DMA: a record is taken only at a FIFO head that is not being popped and not being cleared
    // (the LOG_CLEAR drain pops up to the marker itself); never in the same cycle as a PIO pop,
    // since PIO pops only outside dma_mode.
    reg [3:0]  widx = 4'd0;
    reg        drain = 1'b0;
    wire       have = ~empty & ~rd_busy;
    // A marker at the head outside a drain (the second of two back-to-back LOG_CLEARs: the drain
    // ends at the first one) is never a record: popped and dropped at once, never offered to
    // LOG_DATA or the DMA, not counted in LOG_COUNT (ex_log 238f04e has the same fix).
    wire       mark_head = have & (dout[79:72] == 8'hFF);
    assign dma_ready = have & ~drain & ~rd_en & ~mark_head;
    assign dma_data  = dout;
    always @(posedge uclk) begin
        rd_en <= 1'b0;
        if (rd_count) begin
            rdata <= {16'd0, (have & ~drain) ? n_avail : 16'd0};
            widx  <= 4'd0;
        end else if (rd_data) begin
            if (have & ~drain & ~dma_mode & ~mark_head) begin
                rdata <= dout[32*widx +: 32];
                widx  <= widx + 1'b1;
                if (widx == 4'd15) begin rd_en <= 1'b1;  n_rd <= n_rd + 1'b1; end
            end else rdata <= 32'd0;
        end
        if (dma_take) begin rd_en <= 1'b1;  n_rd <= n_rd + 1'b1; end
        if (clear) begin drain <= 1'b1;  widx <= 4'd0; end
        else if (drain && have && !rd_en && !rd_data) begin
            rd_en <= 1'b1;
            if (dout[79:72] == 8'hFF) drain <= 1'b0;      // the marker: done
            else n_rd <= n_rd + 1'b1;
        end else if (mark_head && !rd_en && !rd_data && !dma_take)
            rd_en <= 1'b1;                                 // a stray marker: drop it
        if (urst || rd_busy) begin widx <= 4'd0;  drain <= 1'b0;  rd_en <= 1'b0;  n_rd <= 16'd0; end
    end
endmodule
`default_nettype wire
