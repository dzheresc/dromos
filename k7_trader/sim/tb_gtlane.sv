// gtx_ll_lane alone (tx-k7-gtll debug bench): its own TX looped serially to its RX, QPLL with SIM_RESET_SPEEDUP,
// TX MMCM from TXOUTCLK and RX MMCM from RXOUTCLK as eth10g, data_valid = 1 (or DV_DELAY_US after RX reset done).
// Prints every change of the TX / RX startup FSM states, the aligner states and the GT phase signals, so a
// bring-up can be followed in a few minutes of wall clock instead of the eth10g pair's ~250 us of QPLL lock.
`timescale 1ps / 1ps
`default_nettype none
`ifndef T_US
`define T_US 300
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

    wire txoutclk, txoutclk_b, txusrclk, txusrclk2, tx_mmcm_locked, tx_mmcm_rst;
    BUFG u_txob (.I(txoutclk), .O(txoutclk_b));
    usrclk_mmcm #(.CLKIN_PERIOD(6.400), .MULT(33.0), .DIV(4)) u_txmmcm (
        .clkin(txoutclk_b), .rst(por | tx_mmcm_rst), .usrclk(txusrclk), .usrclk2(txusrclk2), .usrclk2_raw(),
        .locked(tx_mmcm_locked));
    wire rxoutclk, rxoutclk_b, rxusrclk, rxusrclk2, rx_mmcm_locked, rx_mmcm_rst;
    BUFG u_rxob (.I(rxoutclk), .O(rxoutclk_b));
    usrclk_mmcm #(.CLKIN_PERIOD(3.103), .MULT(4.0), .DIV(1)) u_rxmmcm (
        .clkin(rxoutclk_b), .rst(por | rx_mmcm_rst), .usrclk(rxusrclk), .usrclk2(rxusrclk2), .usrclk2_raw(),
        .locked(rx_mmcm_locked));

    reg  [63:0] x = 64'h0123_4567_89AB_CDEF;
    always @(posedge txusrclk2) x <= x ^ (x << 13) ^ (x >> 7) ^ (x << 17);
    wire txp, txn, rxresetdone, txresetdone, txfsm, rxfsm, txal, rxal;
`ifdef DV0
    reg  dv = 1'b0;        // never data_valid: the RX FSM restarts every 100 us
`else
    reg  dv = 1'b1;
