// 4 x 10GBASE-R on the KU5P board's QSFP28 cage (40G-to-4x10G breakout), license-free:
//   GTY quad 227 from the GT wizard (gen_ip.tcl: gty10g_full = QPLL0 + lane 0, gty10g_ch = lanes 1-3),
//   10.3125 Gb/s from the 100 MHz QSFP oscillator (QPLL0 fractional N = 103.125),
//   per lane (GTLL_LANES, default lanes 1 and 2) either the low-latency GTY path (gt_lane LL: 64B66B sync gearbox,
//   TX/RX buffer bypass, 64-bit data + 2-bit header per edge of BUFGCE-gated 161.13 MHz user clocks, 32 of 33
//   edges = 156.25 M per second) or the buffered one (64B66B_ASYNC gearbox, TX/RX buffers, 156.25 MHz),
//   open-source PCS eth_phy_10g from verilog-ethernet (MIT, rtl/verilog-ethernet), as in Corundum.
//
// Lane n = QSFP Tx/Rx(n+1) = GTY X0Y(12+n) = breakout end n+1 (schematic: Rx1 -> MGT227_RX0 ... ).
//
// Each lane carries a 10G MAC + reply-only responder (link_port/echo_core from k7_link): ARP for
// its IP, ping, UDP echo on port 7. MAC and IP per lane come from registers (`addr_cfg`).
//
// Everything that leaves this module for the register block is in the `clk` domain
// (PCIe user_clk, 250 MHz): `stat` (quasi-static, 2-flop synchronized) and the per-second
// rates (sampled once a second, held stable between samples).
`default_nettype none
module qsfp10g #(
    parameter integer CLK_HZ = 250_000_000,
    // low-latency lanes (gt_lane LL: sync gearbox, buffer bypass, gated 161.13 MHz clocks), the rest buffered. Lane 0
    // owns the QPLL and stays buffered. Default lanes 1 (K7 trader) and 2 (zlab client): all four low-latency lanes
    // did not fit the clock routing (place_design 30-678, 58cc162).
    parameter [3:0]   GTLL_LANES = 4'b0110
) (
    input  wire         clk,          // register clock (PCIe user_clk)
    input  wire         rst,
    // QSFP28
    input  wire         refclk_p, refclk_n,   // 100 MHz, MGTREFCLK0_227
    input  wire [3:0]   rx_p, rx_n,
    output wire [3:0]   tx_p, tx_n,
    // controls (clk domain, static)
    input  wire         gt_reset,     // reset all four lanes (wizard reset_all)
    input  wire [3:0]   lane_reset,   // per lane RX datapath reset
    input  wire [3:0]   rx_pol,
    input  wire [3:0]   tx_pol,
    input  wire [2:0]   loopback,     // GTY LOOPBACK, all lanes (0 normal, 2 near-end PMA, 4 far-end PMA)
    input  wire [4:0]   tx_diff,      // TXDIFFCTRL, all lanes
    input  wire [4*80-1:0] addr_cfg,  // per lane {MAC[47:0], IP[31:0]}, clk domain, quasi-static
    output reg  [4*256-1:0] port_st = 0,  // per lane MAC counters (link_port order), clk domain
    // ku5p_exchange: per lane TX clock / reset, aux TX frames into the MAC (between responder
    // frames) and the MAC RX tap (good frames only: RX frame FIFO), all in that lane's TX clock
    output wire [3:0]   lane_txclk,
    output wire [3:0]   lane_txrst,
    input  wire [4*64-1:0] a_tdata,
    input  wire [4*8-1:0]  a_tkeep,
    input  wire [3:0]   a_tvalid,
    output wire [3:0]   a_tready,
    input  wire [3:0]   a_tlast,
    input  wire [3:0]   a_tuser,
    output wire [4*64-1:0] r_tdata,
    output wire [4*8-1:0]  r_tkeep,
    output wire [3:0]   r_beat,
    output wire [3:0]   r_tlast,
    output wire [3:0]   r_tuser,
    output wire [3:0]   r_tfirst,         // the r_* tap is cut-through, in the lane's RX clock (link_port)
    output wire [3:0]   lane_rxclk,
    output wire [3:0]   lane_rxrst,
    output wire [3:0]   lane_txufl,       // per lane: the MAC sent a frame with /E/ after a TX underflow (lane TX clock)
    output wire [4*64-1:0] r_ts,           // core cycle count at the frame's first beat in the MAC RX
    input  wire         ts_clk,            // core clock and its cycle counter (for r_ts)
    input  wire [63:0]  ts_cyc,
    // status, clk domain
    output wire [31:0]  stat,         // see below
    output wire [127:0] lane_stat,    // 4 x 32 bit
    output wire [32*6*4-1:0] lane_rates,  // per lane: rx clk Hz, idle/s, LF/s, RF/s, bad blocks/s, SOF/s
    output wire [31:0]  tx_hz,        // TX PCS clock rate
    input  wire         freerun       // 100 MHz free-running (the system oscillator, top.v)
);
    // ---------------- reference clock, free-running clock ----------------
    wire refclk;
    IBUFDS_GTE4 #(.REFCLK_EN_TX_PATH(1'b0), .REFCLK_HROW_CK_SEL(2'b00), .REFCLK_ICNTL_RX(2'b00)) u_refbuf (
        .I(refclk_p), .IB(refclk_n), .CEB(1'b0), .O(refclk), .ODIV2());

    // controls into the free-running domain
    (* ASYNC_REG = "TRUE" *) reg [4:0] ctl_s1 = 5'h1F, ctl_s2 = 5'h1F;
    always @(posedge freerun) begin
        ctl_s1 <= {lane_reset, gt_reset | rst};
        ctl_s2 <= ctl_s1;
    end
    // power-on reset in the free-running domain (~1.3 ms), then the wizards start
    reg [16:0] por_cnt = 17'd0;
    reg        por = 1'b1;
    always @(posedge freerun) begin
        if (!por_cnt[16]) por_cnt <= por_cnt + 17'd1;
        por <= ~por_cnt[16];
    end
    wire reset_all = por | ctl_s2[0];

    // ---------------- 4 lanes ----------------
    wire       qpll0lock, qpll0outclk, qpll0outrefclk;
    wire [3:0] ql_o, qc_o, qr_o;           // only lane 0's wizard has the COMMON (QPLL0)
    assign qpll0lock = ql_o[0]; assign qpll0outclk = qc_o[0]; assign qpll0outrefclk = qr_o[0];
    wire [3:0] tx_done, rx_done, tx_active, rx_active, pgood, cdrlock, bb_err;
    wire [3:0] txclk, rxclk;
    wire [3:0] block_lock, high_ber, rx_status;
    wire [31:0] wd_retries, wd_episodes;   // per lane, Gray, freerun domain (rx_lock_wd)
    wire [3:0] ev_idle, ev_lf, ev_rf, ev_bad, ev_sof;
    wire [4*256-1:0] st_raw;
    wire [3:0]       st_tgl;

    localparam [63:0] IDLE_D = 64'h0707070707070707;
    localparam [7:0]  IDLE_C = 8'hFF;

    function is_lf; input [63:0] d; input [7:0] c;
        is_lf = (c[0] && d[7:0]==8'h9C && d[31:8]==24'h010000) || (c[4] && d[39:32]==8'h9C && d[63:40]==24'h010000);
    endfunction
    function is_rf; input [63:0] d; input [7:0] c;
        is_rf = (c[0] && d[7:0]==8'h9C && d[31:8]==24'h020000) || (c[4] && d[39:32]==8'h9C && d[63:40]==24'h020000);
    endfunction

    genvar g;
    generate for (g = 0; g < 4; g = g + 1) begin : ln
        // static controls into the free-running clock (polarity, loopback, swing are GT async inputs)
        reg rxpol_r = 1'b0, txpol_r = 1'b0;
        reg [2:0] lb_r = 3'd0;
        reg [4:0] diff_r = 5'b11000;
        always @(posedge freerun) begin
            rxpol_r <= rx_pol[g]; txpol_r <= tx_pol[g]; lb_r <= loopback; diff_r <= tx_diff;
        end

        // GT (sync gearbox, buffer bypass), gated PCS clocks, PCS, RX lock watchdog: gt_lane below
        wire [63:0] xgmii_rxd, xgmii_txd;
        wire [7:0]  xgmii_rxc, xgmii_txc;
        wire        bad_block, tx_rst, rx_rst;
        gt_lane #(.FULL(g == 0), .LL(GTLL_LANES[g])) u_lane (
            .freerun(freerun), .refclk(refclk), .reset_all(reset_all), .manual(ctl_s2[1 + g]),
            .qpll0lock_o(ql_o[g]), .qpll0outclk_o(qc_o[g]), .qpll0outrefclk_o(qr_o[g]),
            .qpll0lock_i(qpll0lock), .qpll0outclk_i(qpll0outclk), .qpll0outrefclk_i(qpll0outrefclk),
            .rx_p(rx_p[g]), .rx_n(rx_n[g]), .tx_p(tx_p[g]), .tx_n(tx_n[g]),
            .rxpol(rxpol_r), .txpol(txpol_r), .loopback(lb_r), .tx_diff(diff_r),
            .txclk(txclk[g]), .tx_rst(tx_rst), .rxclk(rxclk[g]), .rx_rst(rx_rst),
            .xgmii_txd(xgmii_txd), .xgmii_txc(xgmii_txc), .xgmii_rxd(xgmii_rxd), .xgmii_rxc(xgmii_rxc),
            .tx_done(tx_done[g]), .rx_done(rx_done[g]), .tx_active(tx_active[g]), .rx_active(rx_active[g]),
            .pgood(pgood[g]), .cdrlock(cdrlock[g]), .bb_err(bb_err[g]),
            .block_lock(block_lock[g]), .high_ber(high_ber[g]), .rx_status(rx_status[g]), .bad_block(bad_block),
            .wd_retries(wd_retries[8*g +: 8]), .wd_episodes(wd_episodes[8*g +: 8])
        );

        // MAC + responder. MAC/IP: quasi-static register values, 2-flop synchronized into the
        // lane's TX clock (a change can garble at most the frame in flight).
        (* ASYNC_REG = "TRUE" *) reg [79:0] cfg_s1 = 80'd0, cfg_s2 = 80'd0;
        always @(posedge txclk[g]) begin
            cfg_s1 <= addr_cfg[80*g +: 80];
            cfg_s2 <= cfg_s1;
        end
        assign lane_txclk[g] = txclk[g];
        assign lane_rxclk[g] = rxclk[g];
        assign lane_rxrst[g] = rx_rst;
        assign lane_txrst[g] = tx_rst;
        link_port #(.SNAP_BITS(16)) u_port (
            .tx_clk(txclk[g]), .tx_rst(tx_rst), .rx_clk(rxclk[g]), .rx_rst(rx_rst),
            .local_mac(cfg_s2[79:32]), .local_ip(cfg_s2[31:0]),
            .xgmii_txd(xgmii_txd), .xgmii_txc(xgmii_txc), .xgmii_rxd(xgmii_rxd), .xgmii_rxc(xgmii_rxc),
            .st(st_raw[256*g +: 256]), .st_tgl(st_tgl[g]), .act(),
            .a_tdata(a_tdata[64*g +: 64]), .a_tkeep(a_tkeep[8*g +: 8]), .a_tvalid(a_tvalid[g]),
            .a_tready(a_tready[g]), .a_tlast(a_tlast[g]), .a_tuser(a_tuser[g]),
            .r_tdata(r_tdata[64*g +: 64]), .r_tkeep(r_tkeep[8*g +: 8]), .r_beat(r_beat[g]),
            .r_tlast(r_tlast[g]), .r_tuser(r_tuser[g]), .r_tfirst(r_tfirst[g]), .tx_ufl(lane_txufl[g]),
            .ts_clk(ts_clk), .ts_cyc(ts_cyc), .r_ts(r_ts[64*g +: 64])
        );
        // RX classification (registered)
        reg e_idle = 0, e_lf = 0, e_rf = 0, e_bad = 0, e_sof = 0;
        always @(posedge rxclk[g]) begin
            e_idle <= (xgmii_rxc == IDLE_C) && (xgmii_rxd == IDLE_D);
            e_lf   <= is_lf(xgmii_rxd, xgmii_rxc);
            e_rf   <= is_rf(xgmii_rxd, xgmii_rxc);
            e_bad  <= bad_block;
            e_sof  <= (xgmii_rxc[0] && xgmii_rxd[7:0] == 8'hFB) || (xgmii_rxc[4] && xgmii_rxd[39:32] == 8'hFB);
        end
        assign ev_idle[g] = e_idle; assign ev_lf[g] = e_lf; assign ev_rf[g] = e_rf;
        assign ev_bad[g]  = e_bad;  assign ev_sof[g] = e_sof;
    end endgenerate

    // ---------------- MAC counter snapshots into clk ----------------
    // link_port holds each snapshot for 2^16 TX cycles (0.4 ms) after flipping st_tgl.
    generate for (g = 0; g < 4; g = g + 1) begin : pst
        (* ASYNC_REG = "TRUE" *) reg [2:0] t = 3'd0;
        always @(posedge clk) begin
            t <= {t[1:0], st_tgl[g]};
            if (t[2] != t[1]) port_st[256*g +: 256] <= st_raw[256*g +: 256];
        end
    end endgenerate


    // ---------------- per-second rates (clk domain) ----------------
    // The 1 s window is timed from the 100 MHz system oscillator (freerun), not from clk: on
    // oldgamer the PCIe reference (and so user_clk) runs about 2 % fast.
    reg [26:0] sec_cnt = 0;
    reg        sec_t = 1'b0;
    always @(posedge freerun) begin
        sec_cnt <= (sec_cnt == 27'd99_999_999) ? 27'd0 : sec_cnt + 1'b1;
        if (sec_cnt == 27'd99_999_999) sec_t <= ~sec_t;
    end
    (* ASYNC_REG = "TRUE" *) reg [2:0] sec_s = 3'd0;
    reg sec_tick = 1'b0;
    always @(posedge clk) begin
        sec_s    <= {sec_s[1:0], sec_t};
        sec_tick <= sec_s[2] ^ sec_s[1];
    end
    rate_meter m_tx (.cclk(txclk[0]), .ev(1'b1), .sclk(clk), .tick(sec_tick), .rate(tx_hz));
    generate for (g = 0; g < 4; g = g + 1) begin : rm
        rate_meter m0 (.cclk(rxclk[g]), .ev(1'b1),       .sclk(clk), .tick(sec_tick), .rate(lane_rates[(6*g+0)*32 +: 32]));
        rate_meter m1 (.cclk(rxclk[g]), .ev(ev_idle[g]), .sclk(clk), .tick(sec_tick), .rate(lane_rates[(6*g+1)*32 +: 32]));
        rate_meter m2 (.cclk(rxclk[g]), .ev(ev_lf[g]),   .sclk(clk), .tick(sec_tick), .rate(lane_rates[(6*g+2)*32 +: 32]));
        rate_meter m3 (.cclk(rxclk[g]), .ev(ev_rf[g]),   .sclk(clk), .tick(sec_tick), .rate(lane_rates[(6*g+3)*32 +: 32]));
        rate_meter m4 (.cclk(rxclk[g]), .ev(ev_bad[g]),  .sclk(clk), .tick(sec_tick), .rate(lane_rates[(6*g+4)*32 +: 32]));
        rate_meter m5 (.cclk(rxclk[g]), .ev(ev_sof[g]),  .sclk(clk), .tick(sec_tick), .rate(lane_rates[(6*g+5)*32 +: 32]));
    end endgenerate

    // buffer-bypass alignment errors (the wizard's TX / RX buffer-bypass controllers): sticky per lane in gt_lane

    // ---------------- status into clk ----------------
    // stat: [0] QPLL0 lock  [7:4] gtpowergood  [11:8] tx reset done  [15:12] rx reset done
    //       [19:16] tx usrclk active  [23:20] rx usrclk active  [27:24] CDR lock
//       [31:28] per lane, by lane type: low-latency lanes (GTLL_LANES): a TX or RX buffer-bypass alignment error;
    //               buffered lanes: the async gearbox dropped RXDATAVALID (should never happen). Sticky, cleared by
    //               that lane's next RX reset (on buffered lanes too since 0x00100006: before, sticky until reconfig)
    // lane_stat[n]: [0] block lock  [1] high BER  [2] rx_status (lock, no high BER)
    //               [15:8] lock-loss episodes after a 10 ms qualified lock (rx_lock_wd), saturating at 255;
    //                      a link that never holds lock 10 ms counts 0 episodes: check [23:16] and the FCS count
    //               [23:16] RX datapath resets by the lock watchdog, bring-up included, saturating at 255
    wire [31:0] stat_raw = {bb_err, cdrlock, rx_active, tx_active, rx_done, tx_done, pgood, 3'd0, qpll0lock};
    wire [127:0] lane_raw;
    generate for (g = 0; g < 4; g = g + 1) begin : lr
        assign lane_raw[32*g +: 32] = {8'd0, wd_retries[8*g +: 8], wd_episodes[8*g +: 8], 5'd0, rx_status[g], high_ber[g], block_lock[g]};
    end endgenerate
    (* ASYNC_REG = "TRUE" *) reg [159:0] st_s1 = 0, st_s2 = 0;
    always @(posedge clk) begin
        st_s1 <= {lane_raw, stat_raw};
        st_s2 <= st_s1;
    end
    assign stat      = st_s2[31:0];
    // the watchdog counts cross in Gray code (one bit changes at a time, at most every ~2 ms): decode here
    function [7:0] g2b(input [7:0] x);
        integer i; begin g2b[7] = x[7]; for (i = 6; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ x[i]; end
    endfunction
    generate for (g = 0; g < 4; g = g + 1) begin : ls
        assign lane_stat[32*g +: 32] = {8'd0, g2b(st_s2[32 + 32*g + 16 +: 8]), g2b(st_s2[32 + 32*g + 8 +: 8]),
                                        st_s2[32 + 32*g +: 8]};
    end endgenerate
endmodule

// One QSFP lane: GTY wizard (gen_ip.tcl: 64B66B sync gearbox, 4-byte internal width, TX and RX buffer bypass, RX on
// the recovered clock), the gated PCS clocks, eth_phy_10g and rx_lock_wd. Also the unit under test of sim/tb_gtlat.sv.
//   TX: TXUSRCLK2 is 161.13 MHz (the fabric uses its own in-phase /2 BUFG_GT copy); TXSEQUENCE counts 0..32 on it and the GT takes no data at 32 (UG578 table 3-10,
//       64-bit user / 4-byte internal). txclk is a BUFGCE copy that skips the edge ending sequence 32, so the PCS
//       and MAC see 32 edges in 33 (156.25 M per second) and hold their output over the pause.
//   RX: RXUSRCLK2 follows the CDR (RXOUTCLKPMA); RXDATAVALID is low one cycle in 33. rxclk is a BUFGCE copy that
//       skips the edges ending those cycles, so the PCS never samples an invalid word.
//   The PCS (and everything on txclk / rxclk) comes out of reset once the wizard's reset and its buffer-bypass
//   alignment are both done; the wizard reruns the alignment after every reset (each rising reset-done).
//   rx_lock_wd: as before, its rx_dp_reset is the wizard's RX datapath reset (rxclk is the gated RX clock).
`default_nettype none
module gt_lane #(
    parameter FULL = 1,                 // 1: gty10g_full (owns QPLL0), 0: a channel on lane 0's QPLL0
    parameter LL   = 0,                 // 1: low latency (gty10g_ll_ch, needs FULL 0), 0: buffered (gty10g_full / gty10g_ch)
    parameter integer WD_FR_HZ = 100_000_000, WD_BACKSTOP_MS = 100, WD_QUAL_US = 10000  // rx_lock_wd (sim scales them)
) (
    input  wire        freerun, refclk, reset_all, manual,
    output wire        qpll0lock_o, qpll0outclk_o, qpll0outrefclk_o,
    input  wire        qpll0lock_i, qpll0outclk_i, qpll0outrefclk_i,
    input  wire        rx_p, rx_n,
    output wire        tx_p, tx_n,
    input  wire        rxpol, txpol,
    input  wire [2:0]  loopback,
    input  wire [4:0]  tx_diff,
    output wire        txclk, tx_rst, rxclk, rx_rst,
    input  wire [63:0] xgmii_txd,
    input  wire [7:0]  xgmii_txc,
    output wire [63:0] xgmii_rxd,
    output wire [7:0]  xgmii_rxc,
    output wire        tx_done, rx_done, tx_active, rx_active, pgood, cdrlock,
    output reg         bb_err = 1'b0,    // rxclk: a buffer-bypass error since the last RX reset (TX error synced in)
    output wire        block_lock, high_ber, rx_status, bad_block,
    output wire [7:0]  wd_retries, wd_episodes
);
    wire [63:0] txdata, rxdata;
    wire [5:0]  rxheader;
    wire [1:0]  rxdatavalid, rxheadervalid, phy_tx_hdr;
    wire        rxslip, rx_dp_reset, phy_rx_reset_req;
    wire        utx2, urx2;              // ungated TX / RX USRCLK2 (the wizard's BUFG_GTs)
    wire        rx_src, rxf2;             // RX source clock (RXOUTCLKPMA) and its fabric copy of RXUSRCLK2
    wire        tx_src, txf2;             // TX source clock (TXPROGDIVCLK) and its fabric copy of TXUSRCLK2
    wire        txpmad, rxpmad;           // PMA reset done: the user-clock BUFG_GTs are held cleared until then
    // ONE net per direction for the CLR of the wizard's USRCLK / USRCLK2 BUFG_GTs and the fabric's third /2 BUFG_GT:
    // separate nets could release the /2 dividers a source cycle apart (USRCLK2 and its fabric copy in anti-phase).
    // build.tcl checks it after opt_design (gt_clr_check.tcl).
    wire        txclr = ~txpmad, rxclr = ~rxpmad;
    wire        bb_txd, bb_rxd, bb_txe, bb_rxe;

    reg [5:0] seq = 6'd0;                // TXSEQUENCE (low-latency lanes; 0 and unused on buffered ones)
    reg       tce = 1'b1;
    if (LL) begin : llck
        // TX sequence counter and the TX PCS clock gate (as k7_trader's gearbox_tx: ce low over sequence 32). The
        // fabric runs on its own /2 BUFG_GT of the TX source clock (same CE / CLR as the wizard's USRCLK pair, which
        // then loads only the GT: GTYE4 Max Skew); seq drives TXSEQUENCE across to the GT's own TXUSRCLK2 (in phase).
        BUFG_GT u_txf (.I(tx_src), .CE(1'b1), .CEMASK(1'b0), .CLR(txclr), .CLRMASK(1'b0), .DIV(3'd1), .O(txf2));
        always @(posedge txf2) begin
            seq <= (seq == 6'd32) ? 6'd0 : seq + 6'd1;
            tce <= (seq != 6'd31);
        end
        BUFGCE u_txg (.I(txf2), .CE(tce), .O(txclk));
        // RX: the GT's RXUSRCLK / RXUSRCLK2 BUFG_GTs (in the wizard) load only the GT, so the pair stays skew-matched;
        // the fabric gets its own /2 BUFG_GT on the same source with the same CE (1) and CLR (~rxpmaresetdone, also
        // the wizard's), so all three leave reset phase-aligned (UG572 BUFG_GT_SYNC) after every PMA reset. A BUFGCE
        // straight off RXUSRCLK2 pulled that net across the die (BUFGCEs are only in the IO column).
        BUFG_GT u_rxf (.I(rx_src), .CE(1'b1), .CEMASK(1'b0), .CLR(rxclr), .CLRMASK(1'b0), .DIV(3'd1), .O(rxf2));
        BUFGCE u_rxg (.I(rxf2), .CE(rxdatavalid[0]), .O(rxclk));
    end else begin : bfck
        // buffered: 64B66B_ASYNC gearbox, 156.25 MHz user clocks, the PCS straight on them (as before 0x00100006)
        assign txclk = utx2; assign rxclk = urx2; assign txf2 = 1'b0; assign rxf2 = 1'b0;
        assign bb_txd = 1'b1; assign bb_rxd = 1'b1; assign bb_txe = 1'b0; assign bb_rxe = 1'b0;
    end

    if (FULL && LL) begin : bad
        initial $fatal(1, "gt_lane: a low-latency lane cannot own the QPLL (no gty10g_ll_full); lane 0 must be buffered");
    end
    if (FULL) begin : full
        gty10g_full u_gt (
            .gtwiz_userclk_tx_reset_in(1'b0),
            .gtwiz_userclk_tx_srcclk_out(), .gtwiz_userclk_tx_usrclk_out(),
            .gtwiz_userclk_tx_usrclk2_out(utx2), .gtwiz_userclk_tx_active_out(tx_active),
            .gtwiz_userclk_rx_reset_in(1'b0),
            .gtwiz_userclk_rx_srcclk_out(), .gtwiz_userclk_rx_usrclk_out(),
            .gtwiz_userclk_rx_usrclk2_out(urx2), .gtwiz_userclk_rx_active_out(rx_active),
            .gtwiz_reset_clk_freerun_in(freerun),
            .gtwiz_reset_all_in(reset_all),
            .gtwiz_reset_tx_pll_and_datapath_in(1'b0), .gtwiz_reset_tx_datapath_in(1'b0),
            .gtwiz_reset_rx_pll_and_datapath_in(1'b0), .gtwiz_reset_rx_datapath_in(rx_dp_reset),
            .gtwiz_reset_rx_cdr_stable_out(),
            .gtwiz_reset_tx_done_out(tx_done), .gtwiz_reset_rx_done_out(rx_done),
            .gtwiz_userdata_tx_in(txdata), .gtwiz_userdata_rx_out(rxdata),
            .gtrefclk00_in(refclk),
            .qpll0lock_out(qpll0lock_o), .qpll0outclk_out(qpll0outclk_o), .qpll0outrefclk_out(qpll0outrefclk_o),
            .gtyrxn_in(rx_n), .gtyrxp_in(rx_p),
            .loopback_in(loopback), .rxgearboxslip_in(rxslip), .rxpolarity_in(rxpol),
            .txdiffctrl_in(tx_diff), .txheader_in({4'd0, phy_tx_hdr}), .txpolarity_in(txpol),
            .txpostcursor_in(5'd0), .txprecursor_in(5'd0), .txsequence_in(7'd0),
            .gtpowergood_out(pgood), .gtytxn_out(tx_n), .gtytxp_out(tx_p),
            .rxbufstatus_out(), .rxcdrlock_out(cdrlock),
            .rxdatavalid_out(rxdatavalid), .rxheader_out(rxheader), .rxheadervalid_out(rxheadervalid),
            .rxpmaresetdone_out(rxpmad), .rxprgdivresetdone_out(), .rxstartofseq_out(),
            .txbufstatus_out(), .txpmaresetdone_out(txpmad), .txprgdivresetdone_out()
        );
    end else if (!LL) begin : ch
        assign qpll0lock_o = 1'b0; assign qpll0outclk_o = 1'b0; assign qpll0outrefclk_o = 1'b0;
        gty10g_ch u_gt (
            .gtwiz_userclk_tx_reset_in(1'b0),
            .gtwiz_userclk_tx_srcclk_out(), .gtwiz_userclk_tx_usrclk_out(),
            .gtwiz_userclk_tx_usrclk2_out(utx2), .gtwiz_userclk_tx_active_out(tx_active),
            .gtwiz_userclk_rx_reset_in(1'b0),
            .gtwiz_userclk_rx_srcclk_out(), .gtwiz_userclk_rx_usrclk_out(),
            .gtwiz_userclk_rx_usrclk2_out(urx2), .gtwiz_userclk_rx_active_out(rx_active),
            .gtwiz_reset_clk_freerun_in(freerun),
            .gtwiz_reset_all_in(reset_all),
            .gtwiz_reset_tx_pll_and_datapath_in(1'b0), .gtwiz_reset_tx_datapath_in(1'b0),
            .gtwiz_reset_rx_pll_and_datapath_in(1'b0), .gtwiz_reset_rx_datapath_in(rx_dp_reset),
            .gtwiz_reset_qpll0lock_in(qpll0lock_i), .gtwiz_reset_qpll0reset_out(),
            .gtwiz_reset_rx_cdr_stable_out(),
            .gtwiz_reset_tx_done_out(tx_done), .gtwiz_reset_rx_done_out(rx_done),
            .gtwiz_userdata_tx_in(txdata), .gtwiz_userdata_rx_out(rxdata),
            .qpll0clk_in(qpll0outclk_i), .qpll0refclk_in(qpll0outrefclk_i),
            .qpll1clk_in(1'b0), .qpll1refclk_in(1'b0),
            .gtyrxn_in(rx_n), .gtyrxp_in(rx_p),
            .loopback_in(loopback), .rxgearboxslip_in(rxslip), .rxpolarity_in(rxpol),
            .txdiffctrl_in(tx_diff), .txheader_in({4'd0, phy_tx_hdr}), .txpolarity_in(txpol),
            .txpostcursor_in(5'd0), .txprecursor_in(5'd0), .txsequence_in(7'd0),
            .gtpowergood_out(pgood), .gtytxn_out(tx_n), .gtytxp_out(tx_p),
            .rxbufstatus_out(), .rxcdrlock_out(cdrlock),
            .rxdatavalid_out(rxdatavalid), .rxheader_out(rxheader), .rxheadervalid_out(rxheadervalid),
            .rxpmaresetdone_out(rxpmad), .rxprgdivresetdone_out(), .rxstartofseq_out(),
            .txbufstatus_out(), .txpmaresetdone_out(txpmad), .txprgdivresetdone_out()
        );
    end else begin : chll
        assign qpll0lock_o = 1'b0; assign qpll0outclk_o = 1'b0; assign qpll0outrefclk_o = 1'b0;
        gty10g_ll_ch u_gt (
            .gtwiz_userclk_tx_reset_in(txclr),
            .gtwiz_userclk_tx_srcclk_out(tx_src), .gtwiz_userclk_tx_usrclk_out(),
            .gtwiz_userclk_tx_usrclk2_out(utx2), .gtwiz_userclk_tx_active_out(tx_active),
            .gtwiz_userclk_rx_reset_in(rxclr),
            .gtwiz_userclk_rx_srcclk_out(rx_src), .gtwiz_userclk_rx_usrclk_out(),
            .gtwiz_userclk_rx_usrclk2_out(urx2), .gtwiz_userclk_rx_active_out(rx_active),
            // buffer-bypass controllers held in reset while their user clock is not active (PG182): that clears
            // done_out at every PMA reset, so bb_txd / bb_rxd cannot stay 1 from the previous alignment and let the PCS
            // out of reset for the ~2 cycles between reset done and the controller's start (tb_gtll checks it)
            .gtwiz_buffbypass_tx_reset_in(~tx_active), .gtwiz_buffbypass_tx_start_user_in(1'b0),
            .gtwiz_buffbypass_tx_done_out(bb_txd), .gtwiz_buffbypass_tx_error_out(bb_txe),
            .gtwiz_buffbypass_rx_reset_in(~rx_active), .gtwiz_buffbypass_rx_start_user_in(1'b0),
            .gtwiz_buffbypass_rx_done_out(bb_rxd), .gtwiz_buffbypass_rx_error_out(bb_rxe),
            .gtwiz_reset_clk_freerun_in(freerun),
            .gtwiz_reset_all_in(reset_all),
            .gtwiz_reset_tx_pll_and_datapath_in(1'b0), .gtwiz_reset_tx_datapath_in(1'b0),
            .gtwiz_reset_rx_pll_and_datapath_in(1'b0), .gtwiz_reset_rx_datapath_in(rx_dp_reset),
            .gtwiz_reset_qpll0lock_in(qpll0lock_i), .gtwiz_reset_qpll0reset_out(),
            .gtwiz_reset_rx_cdr_stable_out(),
            .gtwiz_reset_tx_done_out(tx_done), .gtwiz_reset_rx_done_out(rx_done),
            .gtwiz_userdata_tx_in(txdata), .gtwiz_userdata_rx_out(rxdata),
            .qpll0clk_in(qpll0outclk_i), .qpll0refclk_in(qpll0outrefclk_i),
            .qpll1clk_in(1'b0), .qpll1refclk_in(1'b0),
            .gtyrxn_in(rx_n), .gtyrxp_in(rx_p),
            .loopback_in(loopback), .rxgearboxslip_in(rxslip), .rxpolarity_in(rxpol),
            .txdiffctrl_in(tx_diff), .txheader_in({4'd0, phy_tx_hdr}), .txpolarity_in(txpol),
            .txpostcursor_in(5'd0), .txprecursor_in(5'd0), .txsequence_in({1'b0, seq}),
            .gtpowergood_out(pgood), .gtytxn_out(tx_n), .gtytxp_out(tx_p),
            .rxbufstatus_out(), .rxcdrlock_out(cdrlock),
            .rxdatavalid_out(rxdatavalid), .rxheader_out(rxheader), .rxheadervalid_out(rxheadervalid),
            .rxpmaresetdone_out(rxpmad), .rxstartofseq_out(),
            .txbufstatus_out(), .txpmaresetdone_out(txpmad), .txprgdivresetdone_out()
        );
    end

    // PCS resets: held until the wizard's reset and its buffer-bypass alignment are both done
    rst_sync u_txrst (.clk(txclk), .arst(~(tx_done & bb_txd)), .rst(tx_rst));
    rst_sync u_rxrst (.clk(rxclk), .arst(~(rx_done & bb_rxd)), .rst(rx_rst));
    // bb_err: low-latency lanes: a TX / RX buffer-bypass alignment error; buffered lanes: the async gearbox dropped
    // RXDATAVALID (it should never; the pre-0x00100006 QSTAT [31:28] meaning)
    // (each error bit synchronized on its own, then ORed: bb_txe is in the TX user clock, bb_rxe in the RX one)
    (* ASYNC_REG = "TRUE" *) reg [1:0] bbt_s = 2'b00, bbr_s = 2'b00;
    always @(posedge rxclk) begin
        bbt_s <= {bbt_s[0], bb_txe};
        bbr_s <= {bbr_s[0], bb_rxe};
        if (rx_rst) bb_err <= 1'b0; else if (LL ? (bbt_s[1] | bbr_s[1]) : ~rxdatavalid[0]) bb_err <= 1'b1;
    end

    rx_lock_wd #(.FR_HZ(WD_FR_HZ), .BACKSTOP_MS(WD_BACKSTOP_MS), .QUAL_US(WD_QUAL_US)) u_wd (
        .freerun(freerun), .rxclk(rxclk), .rx_rst(rx_rst), .reset_req(phy_rx_reset_req),
        .block_lock(block_lock), .manual(manual), .rx_dp_reset(rx_dp_reset),
        .retries_gray(wd_retries), .episodes_gray(wd_episodes));

    eth_phy_10g #(
        .DATA_WIDTH(64), .HDR_WIDTH(2), .BIT_REVERSE(1), .SCRAMBLER_DISABLE(0), .PRBS31_ENABLE(0),
        .TX_SERDES_PIPELINE(0), .RX_SERDES_PIPELINE(0),
        .BITSLIP_HIGH_CYCLES(1), .BITSLIP_LOW_CYCLES(8), .COUNT_125US(125000/6.4)
    ) u_phy (
        .rx_clk(rxclk), .rx_rst(rx_rst), .tx_clk(txclk), .tx_rst(tx_rst),
        .xgmii_txd(xgmii_txd), .xgmii_txc(xgmii_txc), .xgmii_rxd(xgmii_rxd), .xgmii_rxc(xgmii_rxc),
        .serdes_tx_data(txdata), .serdes_tx_hdr(phy_tx_hdr),
        .serdes_rx_data(rxdata), .serdes_rx_hdr(rxheader[1:0]),
        .serdes_rx_bitslip(rxslip), .serdes_rx_reset_req(phy_rx_reset_req),
        .tx_bad_block(), .rx_error_count(), .rx_bad_block(bad_block),
        .rx_sequence_error(), .rx_block_lock(block_lock), .rx_high_ber(high_ber),
        .rx_status(rx_status),
        .cfg_tx_prbs31_enable(1'b0), .cfg_rx_prbs31_enable(1'b0)
    );
endmodule
`default_nettype wire

module rst_sync (input wire clk, input wire arst, output wire rst);
    (* ASYNC_REG = "TRUE" *) reg [2:0] r = 3'b111;
    always @(posedge clk or posedge arst)
        if (arst) r <= 3'b111; else r <= {r[1:0], 1'b0};
    assign rst = r[2];
endmodule

// Counts ev pulses in cclk; every sclk tick reports the delta since the last tick.
module rate_meter (
    input  wire        cclk, input wire ev,
    input  wire        sclk, input wire tick,
    output reg  [31:0] rate = 0
);
    reg [31:0] cnt = 0, gray = 0;
    always @(posedge cclk) begin
        cnt  <= cnt + ev;
        gray <= cnt ^ (cnt >> 1);
    end
    (* ASYNC_REG = "TRUE" *) reg [31:0] g1 = 0, g2 = 0;
    reg [31:0] bin, last = 0;
    integer i;
    always @(*) begin
        bin[31] = g2[31];
        for (i = 30; i >= 0; i = i - 1) bin[i] = bin[i+1] ^ g2[i];
    end
    always @(posedge sclk) begin
        g1 <= gray; g2 <= g1;
        if (tick) begin rate <= bin - last; last <= bin; end
    end
endmodule
`default_nettype wire
