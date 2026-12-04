// GTX core latency bench (tx-k7-gtll feasibility): one GTXE2 channel (the gtx10g wizard's gtx10g_GT wrapper)
// with its serial TX looped to its own RX, raw 64-bit at 10.3125 Gb/s from a GTXE2_COMMON QPLL, in the
// buffered configuration (ip/gtx10g as built) or with `BYP` the TX and RX buffers bypassed (wrapper from a
// wizard run with txbuf_en/rxbuf_en false; phase alignment by the wizard's manual FSMs, one lane each).
// Measures TXDATA -> RXDATA time of a 64-bit marker sent every 97 words between pseudo-random words:
//   t_tx = TXUSRCLK2 edge that samples the marker word,
//   t_rx = RXUSRCLK2 edge that presents the word holding the marker's last bit, minus the bits that arrived
//          after it (so the raw word alignment, which differs per lock, does not quantise the result).
// Several locks per run (NLOCK, full GTTXRESET/GTRXRESET + re-alignment each), NMK markers per lock.
//   defines: BYP, MAN (manual alignment), BUF_TX / BUF_RX (that direction buffered), NLOCK (default 4), NMK (default 50)
`timescale 1ps / 1ps
`default_nettype none
`ifndef NLOCK
`define NLOCK 4
`endif
`ifndef NMK
`define NMK 50
`endif
// wait for a condition for at most 1 ms, print the milestone
`define STEP(WHAT, C) begin \
    t_step = $realtime; \
    while (!(C) && $realtime - t_step < 1e9) #10000; \
    if (C) $display("  %0.3f us: %s", $realtime / 1e6, WHAT); \
    else begin $display("FAIL tb_gtcore: %s timed out (txdlysresetdone %b txphaligndone %b rxdlysresetdone %b rxphaligndone %b)", \
        WHAT, txdlysresetdone, txphaligndone, rxdlysresetdone, rxphaligndone); $finish; end \
end
module tb_gtcore;
// one direction buffered (a GTDIR wrapper with that direction's buffer re-enabled): skip its alignment wait
`ifdef BUF_TX
    localparam TXBUFD = 1'b1;
`else
    localparam TXBUFD = 1'b0;
`endif
`ifdef BUF_RX
    localparam RXBUFD = 1'b1;
`else
    localparam RXBUFD = 1'b0;
`endif
`ifdef MAN
    localparam PHEN = 1'b1;     // TX/RXPHALIGNEN: manual phase alignment
`else
    localparam PHEN = 1'b0;     // auto
`endif
    localparam real UI = 1e12 / 10.3125e9;               // ps
    localparam [63:0] MK = 64'hC3A5_96E1_0F5A_3CD2;
    reg refclk = 0, sys = 0;
    always #3200 refclk = ~refclk;                         // 156.25 MHz
    always #5000 sys = ~sys;                               // 100 MHz stable clock

    // ---------------- QPLL (as eth10g.v) ----------------
    reg  qpllreset = 1'b1;
    wire qplllock, qplloutclk, qplloutrefclk;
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
        .QPLLREFCLKSEL(3'b001), .QPLLRESET(qpllreset), .QPLLRSVD1(16'd0), .QPLLRSVD2(5'b11111),
        .BGBYPASSB(1'b1), .BGMONITORENB(1'b1), .BGPDB(1'b1), .BGRCALOVRD(5'b11111),
        .PMARSVD(8'd0), .RCALENB(1'b1));

    // ---------------- user clocks ----------------
    // TX: from the reference clock (eth10g.v: IBUFDS_GTE2 -> BUFG -> MMCM; with BYP the wizard's choice,
    // TXOUTCLK = TXPLLREFCLK_DIV1, is the same 156.25 MHz). RX: RXOUTCLK -> BUFG -> MMCM, as eth10g.v.
    wire txusrclk, txusrclk2, tx_mmcm_locked, rxoutclk, rxoutclk_b, rxusrclk, rxusrclk2, rx_mmcm_locked;
    reg  rx_mmcm_rst = 1'b1, tx_mmcm_rst = 1'b1;
    // BYP: TXUSRCLK must come from this channel's TXOUTCLK (TXOUTCLKSEL = TXPLLREFCLK_DIV1): the TX delay
    // aligner closes its loop through TXOUTCLK -> BUFG -> MMCM -> TXUSRCLK (from refclk directly, TXPHALIGNDONE
    // never returns after TXDLYEN)
    wire txoutclk, txoutclk_b;
    BUFG u_txob (.I(txoutclk), .O(txoutclk_b));
`ifdef BYP
    wire txmmcm_in = txoutclk_b;
`else
    wire txmmcm_in = refclk;
