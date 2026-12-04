// SFP A low-latency GT path (tx-k7-gtll): two production eth10g instances (SFP A in TX/RX buffer bypass via
// gtx_ll_lane, SFP B buffered), A and B cross-wired serially, as tb_gtlat. Traffic both ways on SFP A in
// phases; one phase = one GT lock. Every phase checks every frame (no loss, duplicate or corruption) and the
// XGMII TX start -> far XGMII RX start latency per direction against bounds; across phases the latency may
// move (a new phase alignment), within a phase only by the PCS gating (<= one gated cycle).
//   MODE 0: PH phases of traffic, no event (bring-up, bounds; with PPM for +-200 ppm between the ends).
//   MODE 1: between phases a full soft reset of end 0 (eth10g `reset`, the VIO reset: both GT FSMs, the QPLL
//           request, SFP A's TX restart). Checks that end 0's TX clocks never stop through it: TXOUTCLK
//           (the TX MMCM input) keeps its period, the TX MMCM stays locked, the gated TX PCS clock (the
//           trader's clock) never gaps more than one skipped cycle; then relock, realignment and traffic.
//   MODE 2: between phases a pull of the 0->1 SFP A fibre (PULL_US); SFP B and the 1->0 direction stay up. With
//           PULL_US >= 150 (past the wizard's 100 us data_valid timer) end 1's SFP A RX must restart: its RX
//           startup FSM resets the RX MMCM and the RX alignment done falls and rises again (checked); shorter
//           pulls relock without a restart.
//   MODE 3 (TX bypass builds only, define TXBYP: tx-k7-gtll-txexp): between phases end 0's TX MMCM loses lock: its input clock (TXOUTCLK's BUFG) stops for 5 us and its
//           LOCKED is held low for 30 us, so whatever the model does on its own, eth10g's TX MMCM watchdog
//           (20 us without lock -> reset pulse) must fire; then the TX clocks relock and traffic resumes (checked:
//           watchdog count, an MMCM reset seen, every frame). The TX clock continuity checks are off in this mode.
//   Always: GT-pin protocol of the manual alignment on both ends (gtx_bypass_chk.sv). Stale-done check on both ends' SFP A: while GTTXRESET / GTRXRESET is high or that direction's
//   aligner is not in its done state (for 3 stable-clock cycles), its alignment done and FSM done must be 0.
//   MUT_STALE (mutant): forces end 0's TX alignment done high from time 0: the stale-done check must fail.
//   MUT_STALE2 (mutant, MODE 1): forces it high from the soft reset on: the check must fail during the reset.
//   defines: MODE (0), PH (phases, default 2), NFR (frames per direction per phase, 60), PPM (end 1's refclk
//            offset, 0), PULL_US (40), LMIN / LMAX (latency bounds, ns, any lock: 103.5 / 128.0 with TXBYP, 136.0 without; see below), SPREAD (within a
//            lock, ns: 7.0 = one gated PCS cycle, 6.21, plus the TX/RX delay aligners' wander within a lock,
//            up to 0.56 ns in tb_gtcore; the buffered path spreads 6.22 in tb_gtlat)
`timescale 1ps / 1ps
`default_nettype none
`ifndef MODE
`define MODE 0
`endif
`ifndef PH
`define PH 2
`endif
`ifndef NFR
`define NFR 60
`endif
`ifndef PPM
`define PPM 0
`endif
`ifndef PULL_US
`define PULL_US 40
`endif
// Latency bounds (any lock, ns), from the design: the pre-trim TX+RX-bypass path spanned 128.36..140.45 ns over 9
// locks (0 / +-200 ppm, both directions); the PHY trim (0x00110004) removes exactly 3 gated PCS cycles, 3 x 6.206 =
// 18.618 ns -> 109.74..121.84; margin one gated cycle (6.206) on each side -> 103.5 / 128.0 with TXBYP. Without it
// (RX-only bypass, 0x00110006) the buffered TX adds back the TX bypass saving, 6..8 ns in tb_gtcore (TX FIFO fill):
// upper bound 128.0 + 8.0 = 136.0.
`ifndef LMIN
`define LMIN 103.5
`endif
`ifndef LMAX
`ifdef TXBYP
`define LMAX 128.0
`else
`define LMAX 136.0
`endif
`endif
`ifndef SPREAD
`define SPREAD 7.0
`endif
module status_vio (input wire clk, input wire [31:0] probe_in0, probe_in1, probe_in2, probe_in3, probe_in4, probe_in5,
    probe_in6, probe_in7, probe_in8, probe_in9, probe_in10,
    output wire probe_out0, output wire probe_out1, output wire [1:0] probe_out2, output wire [1:0] probe_out3);
    assign probe_out0 = 1'b0; assign probe_out1 = 1'b0; assign probe_out2 = 2'b00; assign probe_out3 = 2'b00;
