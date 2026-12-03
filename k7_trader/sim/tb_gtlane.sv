// gtx_ll_lane alone (SFP A: RX buffer bypass, TX buffered), regression bench for the RX alignment (gtx_rx_phalign):
// its own TX looped serially to its RX, QPLL with SIM_RESET_SPEEDUP, TX MMCM from the reference clock and RX MMCM
// from RXOUTCLK as eth10g, data_valid = 1. Every FSM / aligner state change is printed. Sequence, each step with a
// deadline for the RX alignment done (and TX FSM done):
//   1. bring-up;
//   2. NSOFT soft resets of TX and RX (default 5): both FSMs restart, RX realigns each time;
//   3. an RX-only soft reset while the TX is up: the TX FSM must stay done throughout, RX realigns;
//   4. an aligner restart without a GT reset (its RUN pulled low 100 ns): RXPHALIGNDONE is still high from the
//      previous alignment when the new sequence starts; it must realign, not hang.
// Checks: GT-pin protocol (gtx_bypass_chk.sv, RX pins), stale done (RX done with GTRXRESET high or the aligner not
// in DONE for 3 samples), every deadline. PASS / FAIL at the end.
//   defines: NSOFT (5); MUT_A (aligner skips the RXDLYSRESETDONE wait), MUT_B (no RXDLYSRESET): must FAIL.
`timescale 1ps / 1ps
`default_nettype none
`ifndef NSOFT
`define NSOFT 5
`endif
module tb_gtlane;
    reg refclk = 0, sys = 0;
    always #3200 refclk = ~refclk;
    always #5000 sys = ~sys;
    reg por = 1'b1;
    initial #(2_000_000) por = 1'b0;

    wire qplllock, qplloutclk, qplloutrefclk, qpllreset;
    GTXE2_COMMON #(
        .SIM_RESET_SPEEDUP("TRUE"), .SIM_QPLLREFCLK_SEL(3'b001), .SIM_VERSION("4.0"),
        .BIAS_CFG(64'h0000040000001000), .COMMON_CFG(32'h00000000),
        .QPLL_CFG(27'h0680181), .QPLL_CLKOUT_CFG(4'b0000),
        .QPLL_COARSE_FREQ_OVRD(6'b010000), .QPLL_COARSE_FREQ_OVRD_EN(1'b0),
        .QPLL_CP(10'b0000011111), .QPLL_CP_MONITOR_EN(1'b0), .QPLL_DMONITOR_SEL(1'b0),
        .QPLL_FBDIV(10'b0101000000), .QPLL_FBDIV_MONITOR_EN(1'b0), .QPLL_FBDIV_RATIO(1'b0),
        .QPLL_INIT_CFG(24'h000006), .QPLL_LOCK_CFG(16'h21E8), .QPLL_LPF(4'b1111), .QPLL_REFCLK_DIV(1)
    ) u_qpll (
        .DRPADDR(8'd0), .DRPCLK(1'b0), .DRPDI(16'd0), .DRPDO(), .DRPEN(1'b0), .DRPRDY(), .DRPWE(1'b0),
        .GTGREFCLK(1'b0), .GTNORTHREFCLK0(1'b0), .GTNORTHREFCLK1(1'b0),
        .GTREFCLK0(refclk), .GTREFCLK1(1'b0), .GTSOUTHREFCLK0(1'b0), .GTSOUTHREFCLK1(1'b0),
        .QPLLOUTCLK(qplloutclk), .QPLLOUTREFCLK(qplloutrefclk), .REFCLKOUTMONITOR(),
        .QPLLDMONITOR(), .QPLLFBCLKLOST(), .QPLLLOCK(qplllock), .QPLLLOCKDETCLK(sys),
        .QPLLLOCKEN(1'b1), .QPLLOUTRESET(1'b0), .QPLLPD(1'b0), .QPLLREFCLKLOST(),
        .QPLLREFCLKSEL(3'b001), .QPLLRESET(qpllreset | por), .QPLLRSVD1(16'd0), .QPLLRSVD2(5'b11111),
        .BGBYPASSB(1'b1), .BGMONITORENB(1'b1), .BGPDB(1'b1), .BGRCALOVRD(5'b11111),
        .PMARSVD(8'd0), .RCALENB(1'b1));

    // TX user clocks from the reference clock (as eth10g), RX from RXOUTCLK
    wire refclk_b, txusrclk, txusrclk2, tx_mmcm_locked;
    BUFG u_refb (.I(refclk), .O(refclk_b));
    usrclk_mmcm #(.CLKIN_PERIOD(6.400), .MULT(33.0), .DIV(4)) u_txmmcm (
        .clkin(refclk_b), .rst(por), .usrclk(txusrclk), .usrclk2(txusrclk2), .usrclk2_raw(), .locked(tx_mmcm_locked));
    wire rxoutclk, rxoutclk_b, rxusrclk, rxusrclk2, rx_mmcm_locked, rx_mmcm_rst;
    BUFG u_rxob (.I(rxoutclk), .O(rxoutclk_b));
    usrclk_mmcm #(.CLKIN_PERIOD(3.103), .MULT(4.0), .DIV(1)) u_rxmmcm (
        .clkin(rxoutclk_b), .rst(por | rx_mmcm_rst), .usrclk(rxusrclk), .usrclk2(rxusrclk2), .usrclk2_raw(),
        .locked(rx_mmcm_locked));

    reg  [63:0] x = 64'h0123_4567_89AB_CDEF;
    always @(posedge txusrclk2) x <= x ^ (x << 13) ^ (x >> 7) ^ (x << 17);
    wire txp, txn, rxresetdone, txresetdone, txfsm, rxfsm, rxal;
    reg  soft_tx = 1'b0, soft_rx = 1'b0;
    gtx_ll_lane u_lane (
        .sysclk(sys), .soft_reset_tx(por | soft_tx), .soft_reset_rx(por | soft_rx),
        .tx_fsm_reset_done(txfsm), .rx_fsm_reset_done(rxfsm), .data_valid(1'b1),
        .tx_mmcm_lock(tx_mmcm_locked), .tx_mmcm_reset(),
        .rx_mmcm_lock(rx_mmcm_locked), .rx_mmcm_reset(rx_mmcm_rst),
        .qplllock(qplllock), .qpllrefclklost(1'b0), .qpllreset(qpllreset),
        .qplloutclk(qplloutclk), .qplloutrefclk(qplloutrefclk),
        .rxusrclk(rxusrclk), .rxusrclk2(rxusrclk2), .rxdata(),
        .gtxrxp(txp), .gtxrxn(txn), .rxoutclk(rxoutclk), .rxpolarity(1'b0), .rxresetdone(rxresetdone),
        .txusrclk(txusrclk), .txusrclk2(txusrclk2), .txdata(x),
        .gtxtxn(txn), .gtxtxp(txp), .txresetdone(txresetdone), .txpolarity(1'b0),
        .rx_phalign_done(rxal));

    wire [3:0] txst = u_lane.u_txfsm.tx_state;
    wire [3:0] rxst = u_lane.u_rxfsm.rx_state;
    wire [2:0] ras  = u_lane.u_rxal.st;
    always @(txst or rxst or ras or txfsm or rxal or qplllock or tx_mmcm_locked or rx_mmcm_locked
             or u_lane.rxdlysreset or u_lane.rxphalign or u_lane.rxdlyen or u_lane.rxphaligndone or u_lane.rxdlysresetdone or u_lane.cdrlocked)
        $display("%9.3f us: txfsm %h rxfsm %h rxal %0d | done tx %b rx %b | qpll %b txmmcm %b rxmmcm %b cdr %b | rxdlysreset %b done %b rxphalign %b done %b rxdlyen %b",
            $realtime/1e6, txst, rxst, ras, txfsm, rxal, qplllock, tx_mmcm_locked, rx_mmcm_locked, u_lane.cdrlocked,
            u_lane.rxdlysreset, u_lane.rxdlysresetdone, u_lane.rxphalign, u_lane.rxphaligndone, u_lane.rxdlyen);

    // ---------------- checks ----------------
    gtx_bypass_chk #(.NAME("lane")) u_chk (
        .gttxreset(1'b0), .txdlysreset(1'b0), .txdlysresetdone(1'b0), .txphinit(1'b0), .txphinitdone(1'b0),
        .txphalign(1'b0), .txphaligndone(1'b0), .txdlyen(1'b0), .tx_done(1'b0),
        .gtrxreset(u_lane.gtrxreset), .rxdlysreset(u_lane.rxdlysreset), .rxdlysresetdone(u_lane.rxdlysresetdone),
        .rxphalign(u_lane.rxphalign), .rxphaligndone(u_lane.rxphaligndone), .rxdlyen(u_lane.rxdlyen), .rx_done(rxal));
    integer errs = 0, nstale = 0;
    task automatic err(input string m); begin errs = errs + 1; $display("ERR %0.3f us: %s", $realtime / 1e6, m); end endtask
    reg [2:0] cr = 0;
    wire crn = u_lane.gtrxreset || u_lane.u_rxal.st != 3'd6;
    always @(posedge sys) begin
        cr <= {cr[1:0], crn};
        if (crn && cr[1] && cr[0] && (rxal || rxfsm)) begin
            nstale = nstale + 1;
            if (nstale <= 5) err($sformatf("stale RX done: gtrxreset %b aligner %0d done %b fsm %b", u_lane.gtrxreset, u_lane.u_rxal.st, rxal, rxfsm));
        end
    end
    // TX must not restart in step 3
    reg tx_watch = 1'b0;
    always @(negedge txfsm) if (tx_watch) err("TX FSM done fell during the RX-only reset");

`ifdef MUT_A
    initial force u_lane.u_rxal.s_rd = 3'b111;                                                 // no DLYSRESETDONE wait