`endif
    usrclk_mmcm #(.CLKIN_PERIOD(6.400), .MULT(33.0), .DIV(4)) u_txmmcm (
        .clkin(txmmcm_in), .rst(tx_mmcm_rst), .usrclk(txusrclk), .usrclk2(txusrclk2), .usrclk2_raw(), .locked(tx_mmcm_locked));
    BUFG u_rxob (.I(rxoutclk), .O(rxoutclk_b));
    usrclk_mmcm #(.CLKIN_PERIOD(3.103), .MULT(4.0), .DIV(1)) u_rxmmcm (
        .clkin(rxoutclk_b), .rst(rx_mmcm_rst), .usrclk(rxusrclk), .usrclk2(rxusrclk2), .usrclk2_raw(),
        .locked(rx_mmcm_locked));

    // ---------------- channel ----------------
    reg         gttxreset = 1'b1, gtrxreset = 1'b1, txuserrdy = 1'b0, rxuserrdy = 1'b0;
    reg  [63:0] txdata = 64'd0;
    wire [63:0] rxdata;
    wire        txp, txn, txresetdone, rxresetdone;
    wire [1:0]  txbufstatus;
    wire [2:0]  rxbufstatus;
    wire        txdlysreset, txdlysresetdone, txphinit, txphinitdone, txphalign, txphaligndone, txdlyen;
    wire        rxdlysreset, rxdlysresetdone, rxphalign, rxphaligndone, rxdlyen;
    reg         tx_run_al = 1'b0, rx_run_al = 1'b0, al_rst = 1'b1;
    wire        tx_al_done, rx_al_done;

    gtx10g_GT #(.GT_SIM_GTRESET_SPEEDUP("TRUE"), .RX_DFE_KL_CFG2_IN(32'h301148AC),
        .PCS_RSVD_ATTR_IN(48'h000000000006), .SIM_CPLLREFCLK_SEL(3'b001), .PMA_RSV_IN(32'h001E7080)) u_gt (
        .cpllrefclksel_in(3'b001),
        .drpaddr_in(9'd0), .drpclk_in(sys), .drpdi_in(16'd0), .drpdo_out(), .drpen_in(1'b0), .drprdy_out(),
        .drpwe_in(1'b0), .qpllclk_in(qplloutclk), .qpllrefclk_in(qplloutrefclk),
        .dmonitorout_out(), .loopback_in(3'd0), .rxrate_in(3'd0), .eyescanreset_in(1'b0),
        .rxuserrdy_in(rxuserrdy), .eyescandataerror_out(), .eyescantrigger_in(1'b0), .rxcdrhold_in(1'b0),
        .rxusrclk_in(rxusrclk), .rxusrclk2_in(rxusrclk2), .rxdata_out(rxdata),
        .rxprbserr_out(), .rxprbssel_in(3'd0), .rxprbscntreset_in(1'b0),
        .gtxrxp_in(txp), .gtxrxn_in(txn), .rxbufreset_in(1'b0), .rxbufstatus_out(rxbufstatus),
`ifdef BYP
        .rxdlyen_in(rxdlyen), .rxdlysreset_in(rxdlysreset), .rxdlysresetdone_out(rxdlysresetdone),
        .rxphalign_in(rxphalign), .rxphaligndone_out(rxphaligndone), .rxphalignen_in(PHEN),
        .rxphdlyreset_in(1'b0), .rxphmonitor_out(), .rxphslipmonitor_out(),
        .txdlyen_in(txdlyen), .txdlysreset_in(txdlysreset), .txdlysresetdone_out(txdlysresetdone),
        .txphalign_in(txphalign), .txphaligndone_out(txphaligndone), .txphalignen_in(PHEN),
        .txphdlyreset_in(1'b0), .txphinit_in(txphinit), .txphinitdone_out(txphinitdone),
`endif
        .rxdfeagchold_in(1'b0), .rxdfelfhold_in(1'b0), .rxdfelpmreset_in(1'b0), .rxmonitorout_out(),
        .rxmonitorsel_in(2'd0), .rxratedone_out(), .rxoutclk_out(rxoutclk), .rxoutclkfabric_out(),
        .gtrxreset_in(gtrxreset), .rxpcsreset_in(1'b0), .rxpmareset_in(1'b0), .rxlpmen_in(1'b0),
        .rxpolarity_in(1'b0), .rxslide_in(1'b0), .rxresetdone_out(rxresetdone),
        .txpostcursor_in(5'd0), .txprecursor_in(5'd0), .gttxreset_in(gttxreset), .txuserrdy_in(txuserrdy),
        .txusrclk_in(txusrclk), .txusrclk2_in(txusrclk2), .txprbsforceerr_in(1'b0),
        .txbufstatus_out(txbufstatus), .txdiffctrl_in(4'b1110), .txinhibit_in(1'b0), .txmaincursor_in(7'd0),
        .txdata_in(txdata), .gtxtxn_out(txn), .gtxtxp_out(txp), .txoutclk_out(txoutclk), .txoutclkfabric_out(),
        .txoutclkpcs_out(), .txpcsreset_in(1'b0), .txpmareset_in(1'b0), .txresetdone_out(txresetdone),
        .txpolarity_in(1'b0), .txprbssel_in(3'd0));

`ifdef MAN
    // manual mode, one lane: the wizard's multi-lane FSMs with NUMBER_OF_LANES = 1 (MAN implies BYP)
    gtx10g_TX_MANUAL_PHASE_ALIGN #(.NUMBER_OF_LANES(1), .MASTER_LANE_ID(0)) u_txal (
        .STABLE_CLOCK(sys), .RESET_PHALIGNMENT(al_rst), .RUN_PHALIGNMENT(tx_run_al), .PHASE_ALIGNMENT_DONE(tx_al_done),
        .TXDLYSRESET(txdlysreset), .TXDLYSRESETDONE(txdlysresetdone), .TXPHINIT(txphinit),
        .TXPHINITDONE(txphinitdone), .TXPHALIGN(txphalign), .TXPHALIGNDONE(txphaligndone), .TXDLYEN(txdlyen));
    gtx10g_RX_MANUAL_PHASE_ALIGN #(.NUMBER_OF_LANES(1), .MASTER_LANE_ID(0)) u_rxal (
        .STABLE_CLOCK(sys), .RESET_PHALIGNMENT(al_rst), .RUN_PHALIGNMENT(rx_run_al), .PHASE_ALIGNMENT_DONE(rx_al_done),
        .RXDLYSRESET(rxdlysreset), .RXDLYSRESETDONE(rxdlysresetdone), .RXPHALIGN(rxphalign),
        .RXPHALIGNDONE(rxphaligndone), .RXDLYEN(rxdlyen));