endmodule

module tb_gtll;
    localparam real PR0 = 6400.0;
    localparam real PR1 = 6400.0 * (1.0 + `PPM * 1e-6);
    reg r0 = 0, r1 = 0, sys0 = 0, sys1 = 0;
    always #(PR0/2) r0 = ~r0;
    initial begin #777; forever #(PR1/2) r1 = ~r1; end
    always #5000 sys0 = ~sys0;
    initial begin #3333; forever #5000 sys1 = ~sys1; end

    wire a0p, a0n, a1p, a1n, b0p, b0n, b1p, b1n;
    reg  pull = 1'b0;                                    // MODE 2: the 0->1 SFP A fibre is out
    wire a0p_l = pull ? 1'b0 : a0p, a0n_l = pull ? 1'b1 : a0n;
    wire        txclk [0:1], rxclk [0:1], txrst [0:1], rxrst [0:1];
    reg  [63:0] xtxd [0:1];
    reg  [7:0]  xtxc [0:1];
    wire [63:0] xrxd [0:1];
    wire [7:0]  xrxc [0:1];
    wire [1:0]  link [0:1];
    initial begin xtxd[0] = 64'h0707070707070707; xtxd[1] = 64'h0707070707070707; xtxc[0] = 8'hFF; xtxc[1] = 8'hFF; end

    eth10g u0 (.clk(sys0), .led(), .stat(), .rates(), .rates_tgl(),
        .sfp_refclk_p(r0), .sfp_refclk_n(~r0),
        .sfp_a_rx_p(a1p), .sfp_a_rx_n(a1n), .sfp_a_tx_p(a0p), .sfp_a_tx_n(a0n), .sfp_a_tx_disable(),
        .sfp_b_rx_p(b1p), .sfp_b_rx_n(b1n), .sfp_b_tx_p(b0p), .sfp_b_tx_n(b0n), .sfp_b_tx_disable(),
        .tx_pcs_clk_o(txclk[0]), .tx_pcs_rst_o(txrst[0]), .xgmii_txd_a(xtxd[0]), .xgmii_txc_a(xtxc[0]),
        .rx_pcs_clk_a(rxclk[0]), .rx_pcs_rst_a(rxrst[0]), .xgmii_rxd_a(xrxd[0]), .xgmii_rxc_a(xrxc[0]),
        .xgmii_txd_b(64'h0707070707070707), .xgmii_txc_b(8'hFF),
        .rx_pcs_clk_b(), .rx_pcs_rst_b(), .xgmii_rxd_b(), .xgmii_rxc_b(), .link(link[0]), .rxwd());
    eth10g u1 (.clk(sys1), .led(), .stat(), .rates(), .rates_tgl(),
        .sfp_refclk_p(r1), .sfp_refclk_n(~r1),
        .sfp_a_rx_p(a0p_l), .sfp_a_rx_n(a0n_l), .sfp_a_tx_p(a1p), .sfp_a_tx_n(a1n), .sfp_a_tx_disable(),
        .sfp_b_rx_p(b0p), .sfp_b_rx_n(b0n), .sfp_b_tx_p(b1p), .sfp_b_tx_n(b1n), .sfp_b_tx_disable(),
        .tx_pcs_clk_o(txclk[1]), .tx_pcs_rst_o(txrst[1]), .xgmii_txd_a(xtxd[1]), .xgmii_txc_a(xtxc[1]),
        .rx_pcs_clk_a(rxclk[1]), .rx_pcs_rst_a(rxrst[1]), .xgmii_rxd_a(xrxd[1]), .xgmii_rxc_a(xrxc[1]),
        .xgmii_txd_b(64'h0707070707070707), .xgmii_txc_b(8'hFF),
        .rx_pcs_clk_b(), .rx_pcs_rst_b(), .xgmii_rxd_b(), .xgmii_rxc_b(), .link(link[1]), .rxwd());

    // shorten the 10 ms power-on reset to ~20 us
    initial begin
        force u0.por_cnt = 20'hFF800; force u1.por_cnt = 20'hFF800;
        #1000; release u0.por_cnt; release u1.por_cnt;
    end

    integer errs = 0;
    task automatic err(input string m); begin errs = errs + 1; $display("ERR %0.3f us: %s", $realtime / 1e6, m); end endtask

    // ---------------- traffic (as tb_gtlat), gated per phase ----------------
    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : ln
        localparam [63:0] IDLE = 64'h0707070707070707;
        integer   sent = 0, gap = 0, w = 0, quota = 0;
        real      t_tx [$];
        reg       go = 1'b0;
        always @(posedge txclk[g]) begin
            if (txrst[g] || !go) begin
                xtxd[g] <= IDLE; xtxc[g] <= 8'hFF; w <= 0; gap <= 0;
            end else if (w == 0) begin
                if (gap < 40 || sent >= quota) begin
                    xtxd[g] <= IDLE; xtxc[g] <= 8'hFF; gap <= gap + 1;
                end else begin
                    xtxd[g] <= 64'hD5555555555555FB; xtxc[g] <= 8'h01; w <= 1;
                    t_tx.push_back($realtime);
                end
            end else if (w <= 8) begin
                xtxd[g] <= {g[7:0], sent[15:0], w[7:0], 32'hA5A5_0000 | sent[15:0]}; xtxc[g] <= 8'h00; w <= w + 1;
            end else begin
                xtxd[g] <= 64'h07070707070707FD; xtxc[g] <= 8'hFF; w <= 0; gap <= 0; sent <= sent + 1;
            end
        end
    end endgenerate

    // receiver g checks the frames of sender 1-g; `want` counts across phases (nothing may be lost: traffic
    // only runs while both ends are locked and has drained before every event)
    integer rcv [0:1];
    real    lmin [0:1], lmax [0:1], lsum [0:1], gmin [0:1], gmax [0:1];
    generate for (g = 0; g < 2; g = g + 1) begin : ck
        integer w = 0, want = 0, n = 0;
        initial begin rcv[g] = 0; gmin[g] = 1e12; gmax[g] = 0; end
        always @(posedge rxclk[g]) begin
            if (!ln[1-g].go) w = 0;
            else if (xrxc[g] == 8'h01 && xrxd[g][7:0] == 8'hFB) begin
                real l;
                if (w != 0) err($sformatf("%0d: start inside frame %0d", g, want));
                if (ln[1-g].t_tx.size() == 0) err($sformatf("%0d: start with no frame sent", g));
                else begin
                    l = $realtime - ln[1-g].t_tx.pop_front();
                    if (l < lmin[g]) lmin[g] = l;
                    if (l > lmax[g]) lmax[g] = l;
                    lsum[g] = lsum[g] + l;
                end
                w = 1;
            end else if (w >= 1 && w <= 8) begin
                if (xrxc[g] != 8'h00 || xrxd[g] != {8'(1-g), want[15:0], w[7:0], 32'hA5A5_0000 | want[15:0]})
                    err($sformatf("%0d: frame %0d word %0d = %h/%h", g, want, w, xrxd[g], xrxc[g]));
                w = w + 1;
            end else if (w == 9) begin
                if (!(xrxc[g] == 8'hFF && xrxd[g][7:0] == 8'hFD)) err($sformatf("%0d: frame %0d end %h/%h", g, want, xrxd[g], xrxc[g]));
                rcv[g] = rcv[g] + 1; want = want + 1; w = 0;
            end
        end
    end endgenerate

    // ---------------- end 0 TX clock continuity (after its first TX bring-up) ----------------
    real t_oc = 0, t_pc = 0, oc_min = 1e12, oc_max = 0, pc_max = 0;
    integer mmcm_drops = 0;
    // tx_up (tb side): end 0's TX MMCM has locked once after por (the TX clocks must not stop after that)
    reg tx_up = 1'b0;
    always @(posedge u0.tx_mmcm_locked) if (!u0.por) tx_up = 1'b1;
    always @(posedge u0.u_txmmcm.clkin) begin
        if (tx_up && t_oc > 0) begin
            if ($realtime - t_oc < oc_min) oc_min = $realtime - t_oc;
            if ($realtime - t_oc > oc_max) oc_max = $realtime - t_oc;
        end
        t_oc = $realtime;
    end
    always @(posedge txclk[0]) begin
        if (tx_up && t_pc > 0 && $realtime - t_pc > pc_max) pc_max = $realtime - t_pc;
        t_pc = $realtime;
    end
    always @(negedge u0.tx_mmcm_locked) if (tx_up) mmcm_drops = mmcm_drops + 1;
    // a clock that stops entirely shows up as no edges: also sample the gap from the testbench side
    always #(64'd1_000_000) if (tx_up && `MODE != 3) begin
        if ($realtime - t_oc > 20_000) err("end 0 TX MMCM input clock stopped");
        if ($realtime - t_pc > 20_000) err("end 0 TX PCS clock stopped");
    end

    // progress: every 20 us of simulated time (the GT model runs a few us per wall-clock minute)
    initial forever begin #(64'd20_000_000);
        $display("  hb %0.0f us: end0 qpll %b txmmcm %b txfsm %b rxfsm %b align %b lock %b | end1 qpll %b txmmcm %b txfsm %b rxfsm %b align %b lock %b | rcv %0d %0d",
            $realtime/1e6, u0.qplllock, u0.tx_mmcm_locked, u0.tx_fsm_done, u0.rx_fsm_done, u0.rx_phal_done_a, u0.block_lock,
            u1.qplllock, u1.tx_mmcm_locked, u1.tx_fsm_done, u1.rx_fsm_done, u1.rx_phal_done_a, u1.block_lock, rcv[1], rcv[0]);
    end


    // ---------------- stale-done check (SFP A, both ends) ----------------
    // TX: GTTXRESET high or the TX aligner not in PHALIGN_DONE (4'b1000) -> tx_phalign_done and tx_fsm_done[0] low;
    // RX: GTRXRESET high or the RX aligner (gtx_rx_phalign) not in DONE (3'd6) -> rx_phalign_done and rx_fsm_done[0] low.
    // The condition must hold for 3 consecutive sys-clock samples, the current one included (the dones are
    // registered one or two cycles after it; at a done's rising edge the condition has just ended).
    integer stale = 0;