`endif
    gtx_ll_lane u_lane (
        .sysclk(sys), .soft_reset_tx(por), .soft_reset_rx(por),
        .tx_fsm_reset_done(txfsm), .rx_fsm_reset_done(rxfsm), .data_valid(dv),
        .tx_mmcm_lock(tx_mmcm_locked), .tx_mmcm_reset(tx_mmcm_rst),
        .rx_mmcm_lock(rx_mmcm_locked), .rx_mmcm_reset(rx_mmcm_rst),
        .qplllock(qplllock), .qpllrefclklost(1'b0), .qpllreset(qpllreset),
        .qplloutclk(qplloutclk), .qplloutrefclk(qplloutrefclk),
        .rxusrclk(rxusrclk), .rxusrclk2(rxusrclk2), .rxdata(),
        .gtxrxp(txp), .gtxrxn(txn), .rxoutclk(rxoutclk), .rxpolarity(1'b0), .rxresetdone(rxresetdone),
        .txusrclk(txusrclk), .txusrclk2(txusrclk2), .txdata(x),
        .gtxtxn(txn), .gtxtxp(txp), .txoutclk(txoutclk), .txresetdone(txresetdone), .txpolarity(1'b0),
        .tx_phalign_done(txal), .rx_phalign_done(rxal));

    wire [3:0] txst = u_lane.u_txfsm.tx_state;
    wire [3:0] rxst = u_lane.u_rxfsm.rx_state;
    wire [3:0] tas  = u_lane.u_txal.tx_phalign_manual_state;
    wire [2:0] ras  = u_lane.u_rxal.st;
    always @(txst or rxst or tas or ras or txal or rxal or qplllock or tx_mmcm_locked or rx_mmcm_locked
             or u_lane.txphaligndone or u_lane.rxphaligndone or u_lane.rxdlysresetdone or u_lane.cdrlocked)
        $display("%9.3f us: txfsm %h rxfsm %h txal %h rxal %h | done tx %b rx %b | qpll %b txmmcm %b rxmmcm %b cdr %b | txphaligndone %b rxdlysresetdone %b rxphaligndone %b",
            $realtime/1e6, txst, rxst, tas, ras, txal, rxal, qplllock, tx_mmcm_locked, rx_mmcm_locked, u_lane.cdrlocked,
            u_lane.txphaligndone, u_lane.rxdlysresetdone, u_lane.rxphaligndone);
    // stale-done check as tb_gtll, with every input printed
    reg [2:0] cr = 0;
    always @(posedge sys) begin
        cr <= {cr[1:0], u_lane.gtrxreset || u_lane.u_rxal.st != 3'd6};
        if ((u_lane.gtrxreset || u_lane.u_rxal.st != 3'd6) && cr[1] && cr[0] && (rxal || rxfsm))
            $display("%9.3f us: STALE RX: gtrxreset %b st %0d rst %b run %b done %b fsmdone %b rxfsm %h",
                $realtime/1e6, u_lane.gtrxreset, u_lane.u_rxal.st, u_lane.rst_rx_al, u_lane.run_rx_al, rxal, rxfsm, rxst);
    end
    // GT-pin protocol (gtx_bypass_chk.sv) and the verdict
    gtx_bypass_chk #(.NAME("lane")) u_chk (
        .gttxreset(u_lane.gttxreset), .txdlysreset(u_lane.txdlysreset), .txdlysresetdone(u_lane.txdlysresetdone),
        .txphinit(u_lane.txphinit), .txphinitdone(u_lane.txphinitdone), .txphalign(u_lane.txphalign),
        .txphaligndone(u_lane.txphaligndone), .txdlyen(u_lane.txdlyen), .tx_done(txal),
        .gtrxreset(u_lane.gtrxreset), .rxdlysreset(u_lane.rxdlysreset), .rxdlysresetdone(u_lane.rxdlysresetdone),
        .rxphalign(u_lane.rxphalign), .rxphaligndone(u_lane.rxphaligndone), .rxdlyen(u_lane.rxdlyen), .rx_done(rxal));
    integer ntx = 0, nrx = 0, nstale = 0;
    always @(posedge txal) ntx = ntx + 1;
    always @(posedge rxal) nrx = nrx + 1;
    always @(posedge sys) if ((u_lane.gtrxreset || u_lane.u_rxal.st != 3'd6) && cr[1] && cr[0] && (rxal || rxfsm)) nstale = nstale + 1;
`ifndef NAL
`define NAL 1
`endif
    // mutants of the RX aligner (gtx_rx_phalign), forced from here: both must FAIL
`ifdef MUT_A
    initial force u_lane.u_rxal.s_rd = 3'b111;          // A: does not wait for RXDLYSRESETDONE
`endif
`ifdef MUT_B
    initial begin force u_lane.u_rxal.s_rd = 3'b111; force u_lane.rxdlysreset = 1'b0; end   // B: no RXDLYSRESET
`endif
    initial begin #(64'd1_000_000 * `T_US);
        $display("END tx done %b rx done %b, alignments TX %0d RX %0d, protocol errors %0d, stale-done %0d",
            txal, rxal, ntx, nrx, u_chk.errs, nstale);
        if (u_chk.errs == 0 && nstale == 0 && ntx >= `NAL && nrx >= `NAL) $display("PASS tb_gtlane");
        else $display("FAIL tb_gtlane (need >= %0d alignments each, no protocol / stale-done errors)", `NAL);
        $finish;
    end
    // SOFT_US: soft resets of TX and RX every SOFT_US after the first alignment, to rerun both aligners
`ifdef SOFT_US
    initial begin wait (txal && rxal); forever begin #(64'd1_000_000 * `SOFT_US); $display("SOFT RESET"); force u_lane.soft_reset_tx = 1'b1; force u_lane.soft_reset_rx = 1'b1; #(1_000_000); release u_lane.soft_reset_tx; release u_lane.soft_reset_rx; end end
`endif
endmodule
`default_nettype wire
