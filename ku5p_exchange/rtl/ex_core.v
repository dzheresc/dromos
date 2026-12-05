`timescale 1ns / 1ps
// ku5p_exchange shell top: everything between qsfp10g's lanes and the PCIe register bus.
//
// Clocks: core_clk = 156.25 MHz from an MMCM on the 100 MHz system oscillator (freerun, IBUFDS + BUFG in
// top.v, H23/H24; the QSFP oscillator before 0x00100009): 100 x 12.5 / 8. Engine, front ends, back end, logger and the protocol clock
// (now_cyc, now_ns = cycles * 32 / 5) run on it. Each lane keeps its own TX/RX clocks; RX taps
// (cut-through, straight from the MAC RX, bad frames included) cross lane RX clock -> core in async FIFOs
// (ex_rxcdc.v); frames to the lanes cross core -> lane TX clock in async FIFOs that are not frame FIFOs, then a
// cut-through start gate per lane (ex_txgate.v) into link_port's aux TX port. Lane clocks: 156.25 MHz on buffered
// lanes, BUFGCE-gated 161.13 MHz (32 edges in 33) on the low-latency lanes 1 and 2 (qsfp10g.v gt_lane).
// The PCIe user clock (uclk) carries the BAR0 registers and the log read side.
//
//   lanes 1, 2 RX -> ex_rx x2 -> ex_merge (sessions, CTRL) -> ex_tap -> match_engine (HLS)
//   match_engine oe_out / md_out -> ex_tap -> ex_tx -> lane TX FIFOs -> lanes 0..3
//   ex_tap + ex_rx + ex_merge + ex_tx + ex_regs records -> ex_log -> BAR0 (ex_regs)
`default_nettype none
`ifndef EX_NENG
`define EX_NENG 2
`endif
module ex_core #(
    parameter integer NENG = `EX_NENG     // match engines (doc/symeng.md): 1 = the single engine, 2 = per-symbol engines
) (
    input  wire         freerun,          // 100 MHz, system oscillator (top.v)
    input  wire         por_async,        // reset request (any clock)
    output wire         core_clk,
    output wire         core_locked,
    // lanes (qsfp10g)
    input  wire [3:0]   lane_txclk, lane_txrst,
    output wire [4*64-1:0] a_tdata,
    output wire [4*8-1:0]  a_tkeep,
    output wire [3:0]   a_tvalid,
    input  wire [3:0]   a_tready,
    output wire [3:0]   a_tlast,
    output wire [3:0]   a_tuser,          // bad frame: cut short by a core reset (the MAC drops it)
    input  wire [4*64-1:0] r_tdata,
    input  wire [4*8-1:0]  r_tkeep,
    input  wire [3:0]   r_beat, r_tlast, r_tuser, r_tfirst,
    input  wire [3:0]   lane_rxclk, lane_rxrst,
    input  wire [3:0]   lane_txufl,       // MAC TX underflow pulses (lane TX clock): counted with the gate aborts  // the r_* tap's clock (cut-through: the MAC RX clock)
    input  wire [4*64-1:0] r_ts,
    output wire [63:0]  ts_cyc,           // core cycle counter (to the MACs' RX timestamps)
    input  wire [4*80-1:0] addr_cfg,      // per lane {MAC, IP} (user clock, quasi-static)
    input  wire [4*256-1:0] port_st,      // per lane MAC counters (user clock)
    // PCIe register bus (user clock)
    input  wire         uclk, urst,
    input  wire         req, we,
    input  wire [11:2]  addr,
    input  wire [31:0]  wdata,
    output wire [31:0]  rdata,
    // v2 log DMA (user clock): ex_log's record port to ex_logdma (top.v)
    input  wire         log_pio_off,
    output wire         log_dm_valid,
    output wire [511:0] log_dm_data,
    output wire         log_dm_rec,
    input  wire         log_dm_pop
);
    // ---------------- core clock and reset ----------------
    wire clkfb, clk_mmcm, locked;
    MMCME4_BASE #(.CLKIN1_PERIOD(10.0), .CLKFBOUT_MULT_F(12.5), .DIVCLK_DIVIDE(1), .CLKOUT0_DIVIDE_F(8.0))
        u_mmcm (.CLKIN1(freerun), .CLKFBIN(clkfb), .CLKFBOUT(clkfb), .CLKOUT0(clk_mmcm), .LOCKED(locked),
                .RST(1'b0), .PWRDWN(1'b0),
                .CLKFBOUTB(), .CLKOUT0B(), .CLKOUT1(), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B(), .CLKOUT3(),
                .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6());
    wire clk;
    BUFG u_bufg (.I(clk_mmcm), .O(clk));
    assign core_clk = clk;
    assign core_locked = locked;
    (* ASYNC_REG = "TRUE" *) reg [3:0] rst_s = 4'hF;
    always @(posedge clk or negedge locked)
        if (!locked) rst_s <= 4'hF; else rst_s <= {rst_s[2:0], por_async};
    reg rst = 1'b1;
    always @(posedge clk) rst <= rst_s[3];

    // ---------------- protocol clock ----------------
    reg [63:0] now_cyc = 64'd0, now_ns = 64'd0;
    reg [2:0]  ns_rem = 3'd0;                 // ns = floor(cycles * 6.4): +6 per cycle, +1 every 2/5
    always @(posedge clk) begin
        now_cyc <= now_cyc + 1'b1;
        if (ns_rem >= 3'd3) begin now_ns <= now_ns + 64'd7; ns_rem <= ns_rem - 3'd3; end
        else                begin now_ns <= now_ns + 64'd6; ns_rem <= ns_rem + 3'd2; end
    end
    assign ts_cyc = now_cyc;

    // lane addresses into the core (quasi-static)
    (* ASYNC_REG = "TRUE" *) reg [4*80-1:0] la_s1 = 0;
    reg [4*80-1:0] lane_addr = 0;
    always @(posedge clk) begin la_s1 <= addr_cfg; lane_addr <= la_s1; end

    // ---------------- RX: lanes 1, 2 -> core ----------------
    wire [1:0]   rv;  wire [127:0] rd;  wire [15:0] rk;  wire [1:0] rl, ru, rf;  wire [127:0] rts;
    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : rx
        localparam integer L = g + 1;
        // lane RX clock -> core, whole frames only into the FIFO around a lane RX reset (ex_rxcdc.v)
        ex_rxcdc u_cdc (.wr_clk(lane_rxclk[L]), .wr_rst(lane_rxrst[L]),
            .r_beat(r_beat[L]), .r_tlast(r_tlast[L]), .r_tuser(r_tuser[L]), .r_tfirst(r_tfirst[L]),
            .r_tdata(r_tdata[64*L +: 64]), .r_tkeep(r_tkeep[8*L +: 8]), .r_ts(r_ts[64*L +: 64]), .rd_clk(clk),
            .s_valid(rv[g]), .s_data(rd[64*g +: 64]), .s_keep(rk[8*g +: 8]), .s_last(rl[g]), .s_user(ru[g]),
            .s_first(rf[g]), .s_ts(rts[64*g +: 64]));
    end endgenerate

    // ---------------- front ends and merge ----------------
    wire [1:0]   ev;  wire [577:0] ed;  wire [1:0] epop;
    wire [1:0]   rx_lgp;  wire [1023:0] rx_lgr;  wire [1:0] rx_room;  wire [1:0] rx_drop;
    generate for (g = 0; g < 2; g = g + 1) begin : fe
        ex_rx #(.LANE(g + 1), .FIRST_SYNC(1)) u (.clk(clk), .rst(rst),
            .local_mac(lane_addr[80*(g+1) + 32 +: 48]), .local_ip(lane_addr[80*(g+1) +: 32]),
            .s_valid(rv[g]), .s_data(rd[64*g +: 64]), .s_keep(rk[8*g +: 8]), .s_last(rl[g]), .s_user(ru[g]),
            .s_first(rf[g]),
            .s_ts(rts[64*g +: 64]),
            .e_valid(ev[g]), .e_data(ed[289*g +: 289]), .e_pop(epop[g]),
            .lg_push(rx_lgp[g]), .lg_rec(rx_lgr[512*g +: 512]), .lg_room(rx_room[g]),
            .ev_frame(), .ev_dgram(), .ev_drop(rx_drop[g]));
    end endgenerate

    wire         cv;  wire [255:0] cmsg;  wire crdy;
    wire         mv;  wire [287:0] md;  wire [63:0] mts;  wire mrdy;
    wire         hv;  wire [255:0] hd;  wire hpop;
    wire         mg_lgp;  wire [511:0] mg_lgr;  wire mg_room;
    wire [3:0]   sidx_tx, sidx_tap;  wire [97:0] saddr_tx, saddr_tap;
    wire         clr_done;  wire [4:0] nsess;  wire in_drop;  wire [3:0] mg_ldrop;
    ex_merge u_merge (.clk(clk), .rst(rst), .l_valid(ev), .l_data(ed), .l_pop(epop),
        .c_valid(cv), .c_msg(cmsg), .c_ready(crdy),
        .m_valid(mv), .m_data(md), .m_ts(mts), .m_ready(mrdy),
        .h_valid(hv), .h_data(hd), .h_pop(hpop),
        .lg_push(mg_lgp), .lg_rec(mg_lgr), .lg_room(mg_room),
        .b_idx(sidx_tx), .b_addr(saddr_tx), .b2_idx(sidx_tap), .b2_addr(saddr_tap), .clr_done(clr_done), .clr_busy(),
        .sessions(nsess), .ev_in_drop(in_drop), .ev_sess_drop(), .ev_lane_drop(mg_ldrop), .ev_msg());

    // ---------------- tap and engine ----------------
    wire         ei_v, ei_r;  wire [287:0] ei_d;
    wire         eo_v, eo_r;  wire [279:0] eo_d;
    wire         em_v, em_r;  wire [263:0] em_d;
    wire         el_v, el_r;  wire [511:0] el_d;
    wire         bo_v, bo_r, bo_c;  wire [277:0] bo_d;  wire [16:0] bo_g;
    wire         bm_v, bm_r;  wire [258:0] bm_d;  wire [16:0] bm_g;
    wire         tap_v;  wire [511:0] tap_d;  wire tap_room;
    wire [7:0]   t_idx;  wire [63:0] t_cyc;
    wire         c_oe_in, c_acc, c_rej, c_fill, c_canc, c_md, c_ri, c_rd, c_ep;  wire [3:0] c_rej_i;
    ex_tap u_tap (.clk(clk), .rst(rst),
        .i_valid(mv), .i_data(md), .i_ts(mts), .i_ready(mrdy),
        .h_valid(hv), .h_data(hd), .h_pop(hpop),
        .e_valid(ei_v), .e_data(ei_d), .e_ready(ei_r),
        .eo_valid(eo_v), .eo_data(eo_d[277:0]), .eo_ready(eo_r),
        .bo_valid(bo_v), .bo_data(bo_d), .bo_dg(bo_g), .bo_close(bo_c), .bo_ready(bo_r),
        .em_valid(em_v), .em_data(em_d[258:0]), .em_ready(em_r),
        .bm_valid(bm_v), .bm_data(bm_d), .bm_dg(bm_g), .bm_ready(bm_r),
        .el_valid(el_v), .el_data(el_d), .el_ready(el_r),
        .s_idx(sidx_tap), .s_addr(saddr_tap),
        .rec_valid(tap_v), .rec_data(tap_d), .rec_ready(tap_room),
        .t_idx(t_idx), .t_cyc(t_cyc),
        .c_oe_in(c_oe_in), .c_acc(c_acc), .c_rej(c_rej), .c_fill(c_fill), .c_canc(c_canc), .c_md(c_md),
        .c_rest_inc(c_ri), .c_rest_dec(c_rd), .c_epoch(c_ep), .c_rej_i(c_rej_i), .dgram_id());

    // build: the packaged IPs (build.tcl defines EX_HLS_IP: match_engine_0, or match_engine_e0 / _e1 with NENG = 2);
    // sim: the HLS RTL (match_engine, or e0_match_engine / e1_match_engine: each per-symbol engine has its own prefix)
    generate if (NENG == 1) begin : one