`define STALECHK(U, SYS) \
    begin : stale_``U \
        reg [2:0] ct = 0, cr = 0; \
`ifdef TXBYP \
        wire ctn = U.u_gta.gttxreset || U.u_gta.u_txal.tx_phalign_manual_state != 4'b1000; \
        wire tdn = U.u_gta.tx_phalign_done || U.tx_fsm_done[0]; \
`else \
        wire ctn = U.u_gta.gttxreset; \
        wire tdn = U.tx_fsm_done[0]; \
`endif \
        wire crn = U.u_gta.gtrxreset || U.u_gta.u_rxal.st != 3'd6; \
        always @(posedge SYS) begin \
            ct <= {ct[1:0], ctn}; \
            cr <= {cr[1:0], crn}; \
            if (ctn && ct[1] && ct[0] && tdn) begin \
                stale = stale + 1; if (stale <= 5) err($sformatf("%m: TX done while reset / not aligned (fsm %b)", U.tx_fsm_done[0])); end \
            if (crn && cr[1] && cr[0] && (U.u_gta.rx_phalign_done || U.rx_fsm_done[0])) begin \
                stale = stale + 1; if (stale <= 5) err($sformatf("%m: RX done while reset / not aligned (align %b fsm %b)", U.u_gta.rx_phalign_done, U.rx_fsm_done[0])); end \
        end \
    end
    if (1) `STALECHK(u0, sys0)
    if (1) `STALECHK(u1, sys1)
