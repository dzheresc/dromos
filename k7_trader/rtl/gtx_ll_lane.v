// SFP A low-latency GTX lane (tx-k7-gtll): TX and RX buffers bypassed, raw 64-bit at 10.3125 Gb/s, QPLL from
// eth10g. Replaces the wizard's own init (ip/gtx10g_ll/gtx10g_ll_init.v) one for one, with the same generated
// pieces: the GT wrapper gtx10g_ll_multi_gt and the wizard's TX/RX startup FSMs (so the reset, data_valid,
// 100 us RX restart and DFE-hold behaviour that rx_lock_wd relies on is the wizard's, unchanged), plus the
// same CDR-lock wait. The only difference: manual phase alignment (TX: the wizard's FSM from the 2-lane
// gtx10g_llm IP with one lane; RX: gtx_rx_phalign) instead of the 1-lane wizard's auto mode, which the GTX does
// not complete (sim/tb_gtcore).
// Clocking contract (UG476 buffer bypass): TXUSRCLK/TXUSRCLK2 come from this lane's TXOUTCLK (TXOUTCLKSEL =
// TXPLLREFCLK_DIV1, the 156.25 MHz reference) through a BUFG and eth10g's TX MMCM; the TX delay aligner
// closes its loop through that path (from the reference clock pin instead it never finishes, tb_gtcore).
// RXUSRCLK/RXUSRCLK2 come from RXOUTCLK (RXOUTCLKPMA), as for the buffered lane.
// Ports: those of the wizard's top level (ip/gtx10g_ll/gtx10g_ll.v) that eth10g uses, same names without gt0_.
`default_nettype none
module gtx_ll_lane (
    input  wire        sysclk,                 // 100 MHz stable clock (also DRP clock)
    input  wire        soft_reset_tx, soft_reset_rx,
    output wire        tx_fsm_reset_done, rx_fsm_reset_done,
    input  wire        data_valid,
    input  wire        tx_mmcm_lock,
    output wire        tx_mmcm_reset,
    input  wire        rx_mmcm_lock,
    output wire        rx_mmcm_reset,
    input  wire        qplllock, qpllrefclklost,
    output wire        qpllreset,
    input  wire        qplloutclk, qplloutrefclk,
    input  wire        rxusrclk, rxusrclk2,
    output wire [63:0] rxdata,
    input  wire        gtxrxp, gtxrxn,
    output wire        rxoutclk,
    input  wire        rxpolarity,
    output wire        rxresetdone,
    input  wire        txusrclk, txusrclk2,
    input  wire [63:0] txdata,
    output wire        gtxtxn, gtxtxp,
    output wire        txoutclk,
    output wire        txresetdone,
    input  wire        txpolarity,
    input  wire        txdly_hold,             // txexp: drop TXDLYEN once the TX is aligned (async, static)
    // buffer-bypass status (sysclk domain): alignment done per direction (TX: since the last TX reset)
    output wire        tx_phalign_done, rx_phalign_done
);
    localparam integer STABLE_CLOCK_PERIOD = 10;
    localparam integer WAIT_TIME_CDRLOCK = (100000 / 10.3125) / STABLE_CLOCK_PERIOD;   // as the wizard's init

    wire gttxreset, gtrxreset, txuserrdy, rxuserrdy;
    wire rxdfeagchold, rxdfelfhold;
    wire txdlysreset, txdlysresetdone, txphinit, txphinitdone, txphalign, txphaligndone, txdlyen;
    wire rxdlysreset, rxdlysresetdone, rxphalign, rxphaligndone, rxdlyen;
    wire run_tx_al, rst_tx_al, run_rx_al, rst_rx_al;

    gtx10g_ll_multi_gt #(.WRAPPER_SIM_GTRESET_SPEEDUP("TRUE")) gtx10g_ll_i (
        .gt0_drpaddr_in(9'd0), .gt0_drpclk_in(sysclk), .gt0_drpdi_in(16'd0), .gt0_drpdo_out(),
        .gt0_drpen_in(1'b0), .gt0_drprdy_out(), .gt0_drpwe_in(1'b0),
        .gt0_dmonitorout_out(), .gt0_loopback_in(3'd0), .gt0_rxrate_in(3'd0),
        .gt0_eyescanreset_in(1'b0), .gt0_rxuserrdy_in(rxuserrdy), .gt0_eyescandataerror_out(),
        .gt0_eyescantrigger_in(1'b0), .gt0_rxcdrhold_in(1'b0),
        .gt0_rxusrclk_in(rxusrclk), .gt0_rxusrclk2_in(rxusrclk2), .gt0_rxdata_out(rxdata),
        .gt0_rxprbserr_out(), .gt0_rxprbssel_in(3'd0), .gt0_rxprbscntreset_in(1'b0),
        .gt0_gtxrxp_in(gtxrxp), .gt0_gtxrxn_in(gtxrxn),
        .gt0_rxbufreset_in(1'b0), .gt0_rxbufstatus_out(),
        .gt0_rxdlyen_in(rxdlyen), .gt0_rxdlysreset_in(rxdlysreset), .gt0_rxdlysresetdone_out(rxdlysresetdone),
        .gt0_rxphalign_in(rxphalign), .gt0_rxphaligndone_out(rxphaligndone), .gt0_rxphalignen_in(1'b1),
        .gt0_rxphdlyreset_in(1'b0), .gt0_rxphmonitor_out(), .gt0_rxphslipmonitor_out(),
        .gt0_rxdfeagchold_in(rxdfeagchold), .gt0_rxdfelfhold_in(rxdfelfhold), .gt0_rxdfelpmreset_in(1'b0),
        .gt0_rxmonitorout_out(), .gt0_rxmonitorsel_in(2'd0), .gt0_rxratedone_out(),
        .gt0_rxoutclk_out(rxoutclk), .gt0_rxoutclkfabric_out(),
        .gt0_gtrxreset_in(gtrxreset), .gt0_rxpcsreset_in(1'b0), .gt0_rxpmareset_in(1'b0),
        .gt0_rxlpmen_in(1'b0), .gt0_rxpolarity_in(rxpolarity), .gt0_rxslide_in(1'b0),
        .gt0_rxresetdone_out(rxresetdone),
        .gt0_txpostcursor_in(5'd0), .gt0_txprecursor_in(5'd0),
        .gt0_gttxreset_in(gttxreset), .gt0_txuserrdy_in(txuserrdy),
        .gt0_txusrclk_in(txusrclk), .gt0_txusrclk2_in(txusrclk2), .gt0_txprbsforceerr_in(1'b0),
        .gt0_txdlyen_in(txdlyen & ~(txdly_hold & tx_phalign_done)), .gt0_txdlysreset_in(txdlysreset), .gt0_txdlysresetdone_out(txdlysresetdone),
        .gt0_txphalign_in(txphalign), .gt0_txphaligndone_out(txphaligndone), .gt0_txphalignen_in(1'b1),
        .gt0_txphdlyreset_in(1'b0), .gt0_txphinit_in(txphinit), .gt0_txphinitdone_out(txphinitdone),
        .gt0_txbufstatus_out(), .gt0_txdiffctrl_in(4'b1110), .gt0_txinhibit_in(1'b0), .gt0_txmaincursor_in(7'd0),
        .gt0_txdata_in(txdata), .gt0_gtxtxn_out(gtxtxn), .gt0_gtxtxp_out(gtxtxp),
        .gt0_txoutclk_out(txoutclk), .gt0_txoutclkfabric_out(), .gt0_txoutclkpcs_out(),
        .gt0_txpcsreset_in(1'b0), .gt0_txpmareset_in(1'b0), .gt0_txresetdone_out(txresetdone),
        .gt0_txpolarity_in(txpolarity), .gt0_txprbssel_in(3'd0),
        .gt0_qplloutclk_in(qplloutclk), .gt0_qplloutrefclk_in(qplloutrefclk)
    );

    // the gtx10g_llm wizard's TX FSM (manual alignment config: MAX_WAIT_BYPASS 75264, the 1-lane auto one has 37632),
    // so FSM and aligner are the wizard's manual pair; the RX FSMs of both IPs are identical
    gtx10g_llm_TX_STARTUP_FSM #(.EXAMPLE_SIMULATION(0), .STABLE_CLOCK_PERIOD(STABLE_CLOCK_PERIOD),
        .RETRY_COUNTER_BITWIDTH(8), .TX_QPLL_USED("TRUE"), .RX_QPLL_USED("TRUE"), .PHASE_ALIGNMENT_MANUAL("TRUE")
    ) u_txfsm (
        .STABLE_CLOCK(sysclk), .TXUSERCLK(txusrclk), .SOFT_RESET(soft_reset_tx),
        .QPLLREFCLKLOST(qpllrefclklost), .CPLLREFCLKLOST(1'b0), .QPLLLOCK(qplllock), .CPLLLOCK(1'b1),
        .TXRESETDONE(txresetdone), .MMCM_LOCK(tx_mmcm_lock), .GTTXRESET(gttxreset), .MMCM_RESET(tx_mmcm_reset),
        .QPLL_RESET(qpllreset), .CPLL_RESET(), .TX_FSM_RESET_DONE(tx_fsm_reset_done), .TXUSERRDY(txuserrdy),
        .RUN_PHALIGNMENT(run_tx_al), .RESET_PHALIGNMENT(rst_tx_al), .PHALIGNMENT_DONE(tx_phalign_done),
        .RETRY_COUNTER());

    // CDR lock wait before the RX phase alignment may start (as the wizard's init)
    reg        cdrlocked = 1'b0;
    reg [15:0] cdr_cnt = 16'd0;
    always @(posedge sysclk)
        if (gtrxreset) begin cdrlocked <= 1'b0; cdr_cnt <= 16'd0; end
        else if (cdr_cnt == WAIT_TIME_CDRLOCK) cdrlocked <= 1'b1;
        else cdr_cnt <= cdr_cnt + 16'd1;

    gtx10g_ll_RX_STARTUP_FSM #(.EXAMPLE_SIMULATION(0), .EQ_MODE("DFE"), .STABLE_CLOCK_PERIOD(STABLE_CLOCK_PERIOD),
        .RETRY_COUNTER_BITWIDTH(8), .TX_QPLL_USED("TRUE"), .RX_QPLL_USED("TRUE"), .PHASE_ALIGNMENT_MANUAL("TRUE")
    ) u_rxfsm (
        .STABLE_CLOCK(sysclk), .RXUSERCLK(rxusrclk), .SOFT_RESET(soft_reset_rx), .DONT_RESET_ON_DATA_ERROR(1'b0),
        .QPLLREFCLKLOST(qpllrefclklost), .CPLLREFCLKLOST(1'b0), .QPLLLOCK(qplllock), .CPLLLOCK(1'b1),
        .RXRESETDONE(rxresetdone), .MMCM_LOCK(rx_mmcm_lock), .RECCLK_STABLE(cdrlocked), .RECCLK_MONITOR_RESTART(1'b0),
        .DATA_VALID(data_valid), .TXUSERRDY(1'b1), .GTRXRESET(gtrxreset), .MMCM_RESET(rx_mmcm_reset),
        .QPLL_RESET(), .CPLL_RESET(), .RX_FSM_RESET_DONE(rx_fsm_reset_done), .RXUSERRDY(rxuserrdy),
        .RUN_PHALIGNMENT(run_rx_al), .RESET_PHALIGNMENT(rst_rx_al), .PHALIGNMENT_DONE(rx_phalign_done),
        .RXDFEAGCHOLD(rxdfeagchold), .RXDFELFHOLD(rxdfelfhold), .RXLPMLFHOLD(), .RXLPMHFHOLD(), .RETRY_COUNTER());

    // TX: the wizard's own manual phase-alignment FSM (from the gtx10g_llm IP: same channel, 2 lanes, buffers off)
    // with one lane, which it special-cases (master sequence DLYSRESET, PHINIT, PHALIGN, DLYEN, done; PHINITDONE
    // through the wizard's sync_pulse). RX: gtx_rx_phalign, the same FSM's master-lane RX sequence without the
    // multi-lane tail that hangs with one lane (see there). Wired as the wizard's init wires its master lane
    // (PHALIGNEN = 1, PHDLYRESET = 0).
    gtx10g_llm_TX_MANUAL_PHASE_ALIGN #(.NUMBER_OF_LANES(1), .MASTER_LANE_ID(0)) u_txal (
        .STABLE_CLOCK(sysclk), .RESET_PHALIGNMENT(rst_tx_al), .RUN_PHALIGNMENT(run_tx_al),
        .PHASE_ALIGNMENT_DONE(tx_phalign_done),
        .TXDLYSRESET(txdlysreset), .TXDLYSRESETDONE(txdlysresetdone), .TXPHINIT(txphinit),
        .TXPHINITDONE(txphinitdone), .TXPHALIGN(txphalign), .TXPHALIGNDONE(txphaligndone), .TXDLYEN(txdlyen));
    gtx_rx_phalign u_rxal (.clk(sysclk), .rst(rst_rx_al), .run(run_rx_al), .done(rx_phalign_done),
        .dlysreset(rxdlysreset), .dlysresetdone(rxdlysresetdone), .phalign(rxphalign), .phaligndone(rxphaligndone),
        .dlyen(rxdlyen));
endmodule
`default_nettype wire
