// 10GBASE-R PCS bring-up on both SFP+ cages of the xc7k325t board, license-free:
//   GTX from the free 7-series GT wizard (raw 64-bit, 10.3125 Gb/s, QPLL); SFP A (the trading link) in TX and
//   RX buffer bypass (gtx_ll_lane.v, IP gtx10g_ll), SFP B buffered (IP gtx10g),
//   fabric gearbox (gearbox.v), and the open-source PCS eth_phy_10g from
//   verilog-ethernet (MIT, rtl/verilog-ethernet). In k7_link both cages carry the
//   XGMII of a MAC (link_port.v, ports *_a and *_b).
//
// LEDs: 0 heartbeat (100 MHz sys clk)   1 QPLL lock
//       2 TX + RX reset done (A and B)  3 SFP A block lock
//       4 SFP B block lock              5 heartbeat from the TX PCS clock (156.25 MHz avg)
// JTAG: status_vio (read_status.tcl).
// GT RX lock recovery: rx_lock_wd.v per cage (eth_phy_10g's RX reset request and a 100 ms no-lock
// backstop restart that cage's RX through the wizard's RX FSM; after 0.75 s without a qualified lock,
// and if the wizard's DFE hold may be set, rx_wd_esc pulses its soft_reset_rx_in, at most every 10 s;
// counts on `rxwd`).
// In k7_nic this is a submodule of top.v; status also goes out (clk domain) for the
// PCIe BAR0 registers. `stat` and `rates` are valid in the clk domain; `rates_tgl`
// flips on the clk edge where the per-second rates update (they then hold for 1 s).
`default_nettype none
module eth10g (
    input  wire       clk,            // 100 MHz
    output wire [5:0] led,
    output wire [31:0]  stat,         // {st_b, st_a, misc}
    output wire [255:0] rates,        // {r_rf_b, r_lf_b, r_idle_b, r_rf_a, r_lf_a, r_idle_a, hz_rx_a, hz_tx}
    output reg          rates_tgl = 1'b0,
    input  wire       sfp_refclk_p, sfp_refclk_n,
    input  wire       sfp_a_rx_p, sfp_a_rx_n,
    output wire       sfp_a_tx_p, sfp_a_tx_n,
    output wire       sfp_a_tx_disable,
    input  wire       sfp_b_rx_p, sfp_b_rx_n,
    output wire       sfp_b_tx_p, sfp_b_tx_n,
    output wire       sfp_b_tx_disable,
    // SFP A XGMII for the MAC (k7_udp): TX side on tx_pcs_clk, RX side on rx_pcs_clk_a
    output wire        tx_pcs_clk_o,
    output wire        tx_pcs_rst_o,
    input  wire [63:0] xgmii_txd_a,
    input  wire [7:0]  xgmii_txc_a,
    output wire        rx_pcs_clk_a,
    output wire        rx_pcs_rst_a,
    output wire [63:0] xgmii_rxd_a,
    output wire [7:0]  xgmii_rxc_a,
    // the same for SFP B
    input  wire [63:0] xgmii_txd_b,
    input  wire [7:0]  xgmii_txc_b,
    output wire        rx_pcs_clk_b,
    output wire        rx_pcs_rst_b,
    output wire [63:0] xgmii_rxd_b,
    output wire [7:0]  xgmii_rxc_b,
    output reg  [1:0]  link = 2'b00,  // clk domain, {B, A}: block lock, low BER, no faults in the last second
    output reg  [47:0] rxwd = 48'd0   // clk domain, Gray-coded bytes {escalations B, A, restarts B, A, retries B, A}
);
    // ---------------- power-on reset (~10 ms) + VIO controls ----------------
    reg [19:0] por_cnt = 0;
    reg        por     = 1'b1;
    always @(posedge clk) begin
        if (por_cnt != 20'hFFFFF) por_cnt <= por_cnt + 1'b1;
        por <= (por_cnt != 20'hFFFFF);
    end
    wire       vio_rst;
    wire       vio_txhold;     // tx-k7-gtll-txexp: 1 = SFP A TXDLYEN low once the TX is aligned (delay aligner held)
    wire [1:0] vio_rxpol, vio_txpol;
    wire       reset = por | vio_rst;

    assign sfp_a_tx_disable = 1'b0;
    assign sfp_b_tx_disable = 1'b0;

    // ---------------- reference clock, QPLL ----------------
    wire refclk;
    IBUFDS_GTE2 u_refbuf (.I(sfp_refclk_p), .IB(sfp_refclk_n), .CEB(1'b0), .O(refclk), .ODIV2());

    wire qplllock, qpllrefclklost, qpllreset_req, qplloutclk, qplloutrefclk;
    GTXE2_COMMON #(
        .SIM_RESET_SPEEDUP("FALSE"), .SIM_QPLLREFCLK_SEL(3'b001), .SIM_VERSION("4.0"),
        .BIAS_CFG(64'h0000040000001000), .COMMON_CFG(32'h00000000),
        .QPLL_CFG(27'h0680181), .QPLL_CLKOUT_CFG(4'b0000),
        .QPLL_COARSE_FREQ_OVRD(6'b010000), .QPLL_COARSE_FREQ_OVRD_EN(1'b0),
        .QPLL_CP(10'b0000011111), .QPLL_CP_MONITOR_EN(1'b0), .QPLL_DMONITOR_SEL(1'b0),
        .QPLL_FBDIV(10'b0101000000),      // N = 66: 156.25 MHz * 66 = 10.3125 GHz
        .QPLL_FBDIV_MONITOR_EN(1'b0), .QPLL_FBDIV_RATIO(1'b0),
        .QPLL_INIT_CFG(24'h000006), .QPLL_LOCK_CFG(16'h21E8), .QPLL_LPF(4'b1111),
        .QPLL_REFCLK_DIV(1)
    ) u_qpll (
        .DRPADDR(8'd0), .DRPCLK(1'b0), .DRPDI(16'd0), .DRPDO(), .DRPEN(1'b0), .DRPRDY(), .DRPWE(1'b0),
        .GTGREFCLK(1'b0), .GTNORTHREFCLK0(1'b0), .GTNORTHREFCLK1(1'b0),
        .GTREFCLK0(refclk), .GTREFCLK1(1'b0), .GTSOUTHREFCLK0(1'b0), .GTSOUTHREFCLK1(1'b0),
        .QPLLOUTCLK(qplloutclk), .QPLLOUTREFCLK(qplloutrefclk), .REFCLKOUTMONITOR(),
        .QPLLDMONITOR(), .QPLLFBCLKLOST(), .QPLLLOCK(qplllock), .QPLLLOCKDETCLK(clk),
        .QPLLLOCKEN(1'b1), .QPLLOUTRESET(1'b0), .QPLLPD(1'b0), .QPLLREFCLKLOST(qpllrefclklost),
        .QPLLREFCLKSEL(3'b001), .QPLLRESET(qpllreset_req | por), .QPLLRSVD1(16'd0), .QPLLRSVD2(5'b11111),
        .BGBYPASSB(1'b1), .BGMONITORENB(1'b1), .BGPDB(1'b1), .BGRCALOVRD(5'b11111),
        .PMARSVD(8'd0), .RCALENB(1'b1)
    );

    // ---------------- TX user clocks (322.27 / 161.13 MHz) ----------------
    // From SFP A's TXOUTCLK (TXOUTCLKSEL = TXPLLREFCLK_DIV1: the 156.25 MHz reference, out of the GT): the TX
    // buffer bypass needs TXUSRCLK derived from it (gtx_ll_lane.v). SFP B's TX (buffered) runs on the same
    // clocks. MMCM reset: por, and SFP A's TX startup FSM's MMCM reset until the MMCM has first locked after
    // that FSM released it (tx_up; TXPLLREFCLK_DIV1 does not depend on the GT's reset or alignment, so a lane
    // that never aligns does not keep resetting the TX clocks). After that the TX clocks (the trader's clock)
    // run through every GT soft reset / FSM retry (tb_gtll MODE 1 checks TXOUTCLK, the MMCM lock and the PCS
    // clock through one). A lost MMCM lock after tx_up: the wizard's TX FSM has no lock monitor once done, so a
    // watchdog here (tx_wd) resets the MMCM itself: lock low for 20 us -> a 1 us reset pulse -> up to 100 us for
    // the relock, then again (tb_gtll MODE 3). The FSM's own MMCM reset also passes while the lock is low.
    wire txusrclk, txusrclk2, txclk2_raw, tx_mmcm_locked, txoutclk_a, txoutclk_a_bufg, tx_mmcm_rst_a;
    wire [1:0] tx_fsm_done, rx_fsm_done;   // {B, A}, clk domain
    (* ASYNC_REG = "TRUE" *) reg [1:0] txmlk_s = 2'b00;
    reg  tx_seen = 1'b0, tx_rel = 1'b0, tx_up = 1'b0;   // FSM MMCM reset seen high, then released; locked since
    always @(posedge clk) begin
        txmlk_s <= {txmlk_s[0], tx_mmcm_locked};
        if (por) begin tx_seen <= 1'b0; tx_rel <= 1'b0; tx_up <= 1'b0; end
        else begin
            if (tx_mmcm_rst_a) tx_seen <= 1'b1;
            if (tx_seen && !tx_mmcm_rst_a) tx_rel <= 1'b1;
            if (tx_rel && txmlk_s[1]) tx_up <= 1'b1;
        end
    end
    reg  [1:0]  twd_st = 2'd0;          // 0 watch, 1 reset pulse, 2 wait for relock
    reg  [13:0] twd_cnt = 14'd0;
    reg         twd_rst = 1'b0;
    reg  [7:0]  tx_wd_n = 8'd0;         // watchdog MMCM resets since por, saturating (status / tb)
    always @(posedge clk) begin
        if (por || !tx_up) begin twd_st <= 2'd0; twd_cnt <= 14'd0; twd_rst <= 1'b0; if (por) tx_wd_n <= 8'd0; end
        else case (twd_st)
            2'd0: if (txmlk_s[1]) twd_cnt <= 14'd0;
                  else if (twd_cnt == 14'd1999) begin
                      twd_st <= 2'd1; twd_cnt <= 14'd0; twd_rst <= 1'b1;
                      if (tx_wd_n != 8'hFF) tx_wd_n <= tx_wd_n + 8'd1;
                  end else twd_cnt <= twd_cnt + 14'd1;
            2'd1: if (twd_cnt == 14'd99) begin twd_st <= 2'd2; twd_cnt <= 14'd0; twd_rst <= 1'b0; end
                  else twd_cnt <= twd_cnt + 14'd1;
            default: if (txmlk_s[1] || twd_cnt == 14'd9999) begin twd_st <= 2'd0; twd_cnt <= 14'd0; end
                     else twd_cnt <= twd_cnt + 14'd1;
        endcase
    end
    // registered, so the reset cannot glitch
    reg  tx_mmcm_rst = 1'b1;
    always @(posedge clk) tx_mmcm_rst <= por | (tx_mmcm_rst_a & ~(tx_up & txmlk_s[1])) | twd_rst;
    BUFG u_txoutbufg (.I(txoutclk_a), .O(txoutclk_a_bufg));
`ifdef TXCLK_PLL
    usrclk_pll u_txmmcm (                 // tx-k7-gtll-txexp E2: PLLE2 (M 33, D 4) instead of the MMCM
`else
    usrclk_mmcm #(.CLKIN_PERIOD(6.400), .MULT(33.0), .DIV(4), .BW("HIGH")) u_txmmcm (   // E1: BANDWIDTH HIGH
`endif
        .clkin(txoutclk_a_bufg), .rst(tx_mmcm_rst), .usrclk(txusrclk), .usrclk2(txusrclk2),
        .usrclk2_raw(txclk2_raw), .locked(tx_mmcm_locked));

    // ---------------- GTX channels (gt0 = SFP A, gt1 = SFP B) ----------------
    wire [1:0]  rxoutclk, rx_mmcm_rst, rx_mmcm_locked, rxresetdone, txresetdone;
    wire [1:0]  phal_done;           // SFP A buffer-bypass alignment done {RX, TX} (clk domain)
    wire [1:0]  rxusrclk, rxusrclk2, rxclk2_raw;
    wire [63:0] rxdata0, rxdata1, txdata0, txdata1;
    wire [1:0]  block_lock;
    // rx_lock_wd (per channel, below) drives the wizard's data_valid: block lock synchronised into clk,
    // held low for 150 us when the watchdog fires, which makes the wizard's RX FSM restart that channel's
    // RX (GTRXRESET + RX MMCM reset, no QPLL reset); see rx_lock_wd.v
    wire [1:0]  wd_dv;
    wire [7:0]  wd_retries [0:1];
    wire [7:0]  wd_restarts [0:1];
    // escalation (rx_wd_esc, below): soft_reset_rx_in restarts both RX FSMs (clears the DFE holds); TX and
    // the QPLL stay on `reset` only
    wire [1:0]  esc_req, esc_ack;
    wire        esc_rst;
    wire [7:0]  esc_a, esc_b;

    // SFP A: buffer bypass (manual phase alignment, wizard startup FSMs); owns the QPLL reset request
    gtx_ll_lane u_gta (
        .sysclk(clk), .soft_reset_tx(reset), .soft_reset_rx(reset | esc_rst),
        .tx_fsm_reset_done(tx_fsm_done[0]), .rx_fsm_reset_done(rx_fsm_done[0]),
        .data_valid(wd_dv[0]),
        .tx_mmcm_lock(tx_mmcm_locked), .tx_mmcm_reset(tx_mmcm_rst_a),
        .rx_mmcm_lock(rx_mmcm_locked[0]), .rx_mmcm_reset(rx_mmcm_rst[0]),
        .qplllock(qplllock), .qpllrefclklost(qpllrefclklost), .qpllreset(qpllreset_req),
        .qplloutclk(qplloutclk), .qplloutrefclk(qplloutrefclk),
        .rxusrclk(rxusrclk[0]), .rxusrclk2(rxusrclk2[0]), .rxdata(rxdata0),
        .gtxrxp(sfp_a_rx_p), .gtxrxn(sfp_a_rx_n), .rxoutclk(rxoutclk[0]), .rxpolarity(vio_rxpol[0]),
        .rxresetdone(rxresetdone[0]),
        .txusrclk(txusrclk), .txusrclk2(txusrclk2), .txdata(txdata0),
        .gtxtxn(sfp_a_tx_n), .gtxtxp(sfp_a_tx_p), .txoutclk(txoutclk_a), .txresetdone(txresetdone[0]),
        .txpolarity(vio_txpol[0]), .txdly_hold(vio_txhold),
        .tx_phalign_done(phal_done[0]), .rx_phalign_done(phal_done[1])
    );

    // SFP B: buffered, the wizard's own init (1-lane gtx10g); its QPLL reset request is not used (SFP A owns it)
    gtx10g u_gt (
        .sysclk_in(clk), .soft_reset_tx_in(reset), .soft_reset_rx_in(reset | esc_rst),
        .dont_reset_on_data_error_in(1'b0),
        .gt0_tx_fsm_reset_done_out(tx_fsm_done[1]), .gt0_rx_fsm_reset_done_out(rx_fsm_done[1]),
        .gt0_data_valid_in(wd_dv[1]),
        .gt0_tx_mmcm_lock_in(tx_mmcm_locked), .gt0_tx_mmcm_reset_out(),
        .gt0_rx_mmcm_lock_in(rx_mmcm_locked[1]), .gt0_rx_mmcm_reset_out(rx_mmcm_rst[1]),

        .gt0_drpaddr_in(9'd0), .gt0_drpclk_in(clk), .gt0_drpdi_in(16'd0), .gt0_drpdo_out(),
        .gt0_drpen_in(1'b0), .gt0_drprdy_out(), .gt0_drpwe_in(1'b0),
        .gt0_dmonitorout_out(), .gt0_loopback_in(3'd0), .gt0_rxrate_in(3'd0),
        .gt0_eyescanreset_in(1'b0), .gt0_rxuserrdy_in(1'b1), .gt0_eyescandataerror_out(),
        .gt0_eyescantrigger_in(1'b0), .gt0_rxcdrhold_in(1'b0),
        .gt0_rxusrclk_in(rxusrclk[1]), .gt0_rxusrclk2_in(rxusrclk2[1]), .gt0_rxdata_out(rxdata1),
        .gt0_rxprbserr_out(), .gt0_rxprbssel_in(3'd0), .gt0_rxprbscntreset_in(1'b0),
        .gt0_gtxrxp_in(sfp_b_rx_p), .gt0_gtxrxn_in(sfp_b_rx_n),
        .gt0_rxbufreset_in(1'b0), .gt0_rxbufstatus_out(), .gt0_rxdfelpmreset_in(1'b0),
        .gt0_rxmonitorout_out(), .gt0_rxmonitorsel_in(2'd0), .gt0_rxratedone_out(),
        .gt0_rxoutclk_out(rxoutclk[1]), .gt0_rxoutclkfabric_out(),
        .gt0_gtrxreset_in(1'b0), .gt0_rxpcsreset_in(1'b0), .gt0_rxpmareset_in(1'b0),
        .gt0_rxlpmen_in(1'b0), .gt0_rxpolarity_in(vio_rxpol[1]), .gt0_rxslide_in(1'b0),
        .gt0_rxresetdone_out(rxresetdone[1]),
        .gt0_txpostcursor_in(5'd0), .gt0_txprecursor_in(5'd0),
        .gt0_gttxreset_in(1'b0), .gt0_txuserrdy_in(1'b1),
        .gt0_txusrclk_in(txusrclk), .gt0_txusrclk2_in(txusrclk2),
        .gt0_txprbsforceerr_in(1'b0), .gt0_txbufstatus_out(),
        .gt0_txdiffctrl_in(4'b1110), .gt0_txinhibit_in(1'b0), .gt0_txmaincursor_in(7'd0),
        .gt0_txdata_in(txdata1), .gt0_gtxtxn_out(sfp_b_tx_n), .gt0_gtxtxp_out(sfp_b_tx_p),
        .gt0_txoutclk_out(), .gt0_txoutclkfabric_out(), .gt0_txoutclkpcs_out(),
        .gt0_txpcsreset_in(1'b0), .gt0_txpmareset_in(1'b0), .gt0_txresetdone_out(txresetdone[1]),
        .gt0_txpolarity_in(vio_txpol[1]), .gt0_txprbssel_in(3'd0),

        .gt0_qplllock_in(qplllock), .gt0_qpllrefclklost_in(qpllrefclklost),
        .gt0_qpllreset_out(),
        .gt0_qplloutclk_in(qplloutclk), .gt0_qplloutrefclk_in(qplloutrefclk)
    );

    // ---------------- RX user clocks per channel (from recovered RXOUTCLK) ----------------
    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : rxclk
        wire rxoutclk_bufg;
        BUFG u_bufg (.I(rxoutclk[g]), .O(rxoutclk_bufg));
        usrclk_mmcm #(.CLKIN_PERIOD(3.103), .MULT(4.0), .DIV(1)) u_mmcm (
            .clkin(rxoutclk_bufg), .rst(rx_mmcm_rst[g] | por), .usrclk(rxusrclk[g]),
            .usrclk2(rxusrclk2[g]), .usrclk2_raw(rxclk2_raw[g]), .locked(rx_mmcm_locked[g]));
    end endgenerate

    // ---------------- TX: one gearbox timing shared by both channels ----------------
    wire tx_gb_rst;
    // The TX PCS (both cages, and the trader on its clock) starts once the MMCM is locked and either cage's TX is
    // up: neither SFP B nor the trader waits on SFP A's alignment (or the other way round), and one cage's TX
    // FSM retry does not reset the other's PCS or the trader.
    rst_sync u_txgbrst (.clk(txusrclk2), .arst(~(tx_mmcm_locked & (tx_fsm_done[0] | tx_fsm_done[1]))), .rst(tx_gb_rst));

    // Gated PCS clock: 32 of every 33 cycles of 161.13 MHz = 156.25 MHz average.
    wire tx_ce, tx_pcs_clk, tx_pcs_rst;
    BUFGCE u_txpcsbuf (.I(txclk2_raw), .CE(tx_ce), .O(tx_pcs_clk));
    rst_sync u_txpcsrst (.clk(tx_pcs_clk), .arst(tx_gb_rst), .rst(tx_pcs_rst));

    localparam [63:0] IDLE_D = 64'h0707070707070707;
    localparam [7:0]  IDLE_C = 8'hFF;

    // ---------------- per channel PCS ----------------
    wire [63:0] txw [0:1];
    wire [63:0] rxw [0:1];
    assign rxw[0] = rxdata0;
    assign rxw[1] = rxdata1;
    assign txdata0 = txw[0];
    assign txdata1 = txw[1];

    wire [1:0] rx_pcs_clk;
    wire [1:0] high_ber, rx_status_w, rx_rst_w;
    wire [7:0] rx_errs [0:1];
    wire [63:0] xgmii_rxd [0:1];
    wire [7:0]  xgmii_rxc [0:1];

    // (0x00110004: the debug bit-reverse of each 64-bit GT word (vio_bitrev) is gone from both directions, together
    //  with the RX word register in front of gearbox_rx: GT RXDATA feeds the gearbox directly, one 6.2 ns cycle less)

    generate for (g = 0; g < 2; g = g + 1) begin : ch
        // TX
        wire [63:0] tx_data;
        wire [1:0]  tx_hdr;
        // only channel 0's gearbox drives the BUFGCE; both run in lockstep from the same reset
        wire        ce_g;
        gearbox_tx u_gbtx (.clk(txusrclk2), .rst(tx_gb_rst), .blk({tx_data, tx_hdr}), .ce(ce_g), .word(txw[g]));
        if (g == 0) begin : ce0
            assign tx_ce = ce_g;
        end

        // RX
        wire rx_gb_rst;
        rst_sync u_rxgbrst (.clk(rxusrclk2[g]), .arst(~(rx_mmcm_locked[g] & rxresetdone[g])), .rst(rx_gb_rst));

        wire [65:0] rx_blk;
        wire        rx_valid, bitslip, phy_rx_reset_req;
        reg         bitslip_d = 1'b0;
        always @(posedge rxusrclk2[g]) bitslip_d <= bitslip;
        gearbox_rx u_gbrx (.clk(rxusrclk2[g]), .rst(rx_gb_rst), .word(rxw[g]),
                           .slip(bitslip & ~bitslip_d), .blk(rx_blk), .valid(rx_valid));

        BUFGCE u_rxpcsbuf (.I(rxclk2_raw[g]), .CE(rx_valid), .O(rx_pcs_clk[g]));
        wire rx_pcs_rst;
        rst_sync u_rxpcsrst (.clk(rx_pcs_clk[g]), .arst(rx_gb_rst), .rst(rx_pcs_rst));
        assign rx_rst_w[g] = rx_pcs_rst;

        eth_phy_10g #(
            .DATA_WIDTH(64), .BIT_REVERSE(0), .SCRAMBLER_DISABLE(0), .PRBS31_ENABLE(0),
            .TX_SERDES_PIPELINE(0), .RX_SERDES_PIPELINE(0),
            .BITSLIP_HIGH_CYCLES(1), .BITSLIP_LOW_CYCLES(8), .COUNT_125US(125000/6.4)
        ) u_phy (
            .rx_clk(rx_pcs_clk[g]), .rx_rst(rx_pcs_rst), .tx_clk(tx_pcs_clk), .tx_rst(tx_pcs_rst),
            .xgmii_txd(g == 0 ? xgmii_txd_a : xgmii_txd_b), .xgmii_txc(g == 0 ? xgmii_txc_a : xgmii_txc_b),
            .xgmii_rxd(xgmii_rxd[g]), .xgmii_rxc(xgmii_rxc[g]),
            .serdes_tx_data(tx_data), .serdes_tx_hdr(tx_hdr),
            .serdes_rx_data(rx_blk[65:2]), .serdes_rx_hdr(rx_blk[1:0]),
            .serdes_rx_bitslip(bitslip), .serdes_rx_reset_req(phy_rx_reset_req),
            .tx_bad_block(), .rx_error_count(rx_errs[g][6:0]), .rx_bad_block(),
            .rx_sequence_error(), .rx_block_lock(block_lock[g]), .rx_high_ber(high_ber[g]),
            .rx_status(rx_status_w[g]),
            .cfg_tx_prbs31_enable(1'b0), .cfg_rx_prbs31_enable(1'b0)
        );
        assign rx_errs[g][7] = 1'b0;

        rx_lock_wd u_wd (.freerun(clk), .rxclk(rx_pcs_clk[g]), .rx_rst(rx_pcs_rst), .reset_req(phy_rx_reset_req),
            .block_lock(block_lock[g]), .gt_restart(rx_mmcm_rst[g]), .data_valid(wd_dv[g]),
            .retries_gray(wd_retries[g]), .restarts_gray(wd_restarts[g]),
            .esc_req(esc_req[g]), .esc_ack(esc_ack[g]), .soft_rx(reset | esc_rst));
    end endgenerate
    rx_wd_esc u_esc (.freerun(clk), .req(esc_req), .ack(esc_ack), .soft_reset_rx(esc_rst),
        .esc_gray_a(esc_a), .esc_gray_b(esc_b));
    // one register for the Gray counts as they leave for the register clock (set_bus_skew in top.xdc)
    always @(posedge clk) rxwd <= {esc_b, esc_a, wd_restarts[1], wd_restarts[0], wd_retries[1], wd_retries[0]};

    assign tx_pcs_clk_o = tx_pcs_clk;
    assign tx_pcs_rst_o = tx_pcs_rst;
    assign rx_pcs_clk_a = rx_pcs_clk[0];
    assign rx_pcs_rst_a = rx_rst_w[0];
    assign xgmii_rxd_a  = xgmii_rxd[0];
    assign xgmii_rxc_a  = xgmii_rxc[0];
    assign rx_pcs_clk_b = rx_pcs_clk[1];
    assign rx_pcs_rst_b = rx_rst_w[1];
    assign xgmii_rxd_b  = xgmii_rxd[1];
    assign xgmii_rxc_b  = xgmii_rxc[1];

    // ---------------- RX classification (per channel, PCS clock domain) ----------------
    function is_lf; input [63:0] d; input [7:0] c;
        is_lf = (c[0] && d[7:0]==8'h9C && d[31:8]==24'h010000) || (c[4] && d[39:32]==8'h9C && d[63:40]==24'h010000);
    endfunction
    function is_rf; input [63:0] d; input [7:0] c;
        is_rf = (c[0] && d[7:0]==8'h9C && d[31:8]==24'h020000) || (c[4] && d[39:32]==8'h9C && d[63:40]==24'h020000);
    endfunction

    reg ev_idle_a, ev_lf_a, ev_rf_a, ev_idle_b, ev_lf_b, ev_rf_b;
    always @(posedge rx_pcs_clk[0]) begin
        ev_idle_a <= (xgmii_rxc[0] == IDLE_C) && (xgmii_rxd[0] == IDLE_D);
        ev_lf_a   <= is_lf(xgmii_rxd[0], xgmii_rxc[0]);
        ev_rf_a   <= is_rf(xgmii_rxd[0], xgmii_rxc[0]);
    end
    always @(posedge rx_pcs_clk[1]) begin
        ev_idle_b <= (xgmii_rxc[1] == IDLE_C) && (xgmii_rxd[1] == IDLE_D);
        ev_lf_b   <= is_lf(xgmii_rxd[1], xgmii_rxc[1]);
        ev_rf_b   <= is_rf(xgmii_rxd[1], xgmii_rxc[1]);
    end

    // ---------------- per-second rates ----------------
    reg [26:0] sec_cnt = 0;
    reg        sec_tick = 0;
    always @(posedge clk) begin
        sec_tick <= (sec_cnt == 27'd99_999_999);
        sec_cnt  <= (sec_cnt == 27'd99_999_999) ? 27'd0 : sec_cnt + 1'b1;
    end

    wire [31:0] hz_tx, hz_rx_a, r_idle_a, r_lf_a, r_rf_a, r_idle_b, r_lf_b, r_rf_b;
    rate_meter m0 (.cclk(tx_pcs_clk),    .ev(1'b1),      .sclk(clk), .tick(sec_tick), .rate(hz_tx));
    rate_meter m1 (.cclk(rx_pcs_clk[0]), .ev(1'b1),      .sclk(clk), .tick(sec_tick), .rate(hz_rx_a));
    rate_meter m2 (.cclk(rx_pcs_clk[0]), .ev(ev_idle_a), .sclk(clk), .tick(sec_tick), .rate(r_idle_a));
    rate_meter m3 (.cclk(rx_pcs_clk[0]), .ev(ev_lf_a),   .sclk(clk), .tick(sec_tick), .rate(r_lf_a));
    rate_meter m4 (.cclk(rx_pcs_clk[0]), .ev(ev_rf_a),   .sclk(clk), .tick(sec_tick), .rate(r_rf_a));
    rate_meter m5 (.cclk(rx_pcs_clk[1]), .ev(ev_idle_b), .sclk(clk), .tick(sec_tick), .rate(r_idle_b));
    rate_meter m6 (.cclk(rx_pcs_clk[1]), .ev(ev_lf_b),   .sclk(clk), .tick(sec_tick), .rate(r_lf_b));
    rate_meter m7 (.cclk(rx_pcs_clk[1]), .ev(ev_rf_b),   .sclk(clk), .tick(sec_tick), .rate(r_rf_b));

    // ---------------- status sync to clk ----------------
    wire [15:0] misc_raw = {phal_done, rx_mmcm_locked, rxresetdone, txresetdone,
                            rx_fsm_done, tx_fsm_done, tx_mmcm_locked, qplllock};
    wire [7:0]  st_a_raw = {rx_errs[0][4:0], rx_status_w[0], high_ber[0], block_lock[0]};
    wire [7:0]  st_b_raw = {rx_errs[1][4:0], rx_status_w[1], high_ber[1], block_lock[1]};
    (* ASYNC_REG = "TRUE" *) reg [31:0] st_s1 = 0, st_s2 = 0;
    always @(posedge clk) begin
        st_s1 <= {st_b_raw, st_a_raw, misc_raw};
        st_s2 <= st_s1;
    end
    wire [15:0] misc = st_s2[15:0];
    // misc: [0] qplllock [1] tx mmcm locked [3:2] tx_fsm_done B,A [5:4] rx_fsm_done B,A
    //       [7:6] txresetdone B,A [9:8] rxresetdone B,A [11:10] rx mmcm locked B,A
    //       [15:14] SFP A buffer-bypass phase alignment done RX, TX
    //       note: SFP A's RX FSM (manual alignment) drives RX_FSM_RESET_DONE = its PHALIGNMENT_DONE input, so [4]
    //       (A) is the RX alignment done (= [15]); [5] (B, buffered) is the wizard's RX FSM done, as before
    wire [7:0]  st_a = st_s2[23:16];   // [0] block lock [1] high BER [2] rx_status [7:3] error count
    wire [7:0]  st_b = st_s2[31:24];

    // ---------------- LEDs ----------------
    reg [25:0] hb = 0;
    always @(posedge clk) hb <= hb + 1'b1;
    reg [26:0] hb_tx = 0;
    always @(posedge tx_pcs_clk) hb_tx <= hb_tx + 1'b1;

    assign led[0] = hb[25];
    assign led[1] = misc[0];
    assign led[2] = &misc[9:6];
    assign led[3] = st_a[0];
    assign led[4] = st_b[0];
    assign led[5] = hb_tx[26];

    always @(posedge clk) begin
        link[0] <= st_a[0] & ~st_a[1] & (r_lf_a == 32'd0) & (r_rf_a == 32'd0);
        link[1] <= st_b[0] & ~st_b[1] & (r_lf_b == 32'd0) & (r_rf_b == 32'd0);
    end
    assign stat  = st_s2;
    assign rates = {r_rf_b, r_lf_b, r_idle_b, r_rf_a, r_lf_a, r_idle_a, hz_rx_a, hz_tx};
    always @(posedge clk) if (sec_tick) rates_tgl <= ~rates_tgl;

    status_vio u_vio (
        .clk(clk),
        .probe_in0(misc), .probe_in1(st_a), .probe_in2(st_b), .probe_in3(hz_tx),
        .probe_in4(hz_rx_a), .probe_in5(r_idle_a), .probe_in6(r_lf_a), .probe_in7(r_rf_a),
        .probe_in8(r_idle_b), .probe_in9(r_lf_b), .probe_in10(r_rf_b),
        .probe_out0(vio_rst), .probe_out1(vio_txhold), .probe_out2(vio_rxpol), .probe_out3(vio_txpol)
    );
endmodule

// MMCM making a phase-aligned USRCLK / USRCLK2 pair (USRCLK2 = USRCLK / 2).
module usrclk_mmcm #(
    parameter real    CLKIN_PERIOD = 6.4,
    parameter real    MULT = 33.0,
    parameter integer DIV  = 4,
    parameter         BW   = "OPTIMIZED"
) (
    input  wire clkin, input wire rst,
    output wire usrclk, output wire usrclk2, output wire usrclk2_raw, output wire locked
);
    wire fb, c0, c1;
    MMCME2_BASE #(
        .CLKIN1_PERIOD(CLKIN_PERIOD), .CLKFBOUT_MULT_F(MULT), .DIVCLK_DIVIDE(DIV), .BANDWIDTH(BW),
        .CLKOUT0_DIVIDE_F(4.0), .CLKOUT1_DIVIDE(8)
    ) u_mmcm (
        .CLKIN1(clkin), .CLKFBIN(fb), .CLKFBOUT(fb), .CLKFBOUTB(),
        .CLKOUT0(c0), .CLKOUT0B(), .CLKOUT1(c1), .CLKOUT1B(),
        .CLKOUT2(), .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
        .LOCKED(locked), .PWRDWN(1'b0), .RST(rst)
    );
    BUFG u_b0 (.I(c0), .O(usrclk));
    BUFG u_b1 (.I(c1), .O(usrclk2));
    assign usrclk2_raw = c1;
endmodule

// tx-k7-gtll-txexp E2: PLLE2 version of usrclk_mmcm for the TX (156.25 MHz in, 322.27 / 161.13 MHz out).
module usrclk_pll (
    input  wire clkin, input wire rst,
    output wire usrclk, output wire usrclk2, output wire usrclk2_raw, output wire locked
);
    wire fb, c0, c1;
    PLLE2_BASE #(
        .CLKIN1_PERIOD(6.400), .CLKFBOUT_MULT(33), .DIVCLK_DIVIDE(4), .BANDWIDTH("OPTIMIZED"),
        .CLKOUT0_DIVIDE(4), .CLKOUT1_DIVIDE(8)
    ) u_mmcm (
        .CLKIN1(clkin), .CLKFBIN(fb), .CLKFBOUT(fb),
        .CLKOUT0(c0), .CLKOUT1(c1), .CLKOUT2(), .CLKOUT3(), .CLKOUT4(), .CLKOUT5(),
        .LOCKED(locked), .PWRDWN(1'b0), .RST(rst)
    );
    BUFG u_b0 (.I(c0), .O(usrclk));
    BUFG u_b1 (.I(c1), .O(usrclk2));
    assign usrclk2_raw = c1;
endmodule

// Async assert, sync deassert.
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