`ifdef MUT_STALE
    initial force u0.tx_fsm_done[0] = 1'b1;
`endif


    // ---------------- GT-pin protocol of SFP A's manual alignment, both ends (gtx_bypass_chk.sv) ----------------
`ifdef TXBYP
`define BPTX(U) .gttxreset(U.u_gta.gttxreset), .txdlysreset(U.u_gta.txdlysreset), .txdlysresetdone(U.u_gta.txdlysresetdone), \
        .txphinit(U.u_gta.txphinit), .txphinitdone(U.u_gta.txphinitdone), .txphalign(U.u_gta.txphalign), \
        .txphaligndone(U.u_gta.txphaligndone), .txdlyen(U.u_gta.txdlyen), .tx_done(U.u_gta.tx_phalign_done),
`else
`define BPTX(U) .gttxreset(1'b0), .txdlysreset(1'b0), .txdlysresetdone(1'b0), .txphinit(1'b0), .txphinitdone(1'b0), \
        .txphalign(1'b0), .txphaligndone(1'b0), .txdlyen(1'b0), .tx_done(1'b0),
`endif
`define BPCHK(U) \
    gtx_bypass_chk #(.NAME(`"U SFP A`")) chk_``U ( `BPTX(U) \
        .gtrxreset(U.u_gta.gtrxreset), .rxdlysreset(U.u_gta.rxdlysreset), .rxdlysresetdone(U.u_gta.rxdlysresetdone), \
        .rxphalign(U.u_gta.rxphalign), .rxphaligndone(U.u_gta.rxphaligndone), .rxdlyen(U.u_gta.rxdlyen), \
        .rx_done(U.u_gta.rx_phalign_done));
    `BPCHK(u0)
    `BPCHK(u1)

    // ---------------- MODE 2: end 1's SFP A RX restart and realignment during a pull ----------------
    integer rx_restarts = 0, rx_al_falls = 0, rx_al_rises = 0;
    reg     in_event = 1'b0;
    integer wd0 = 0, mrst = 0;
    always @(posedge u0.u_txmmcm.rst) if (in_event) mrst = mrst + 1;
    always @(posedge u1.rx_mmcm_rst[0]) if (in_event) rx_restarts = rx_restarts + 1;
    always @(negedge u1.rx_phal_done_a) if (in_event) rx_al_falls = rx_al_falls + 1;
    always @(posedge u1.rx_phal_done_a) if (in_event) rx_al_rises = rx_al_rises + 1;

    // ---------------- phases ----------------
    wire up = u0.block_lock[0] && u1.block_lock[0] && u0.block_lock[1] && u1.block_lock[1]
              && u0.rx_phal_done_a && u1.rx_phal_done_a;
    task automatic wait_up(input string what);
        real t0; t0 = $realtime;
        while (!up && $realtime - t0 < 2e9) #100_000;
        if (!up) begin err($sformatf("%s: no relock in 2 ms (lock A %b%b B %b%b, align %b %b)", what,
            u1.block_lock[0], u0.block_lock[0], u1.block_lock[1], u0.block_lock[1], u1.rx_phal_done_a, u0.rx_phal_done_a)); end
        else $display("  %0.3f us: %s: all locked and aligned", $realtime / 1e6, what);
    endtask
    task automatic run_phase(input integer p);
        integer r0_, r1_; real t0;
        r0_ = rcv[0]; r1_ = rcv[1];
        for (int k = 0; k < 2; k++) begin lmin[k] = 1e12; lmax[k] = 0; lsum[k] = 0; end
        #(2_000_000);
        ln[0].quota = ln[0].sent + `NFR; ln[1].quota = ln[1].sent + `NFR;
        ln[0].go = 1'b1; ln[1].go = 1'b1;
        t0 = $realtime;
        while ((rcv[0] < r0_ + `NFR || rcv[1] < r1_ + `NFR) && $realtime - t0 < 200e6) #100_000;
        #(1_000_000);
        ln[0].go = 1'b0; ln[1].go = 1'b0;
        for (int k = 1; k >= 0; k--) begin
            int n; n = (k == 1) ? rcv[1] - r1_ : rcv[0] - r0_;
            $display("phase %0d %0d->%0d: %0d frames, latency min %0.3f max %0.3f mean %0.3f ns, spread %0.3f, net of the 6.206 ns quantisation %0.3f",
                p, 1-k, k, n, lmin[k]/1e3, lmax[k]/1e3, (n ? lsum[k]/n : 0)/1e3, (lmax[k]-lmin[k])/1e3,
                (lmax[k]-lmin[k])/1e3 - 6.206 * $floor((lmax[k]-lmin[k])/1e3/6.206 + 0.5));
            if (n != `NFR) err($sformatf("phase %0d %0d->%0d: %0d frames, want %0d", p, 1-k, k, n, `NFR));
            if (n && (lmin[k] < `LMIN * 1e3 || lmax[k] > `LMAX * 1e3))
                err($sformatf("phase %0d %0d->%0d: latency outside [%0.1f, %0.1f] ns", p, 1-k, k, `LMIN, `LMAX));
            if (n && lmax[k] - lmin[k] > `SPREAD * 1e3)
                err($sformatf("phase %0d %0d->%0d: spread %0.3f ns > %0.1f within a lock", p, 1-k, k, (lmax[k]-lmin[k])/1e3, `SPREAD));
            if (lmin[k] < gmin[k]) gmin[k] = lmin[k];
            if (lmax[k] > gmax[k]) gmax[k] = lmax[k];
        end
    endtask

    initial begin : main
        wait_up("bring-up");
        for (int p = 0; p < `PH; p++) begin
            if (p > 0) begin
                if (`MODE == 1) begin
                    $display("  %0.3f us: soft reset of end 0", $realtime / 1e6);
                    force u0.vio_rst = 1'b1;