`elsif BYP
    assign txphinit = 1'b0; assign txphalign = 1'b0; assign txdlyen = 1'b0;
    assign rxphalign = 1'b0; assign rxdlyen = 1'b0;
    // single-lane auto mode, as a 1-lane wizard generates it (TX/RXPHALIGNEN = 0, the GT sequences the
    // alignment after DLYSRESET; done on the second PHALIGNDONE rising edge)
    gtx10g_AUTO_PHASE_ALIGN u_txal (.STABLE_CLOCK(sys), .RUN_PHALIGNMENT(tx_run_al), .PHASE_ALIGNMENT_DONE(tx_al_done),
        .PHALIGNDONE(txphaligndone), .DLYSRESET(txdlysreset), .DLYSRESETDONE(txdlysresetdone), .RECCLKSTABLE(1'b1));
    gtx10g_AUTO_PHASE_ALIGN u_rxal (.STABLE_CLOCK(sys), .RUN_PHALIGNMENT(rx_run_al), .PHASE_ALIGNMENT_DONE(rx_al_done),
        .PHALIGNDONE(rxphaligndone), .DLYSRESET(rxdlysreset), .DLYSRESETDONE(rxdlysresetdone), .RECCLKSTABLE(1'b1));
`else
    assign tx_al_done = 1'b1;
    assign rx_al_done = 1'b1;