`ifdef EX_HLS_IP
        match_engine_0 u_engine (.ap_clk(clk), .ap_rst_n(~rst),
`else
        match_engine u_engine (.ap_clk(clk), .ap_rst_n(~rst),
`endif
            .in_r_TDATA(ei_d), .in_r_TVALID(ei_v), .in_r_TREADY(ei_r),
            .oe_out_TDATA(eo_d), .oe_out_TVALID(eo_v), .oe_out_TREADY(eo_r),
            .md_out_TDATA(em_d), .md_out_TVALID(em_v), .md_out_TREADY(em_r),
            .log_out_TDATA(el_d), .log_out_TVALID(el_v), .log_out_TREADY(el_r),
            .now_ns(now_ns));
    end else begin : sym
        // per-symbol engines: ex_disp routes by symbol (CLEAR / snapshot to both), ex_earb merges the outputs
        wire [1:0] qv, qr;  wire [2*288-1:0] qd;
        wire [1:0] ov, orr, mvv, mrr, lv, lrr;  wire [2*280-1:0] od;  wire [2*264-1:0] mdd;  wire [2*512-1:0] ld;
        ex_disp #(.NENG(2)) u_disp (.clk(clk), .rst(rst), .e_valid(ei_v), .e_data(ei_d), .e_ready(ei_r),
            .q_valid(qv), .q_data(qd), .q_ready(qr));
`ifdef EX_HLS_IP
        match_engine_e0 u_e0 (.ap_clk(clk), .ap_rst_n(~rst),
`else
        e0_match_engine u_e0 (.ap_clk(clk), .ap_rst_n(~rst),
`endif
            .in_r_TDATA(qd[287:0]), .in_r_TVALID(qv[0]), .in_r_TREADY(qr[0]),
            .oe_out_TDATA(od[279:0]), .oe_out_TVALID(ov[0]), .oe_out_TREADY(orr[0]),
            .md_out_TDATA(mdd[263:0]), .md_out_TVALID(mvv[0]), .md_out_TREADY(mrr[0]),
            .log_out_TDATA(ld[511:0]), .log_out_TVALID(lv[0]), .log_out_TREADY(lrr[0]),
            .now_ns(now_ns));
`ifdef EX_HLS_IP
        match_engine_e1 u_e1 (.ap_clk(clk), .ap_rst_n(~rst),
`else
        e1_match_engine u_e1 (.ap_clk(clk), .ap_rst_n(~rst),
`endif
            .in_r_TDATA(qd[575:288]), .in_r_TVALID(qv[1]), .in_r_TREADY(qr[1]),
            .oe_out_TDATA(od[559:280]), .oe_out_TVALID(ov[1]), .oe_out_TREADY(orr[1]),
            .md_out_TDATA(mdd[527:264]), .md_out_TVALID(mvv[1]), .md_out_TREADY(mrr[1]),
            .log_out_TDATA(ld[1023:512]), .log_out_TVALID(lv[1]), .log_out_TREADY(lrr[1]),
            .now_ns(now_ns));
        ex_earb #(.NENG(2)) u_earb (.clk(clk), .rst(rst),
            .o_v(ov), .o_d(od), .o_r(orr), .eo_v(eo_v), .eo_d(eo_d), .eo_r(eo_r),
            .m_v(mvv), .m_d(mdd), .m_r(mrr), .em_v(em_v), .em_d(em_d), .em_r(em_r),
            .l_v(lv), .l_d(ld), .l_r(lrr), .el_v(el_v), .el_d(el_d), .el_r(el_r));
    end endgenerate

    // ---------------- back end ----------------
    wire [3:0]   txv;  wire [127:0] txd;  wire [15:0] txk;  wire txl;  wire [3:0] txr;   // 2 beats per word (ku5p-symtx)
    wire         tx_lgp;  wire [511:0] tx_lgr;
    wire [7:0]   oe_epoch, md_epoch;  wire [31:0] md_seq;  wire [3:0] lane_tx;  wire dg_out;
    wire [4*97-1:0] md_dst;
    ex_tx u_tx (.clk(clk), .rst(rst), .now_cyc(now_cyc), .now_ns(now_ns),
        .bo_valid(bo_v), .bo_data(bo_d), .bo_dg(bo_g), .bo_close(bo_c), .bo_ready(bo_r),
        .bm_valid(bm_v), .bm_data(bm_d), .bm_dg(bm_g), .bm_ready(bm_r),
        .s_idx(sidx_tx), .s_addr(saddr_tx), .clr_done(clr_done),
        .t_idx(t_idx), .t_cyc(t_cyc), .lane_addr(lane_addr), .md_dst(md_dst),
        .tx_valid(txv), .tx_data(txd), .tx_keep(txk), .tx_last(txl), .tx_ready(txr),
        .lg_push(tx_lgp), .lg_rec(tx_lgr),
        .oe_epoch(oe_epoch), .md_epoch(md_epoch), .md_seq(md_seq), .ev_lane_tx(lane_tx), .ev_dgram_out(dg_out));

    // TX: core -> lane TX clock FIFOs (ex_txw: 128-bit words, since ku5p-symtx), then a cut-through start gate per lane (ex_txgate.v) into
    // link_port's aux port. Nothing on the way stores a whole frame any more (the MAC's TX FIFO is not a
    // frame FIFO since tx-ex-cttx): the gate starts a frame after a short prefill and ends one that runs
    // dry with an error beat (/E/ on the wire, CNT_TX_ABORT). A frame cut short by a core reset leaves the
    // FIFO with tlast and tuser = 1 (USER_BAD_FRAME_VALUE) and goes out with /E/ too.
    wire [3:0] tx_abort_t;               // per lane: toggles on each gate abort (lane clock)
    generate for (g = 0; g < 4; g = g + 1) begin : tx
        wire [63:0] fd;  wire [7:0] fk;  wire fv, fr, fl, fu;
        // 128-bit words in (2 beats per cycle from ex_tx), 64-bit beats out to the gate (ex_txw: no output register).
        // ex_tx writes 2 beats per core cycle and the lane sends 1, so complete frames can queue here; a core reset
        // or a lane TX reset empties the FIFO (both sides) and drops that backlog with the frame in progress (which
        // goes out bad, /E/). tb_cttx phase 7 resets with >= 2 frames queued: every frame on the wire good and exact
        // or bad, none headless.
        ex_txw #(.DEPTH(2048)) w (.s_clk(clk), .s_rst(rst),
           .s_tdata(txd), .s_tkeep(txk), .s_tvalid(txv[g]), .s_tready(txr[g]), .s_tlast(txl),
           .m_clk(lane_txclk[g]), .m_rst(lane_txrst[g]),
           .m_tdata(fd), .m_tkeep(fk), .m_tvalid(fv), .m_tready(fr), .m_tlast(fl), .m_tuser(fu));
        wire ab;
        ex_txgate u_gate (.clk(lane_txclk[g]), .rst(lane_txrst[g]),
            .s_tdata(fd), .s_tkeep(fk), .s_tvalid(fv), .s_tready(fr), .s_tlast(fl), .s_tuser(fu),
            .m_tdata(a_tdata[64*g +: 64]), .m_tkeep(a_tkeep[8*g +: 8]), .m_tvalid(a_tvalid[g]),
            .m_tready(a_tready[g]), .m_tlast(a_tlast[g]), .m_tuser(a_tuser[g]), .abort(ab));
        reg abt = 1'b0;
        always @(posedge lane_txclk[g]) if (ab | lane_txufl[g]) abt <= ~abt;   // one /E/ frame (gate or MAC)
        assign tx_abort_t[g] = abt;
    end endgenerate
    // gate aborts into the core clock (toggles: at most one per several lane cycles)
    (* ASYNC_REG = "TRUE" *) reg [3:0] ta_s1 = 0, ta_s2 = 0;
    reg [3:0] ta_s3 = 0;
    always @(posedge clk) begin ta_s1 <= tx_abort_t; ta_s2 <= ta_s1; ta_s3 <= ta_s2; end
    wire [3:0] c_tx_abort = ta_s2 ^ ta_s3;

    // ---------------- log and registers ----------------
    wire         rg_lgp;  wire [511:0] rg_lgr;  wire rg_room;
    wire         clr_v;  wire [511:0] clr_rec;  wire [8:0] kind_en;
    wire [31:0]  log_drops, log_seq;
    wire         log_rd_count, log_rd_data, log_clear_u;  wire [31:0] log_rdata;
    wire [5:0]   lroom, lroom2;
    ex_log #(.NS(6)) u_log (.clk(clk), .rst(rst), .now_ns(now_ns),
        .push({rg_lgp, tx_lgp, mg_lgp, rx_lgp[1], rx_lgp[0], tap_v}),
        .rec({rg_lgr, tx_lgr, mg_lgr, rx_lgr[1023:512], rx_lgr[511:0], tap_d}),
.room(lroom), .room2(lroom2), .kind_en(kind_en), .clr_v(clr_v), .clr_rec(clr_rec), .clr_busy(),
        .drops(log_drops), .seq_last(log_seq),
        .uclk(uclk), .urst(urst), .rd_count(log_rd_count), .rd_data(log_rd_data), .clear(log_clear_u),
        .rdata(log_rdata), .pio_off(log_pio_off), .dm_valid(log_dm_valid), .dm_data(log_dm_data),
        .dm_rec(log_dm_rec), .dm_pop(log_dm_pop));
    // the tap pushes its record the cycle after the grant: it needs 2 free entries (room2)
    assign tap_room = lroom2[0];
    assign rx_room = lroom[2:1];  assign mg_room = lroom[3];  assign rg_room = lroom[5];

    wire [3:0] lane_drop = {1'b0, rx_drop[1] | mg_ldrop[2], rx_drop[0] | mg_ldrop[1], 1'b0};
    ex_regs u_regs (
        .uclk(uclk), .urst(urst), .req(req), .we(we), .addr(addr), .wdata(wdata), .rdata(rdata),
        .log_rd_count(log_rd_count), .log_rd_data(log_rd_data), .log_rdata(log_rdata), .log_clear_u(log_clear_u),
        .port_st(port_st),
        .clk(clk), .rst(rst), .now_cyc(now_cyc),
        .c_valid(cv), .c_msg(cmsg), .c_ready(crdy),
        .lg_push(rg_lgp), .lg_rec(rg_lgr), .lg_room(rg_room),
        .log_clr_v(clr_v), .log_clr_rec(clr_rec), .kind_en(kind_en), .log_drops(log_drops), .log_seq(log_seq),
        .st_v(el_v & el_r), .st_rec(el_d), .md_dst(md_dst),
        .c_oe_in(c_oe_in), .c_acc(c_acc), .c_rej(c_rej), .c_fill(c_fill), .c_canc(c_canc), .c_md(c_md),
        .c_rest_inc(c_ri), .c_rest_dec(c_rd), .c_rej_i(c_rej_i), .c_in_drop(in_drop),
        .c_lane_rx(4'd0), .c_lane_tx(lane_tx), .c_lane_drop(lane_drop), .c_tx_abort(c_tx_abort),
        .c_dg_in(mrdy & mv & md[282]), .c_dg_out(dg_out), .sessions(nsess), .md_seq(md_seq), .epoch(oe_epoch));
endmodule
`default_nettype wire