`ifdef MUT_STALE2
                    force u0.tx_fsm_done[0] = 1'b1;
`endif
                    #(2_000_000); release u0.vio_rst;
                    // wait until the restart has really started before waiting for the relock
                    #(5_000_000);
`ifdef TXBYP
                end else if (`MODE == 3) begin
                    $display("  %0.3f us: end 0 TX MMCM: input stopped 5 us, LOCKED held low 30 us", $realtime / 1e6);
                    wd0 = u0.tx_wd_n; mrst = 0; in_event = 1'b1;
                    force u0.tx_mmcm_locked = 1'b0;
                    force u0.txoutclk_a_bufg = 1'b0; #(5_000_000); release u0.txoutclk_a_bufg;
                    #(25_000_000); release u0.tx_mmcm_locked;
                    #(60_000_000);                     // MMCM relock, TX PCS out of reset
                    in_event = 1'b0;
                    $display("  end 0 TX MMCM watchdog resets %0d, MMCM resets seen %0d, locked %b", u0.tx_wd_n - wd0, mrst, u0.tx_mmcm_locked);
                    if (u0.tx_wd_n == wd0 || mrst == 0) err("end 0 TX MMCM watchdog did not reset the MMCM");
                    if (!u0.tx_mmcm_locked) err("end 0 TX MMCM did not relock");