`endif

    // ---------------- traffic: xorshift words, the marker every 97 words ----------------
    reg  [63:0] x = 64'h0123_4567_89AB_CDEF;
    reg  [7:0]  wc = 0;
    reg         send = 1'b0;
    real        t_tx [$];
    always @(posedge txusrclk2) begin
        x  <= x ^ (x << 13) ^ (x >> 7) ^ (x << 17);
        wc <= (wc == 8'd96) ? 8'd0 : wc + 8'd1;
        if (send && wc == 8'd96) txdata <= MK;
        else                     txdata <= x;
        if (txdata == MK && send) t_tx.push_back($realtime);   // this edge samples the marker
    end

    // RX: window {cur, prev}; the marker found at shift k (1..64) ends k-1 bits into cur
    reg  [63:0]  rprev = 0;
    wire [127:0] win = {rxdata, rprev};
    integer      nmk = 0, k, hit, kfirst = -1, kdiff = 0;
    real         l, lmin, lmax, lsum, gmin = 1e12, gmax = 0;
    reg          measure = 1'b0;
    always @(posedge rxusrclk2) begin
        rprev <= rxdata;
        hit = 0;
        for (k = 1; k <= 64; k = k + 1) if (!hit && win[k +: 64] == MK) hit = k;
        if (hit && measure) begin
            if (t_tx.size() == 0) $display("ERR marker received with none sent");
            else begin
                l = $realtime - (64 - hit) * UI - t_tx.pop_front();
                if (l < lmin) lmin = l;
                if (l > lmax) lmax = l;
                lsum = lsum + l; nmk = nmk + 1;
                if (kfirst < 0) kfirst = hit; else if (hit != kfirst) kdiff = kdiff + 1;
            end
        end else if (hit && !measure && t_tx.size() != 0) void'(t_tx.pop_front());
    end

    integer n;
    real    t_step;
    initial begin : main
        real tm;
        for (n = 0; n < `NLOCK; n = n + 1) begin
            send = 1'b0; measure = 1'b0; al_rst = 1'b1; tx_run_al = 0; rx_run_al = 0;
            gttxreset = 1; gtrxreset = 1; txuserrdy = 0; rxuserrdy = 0; rx_mmcm_rst = 1; tx_mmcm_rst = 1;
            if (n == 0) begin #(1_000_000); qpllreset = 0; wait (qplllock); end
            // a different TX-vs-RX start phase per lock
            #(1_000_000 + n * 1337);
            gttxreset = 0; gtrxreset = 0;
            #(500_000); tx_mmcm_rst = 0;      // after TXOUTCLK runs (BYP: it is the MMCM input)
            `STEP("tx mmcm", tx_mmcm_locked) repeat (4) @(posedge txusrclk2); txuserrdy = 1;
            #(200_000); rx_mmcm_rst = 0; `STEP("rx mmcm", rx_mmcm_locked) repeat (4) @(posedge rxusrclk2); rxuserrdy = 1;
            `STEP("tx/rx resetdone", txresetdone && rxresetdone)
            @(posedge sys); al_rst = 0; tx_run_al = 1;
            `STEP("tx phase alignment", tx_al_done || TXBUFD)
            #(20_000_000);                        // CDR settles on the aligned TX stream
            rx_run_al = 1;
            `STEP("rx phase alignment", rx_al_done || RXBUFD)
            #(2_000_000);
            t_tx.delete(); lmin = 1e12; lmax = 0; lsum = 0; nmk = 0; kfirst = -1; kdiff = 0;
            @(posedge txusrclk2); send = 1'b1; measure = 1'b1;
            tm = $realtime;
            wait (nmk >= `NMK || $realtime - tm > 100_000_000);
            send = 1'b0;
            #(500_000);
            $display("lock %0d: %0d markers, latency min %0.3f max %0.3f mean %0.3f ns, alignment k=%0d (%0d changes), txbuf %b rxbuf %b",
                n, nmk, lmin/1e3, lmax/1e3, (nmk ? lsum/nmk : 0)/1e3, kfirst, kdiff, txbufstatus, rxbufstatus);
            if (nmk < `NMK) $display("ERR lock %0d: %0d markers", n, nmk);
            if (lmin < gmin) gmin = lmin;
            if (lmax > gmax) gmax = lmax;
        end
        $display("ALL: min %0.3f max %0.3f ns", gmin/1e3, gmax/1e3);
        $display("DONE tb_gtcore");
        $finish;
    end
    always @(txdlysreset or txdlysresetdone or txphaligndone or txphinitdone or txphinit or txphalign or txdlyen or rxphalign or rxdlyen or rxdlysreset or rxdlysresetdone or rxphaligndone or tx_al_done or rx_al_done)
        $display("  %0.3f us: tx dlysreset %b done %b phinit %b done %b phalign %b dlyen %b phaligndone %b al_done %b | rx dlysreset %b done %b phalign %b dlyen %b phaligndone %b al_done %b",
            $realtime/1e6, txdlysreset, txdlysresetdone, txphinit, txphinitdone, txphalign, txdlyen, txphaligndone, tx_al_done,
            rxdlysreset, rxdlysresetdone, rxphalign, rxdlyen, rxphaligndone, rx_al_done);
    initial forever begin #(64'd50_000_000); $display("  hb %0.0f us: txdlysreset %b done %b txphaligndone %b | rxdlysreset %b done %b rxphaligndone %b", $realtime/1e6, txdlysreset, txdlysresetdone, txphaligndone, rxdlysreset, rxdlysresetdone, rxphaligndone); end
    initial begin #(64'd2_000_000_000); $display("FAIL tb_gtcore: timeout"); $finish; end
endmodule
`default_nettype wire