`endif
`ifdef MUT_B
    initial begin force u_lane.u_rxal.s_rd = 3'b111; force u_lane.rxdlysreset = 1'b0; end   // no RXDLYSRESET
`endif

    // wait until RX aligned (and TX done) and stayed so for 2 us, at most 150 us
    task automatic expect_up(input string what);
        real t0, ts; t0 = $realtime; ts = 0;
        while ($realtime - t0 < 150e6 && !(rxal && txfsm && ts > 0 && $realtime - ts >= 2e6)) begin
            if (rxal && txfsm) begin if (ts == 0) ts = $realtime; end else ts = 0;
            #(100_000);
        end
        if (rxal && txfsm && ts > 0) $display("STEP %s: aligned at %0.3f us", what, ts / 1e6);
        else err($sformatf("%s: RX not aligned / TX not done within 150 us (rx %b tx %b, aligner %0d, rx fsm %h)", what, rxal, txfsm, u_lane.u_rxal.st, rxst));
    endtask

    integer n;
    initial begin : main
        expect_up("bring-up");
        for (n = 0; n < `NSOFT && errs == 0; n = n + 1) begin
            soft_tx = 1'b1; soft_rx = 1'b1; #(1_000_000); soft_tx = 1'b0; soft_rx = 1'b0;
            #(1_000_000);
            if (rxal) err("RX done still high after a soft reset");
            expect_up($sformatf("soft reset %0d", n + 1));
        end
        if (errs == 0) begin
            tx_watch = 1'b1;
            soft_rx = 1'b1; #(1_000_000); soft_rx = 1'b0;
            #(1_000_000);
            if (rxal) err("RX done still high after an RX-only reset");
            expect_up("RX-only reset, TX up");
            tx_watch = 1'b0;
        end
        if (errs == 0) begin
            if (!u_lane.rxphaligndone) err("RXPHALIGNDONE not high before the aligner restart (case not exercised)");
            force u_lane.run_rx_al = 1'b0; #(100_000); release u_lane.run_rx_al;
            #(100_000);
            expect_up("aligner restart with RXPHALIGNDONE high");
        end
        $display("END protocol errors %0d, stale-done %0d, errors %0d", u_chk.errs, nstale, errs);
        if (errs == 0 && u_chk.errs == 0 && nstale == 0) $display("PASS tb_gtlane");
        else $display("FAIL tb_gtlane");
        $finish;
    end
    initial begin #(64'd2_000_000_000); $display("FAIL tb_gtlane: timeout"); $finish; end
endmodule
`default_nettype wire