`endif
                end else if (`MODE == 2) begin
                    $display("  %0.3f us: pull 0->1 SFP A for %0d us", $realtime / 1e6, `PULL_US);
                    rx_restarts = 0; rx_al_falls = 0; rx_al_rises = 0; in_event = 1'b1;
                    pull = 1'b1; #(`PULL_US * 1_000_000); pull = 1'b0;
                    if (!u0.block_lock[1] || !u1.block_lock[1]) err("SFP B lost lock during the SFP A pull");
                    if (!u0.block_lock[0]) err("1->0 SFP A lost lock during the 0->1 pull");
                end
                wait_up($sformatf("event %0d", p));
                if (`MODE == 2) begin
                    in_event = 1'b0;
                    $display("  end 1 SFP A RX during the pull: %0d RX MMCM resets (FSM restarts), alignment done fell %0d rose %0d",
                        rx_restarts, rx_al_falls, rx_al_rises);
                    if (`PULL_US >= 150 && (rx_restarts == 0 || rx_al_falls == 0 || rx_al_rises == 0 || !u1.rx_phal_done_a))
                        err("PULL_US >= 150 but end 1's SFP A RX did not restart and realign");
                end
            end
            run_phase(p);
        end
        $display("ALL 0->1: min %0.3f max %0.3f ns   1->0: min %0.3f max %0.3f ns", gmin[1]/1e3, gmax[1]/1e3, gmin[0]/1e3, gmax[0]/1e3);
        $display("end 0 TX clocks: TXOUTCLK period %0.3f..%0.3f ns, TX PCS clock max gap %0.3f ns, TX MMCM lock drops %0d",
            oc_min/1e3, oc_max/1e3, pc_max/1e3, mmcm_drops);
        if (`MODE != 3) begin
            if (oc_min < 6.3e3 || oc_max > 6.5e3) err("end 0 TXOUTCLK period out of 6.3..6.5 ns");
            if (pc_max > 13.0e3) err("end 0 TX PCS clock gap > 13 ns");
            if (mmcm_drops != 0) err("end 0 TX MMCM lost lock");
        end
        $display("stale-done violations: %0d, GT-pin protocol violations: end 0 %0d, end 1 %0d", stale, chk_u0.errs, chk_u1.errs);
        if (chk_u0.errs || chk_u1.errs) err("GT-pin protocol violations (gtx_bypass_chk)");
        if (errs == 0) $display("PASS tb_gtll MODE %0d", `MODE);
        else $display("FAIL tb_gtll MODE %0d: %0d errors", `MODE, errs);
        $finish;
    end
    initial begin #(64'd6_000_000_000); $display("FAIL tb_gtll: timeout"); $finish; end
endmodule
`default_nettype wire
