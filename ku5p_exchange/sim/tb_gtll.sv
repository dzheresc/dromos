// tb_gtll: the production lane (qsfp10g.v gt_lane: low-latency GTY wizard from gen_ip.tcl, gated PCS clocks,
// eth_phy_10g, rx_lock_wd) on the GTYE4 model. Two sides, A and B, of LANES lanes each (lane 0 = gty10g_full with
// the QPLL0, lane 1 = gty10g_ch on lane 0's QPLL0, as in the quad); lane n of A is cross-wired to lane n of B.
// B's refclk and freerun are offset by PPM. Every lane sends frames both ways all the time (frame index in the
// payload); the checkers time XGMII TX /S/ to far-end XGMII RX /S/ and check every word.
// Events, all on side B (verif's adversarial list, scratchpad verif-latbench-0Rhy/adversarial.txt):
//   NWD   rx_lock_wd manual RX datapath resets of B lane EVLANE (the watchdog's reset path)          C4, C6
//   NALL  wizard reset_all of side B: QPLL0, both lanes, TX and RX, buffer-bypass alignment     C4, C6
//   NPULL cable pulls of B lane EVLANE's RX for PULL_US (RX input held at 0): the recovered RX clock    C5
//         stops / wanders; the scaled rx_lock_wd backstop (100 us here) must recover it
// Rules: frames may be lost or cut only on a lane being disturbed, from the event until it has carried 20 good
// frames again; anywhere else any loss, duplicate or bad word is an error (so a B lane EVLANE event must not touch
// lane 1, except reset_all). The latency of every frame is recorded per receiver lock episode (started by its rx_rst
// release, its block lock rising and the far end's tx_rst release) (C6), printed as min / max per episode. Within one lock the 1-in-33 TX / RX pauses add 0 or 1
// gated cycle (6.206 ns) depending on where they fall, and each PMA reset re-picks USRCLK2's phase against USRCLK
// (the user-clock BUFG_GTs are cleared on ~pmaresetdone, PG182), which adds half-cycle (3.103 ns) steps: PASS needs
// <= 6.3 ns (one gated cycle) within a lock and <= 15.92 ns across locks (derived bound 15.418 ns + 0.5, see the check).
// Hard checks besides: TX gate, the cut-through FIFO, the PCS in reset at every user-clock CLR, and each lane's
// fabric TX and RX USRCLK2 (third BUFG_GTs) in phase with the GT's own after every reset.
//   defines: GTLL_MASK (lanes on the low-latency path, default 2'b10: lane 0 buffered and owning the QPLL, lane 1
//            low latency, as qsfp10g's GTLL_LANES), EVLANE (the B lane the events hit, default 1),
//            LANES (1 or 2, default 2), PPM (default 0), NWD, NALL, NPULL (default 0), PULL_US (default 150),
//            FLEN (data words per frame, default 8), GAP (idle words between frames, default 40)
// Also checked all the time, on every lane end:
//   TX gate: the BUFGCE CE is low exactly over TXSEQUENCE 32 (at every USRCLK2 edge, whatever the reset order),
//            and the word the PCS presents during the pause is still there on the next cycle (nothing lost).
//   Cut-through RX FIFO (ex_core's xpm_fifo_async, lane RX clock -> core clock, same parameters): fed with the
//            data words B lane EVLANE receives (the MAC tap's beats; the gated RXDATAVALID clock is its write clock),
//            read on B's 156.25 MHz core clock (B's oscillator, so +/-PPM against the write side); every word
//            must come out once, in order, with no overflow.
`timescale 1ps / 1ps
`default_nettype none
`ifndef LANES
`define LANES 2
`endif
`ifndef PPM
`define PPM 0
`endif
`ifndef NWD
`define NWD 0
`endif
`ifndef NALL
`define NALL 0
`endif
`ifndef NPULL
`define NPULL 0
`endif
`ifndef PULL_US
`define PULL_US 150
`endif
`ifndef GTLL_MASK
`define GTLL_MASK 2
`endif
`ifndef EVLANE
`define EVLANE 1
`endif
`ifndef FLEN
`define FLEN 8
`endif
`ifndef GAP
`define GAP 40
`endif
module tb_gtll;
    localparam integer L = `LANES;
    localparam [1:0]   M = `GTLL_MASK;
    localparam integer EV = `EVLANE;
    localparam real PA = 10000.0, PB = 10000.0 * (1.0 + `PPM * 1e-6);
    reg ra = 0, rb = 0;
    always #(PA/2) ra = ~ra;
    always #(PB/2) rb = ~rb;
    reg rst_a = 1'b1, rst_b = 1'b1;
    initial #(2_000_000) begin rst_a = 1'b0; rst_b = 1'b0; end
    reg  [L-1:0] man_b = 0;
    reg  [L-1:0] pull_b = 0;

    // side s (0 = A, 1 = B), lane n: index 2*n + s
    wire        txp [0:2*L-1], txn [0:2*L-1];
    wire        txclk [0:2*L-1], rxclk [0:2*L-1], txrst [0:2*L-1], rxrst [0:2*L-1], lock [0:2*L-1], bberr [0:2*L-1];
    reg  [63:0] xtxd [0:2*L-1];
    reg  [7:0]  xtxc [0:2*L-1];
    wire [63:0] xrxd [0:2*L-1];
    wire [7:0]  xrxc [0:2*L-1];
    wire        ql [0:1], qc [0:1], qr [0:1];

    genvar n, s;
    generate for (n = 0; n < L; n = n + 1) begin : lane
        for (s = 0; s < 2; s = s + 1) begin : side
            localparam integer I = 2*n + s, F = 2*n + 1 - s;   // this lane, far end
            wire rx_in = (s == 1 && pull_b[n]) ? 1'b0 : txp[F];
            wire q0, q1, q2;
            initial begin xtxd[I] = 64'h0707070707070707; xtxc[I] = 8'hFF; end
            gt_lane #(.FULL(n == 0), .LL(M[n]), .WD_FR_HZ(1_000_000), .WD_BACKSTOP_MS(10)) u (   // backstop 100 us (freerun is 100 MHz)
                .freerun(s ? rb : ra), .refclk(s ? rb : ra), .reset_all(s ? rst_b : rst_a), .manual(s ? man_b[n] : 1'b0),
                .qpll0lock_o(q0), .qpll0outclk_o(q1), .qpll0outrefclk_o(q2),
                .qpll0lock_i(ql[s]), .qpll0outclk_i(qc[s]), .qpll0outrefclk_i(qr[s]),
                .rx_p(rx_in), .rx_n(~rx_in), .tx_p(txp[I]), .tx_n(txn[I]),
                .rxpol(1'b0), .txpol(1'b0), .loopback(3'd0), .tx_diff(5'b11000),
                .txclk(txclk[I]), .tx_rst(txrst[I]), .rxclk(rxclk[I]), .rx_rst(rxrst[I]),
                .xgmii_txd(xtxd[I]), .xgmii_txc(xtxc[I]), .xgmii_rxd(xrxd[I]), .xgmii_rxc(xrxc[I]),
                .tx_done(), .rx_done(), .tx_active(), .rx_active(), .pgood(), .cdrlock(), .bb_err(bberr[I]),
                .block_lock(lock[I]), .high_ber(), .rx_status(), .bad_block(), .wd_retries(), .wd_episodes());
            if (n == 0) begin : q
                assign ql[s] = q0; assign qc[s] = q1; assign qr[s] = q2;
            end
        end
    end endgenerate

    // ---- traffic: per lane end, frames of /S/ + 8 data words + /T/, 40 idle words apart, frame index in the data
    reg go = 1'b0;
    real t_tx [0:2*L-1][int];                 // TX time of frame k, per sender
    integer sent [0:2*L-1];
    generate for (n = 0; n < 2*L; n = n + 1) begin : gen
        integer gap = 0, w = 0;
        initial sent[n] = 0;
        always @(posedge txclk[n]) begin
            if (txrst[n] || !go) begin
                xtxd[n] <= 64'h0707070707070707; xtxc[n] <= 8'hFF; w <= 0; gap <= 0;
            end else if (w == 0) begin
                if (gap < `GAP) begin xtxd[n] <= 64'h0707070707070707; xtxc[n] <= 8'hFF; gap <= gap + 1; end
                else begin xtxd[n] <= 64'hD5555555555555FB; xtxc[n] <= 8'h01; w <= 1; t_tx[n][sent[n]] = $realtime; end
            end else if (w <= `FLEN) begin
                xtxd[n] <= {n[7:0], 8'h00, sent[n][15:0], w[7:0], 24'hA5A55A}; xtxc[n] <= 8'h00; w <= w + 1;
            end else begin
                xtxd[n] <= 64'h07070707070707FD; xtxc[n] <= 8'hFF; w <= 0; gap <= 0; sent[n] <= sent[n] + 1;
            end
        end
    end endgenerate

    // ---- checkers: per receiver n (sender n^1)
    integer errs = 0, ep = 0;                  // ep: lock episode (bumped by every event)
    reg     dstb [0:2*L-1];                    // receiver n is being disturbed (losses allowed)
    integer good [0:2*L-1], rcv [0:2*L-1], lost [0:2*L-1];
    real    emin [0:2*L-1][int], emax [0:2*L-1][int];   // per receiver, per episode: latency, ps
    generate for (n = 0; n < 2*L; n = n + 1) begin : ck
        integer w = 0, k = 0, want = 0, fbad = 0, epr = 0;   // epr: this receiver's lock episode
        // a new lock episode starts at each of: this receiver's PCS leaving reset (rx_rst falling), its block lock
        // rising, and the far end's TX PCS leaving reset (the line alignment it sends can change). eth_phy_10g
        // decodes before block lock (verilog-ethernet: the decoder is not gated by it), so a frame can arrive
        // between rx_rst release and the lock rising; with the lock edge alone it was booked into the old episode
        // (5fb9a42 all5, frame 288).
        always @(negedge rxrst[n] or posedge lock[n] or negedge txrst[n ^ 1]) if (go) epr = epr + 1;
        real    l = 0;
        initial begin dstb[n] = 1'b0; good[n] = 0; rcv[n] = 0; lost[n] = 0; end
        always @(posedge rxclk[n]) begin
            if (!go || rxrst[n]) w = 0;
            else if (xrxc[n] == 8'h01 && xrxd[n][7:0] == 8'hFB) begin
                if (w != 0) begin fbad = 1; end           // a new /S/ inside a frame: the old one was cut
                w = 1; l = $realtime;
            end else if (w >= 1 && w <= `FLEN) begin
                if (w == 1) k = xrxd[n][47:32];
                if (xrxc[n] != 8'h00 || xrxd[n] != {8'(n ^ 1), 8'h00, k[15:0], w[7:0], 24'hA5A55A}) fbad = 1;
                w = w + 1;
            end else if (w == `FLEN + 1) begin
                if (!(xrxc[n] == 8'hFF && xrxd[n][7:0] == 8'hFD)) fbad = 1;
                w = 0;
                if (fbad || !t_tx[n ^ 1].exists(k) || k < want) begin
                    if (!dstb[n]) begin errs = errs + 1; $display("ERR rx %0d: bad frame (index %0d, want %0d) at %0.3f us", n, k, want, $realtime/1e6); end
                end else begin
                    if (k != want) begin
                        lost[n] = lost[n] + (k - want);
                        if (!dstb[n]) begin errs = errs + 1; $display("ERR rx %0d: frames %0d..%0d lost at %0.3f us", n, want, k - 1, $realtime/1e6); end
                    end
                    l = l - t_tx[n ^ 1][k];
`ifdef TRACE
                    if (n == `TRACE) $display("TRACE rx %0d ep %0d frame %0d at %0.3f us latency %0.3f ns", n, epr, k, $realtime/1e6, l/1e3);
`endif
                    if (!emin[n].exists(epr) || l < emin[n][epr]) emin[n][epr] = l;
                    if (!emax[n].exists(epr) || l > emax[n][epr]) emax[n][epr] = l;
                    rcv[n] = rcv[n] + 1; good[n] = good[n] + 1; want = k + 1;
                    if (dstb[n] && good[n] >= 20) dstb[n] = 1'b0;
                end
                fbad = 0;
            end
        end
        always @(posedge lock[n] or posedge bberr[n]) if (bberr[n]) begin errs = errs + 1; $display("ERR rx %0d: buffer-bypass error", n); end
    end endgenerate

    // ---- TX gate: CE low exactly over sequence 32; the paused word is held into the next cycle
    integer gate_err = 0, gate_n = 0;
    generate for (n = 0; n < L; n = n + 1) begin : tg
        for (s = 0; s < 2; s = s + 1) if (M[n]) begin : sd
            reg [63:0] held; reg chk = 1'b0;
            always @(posedge lane[n].side[s].u.txf2) begin
                #1;   // after the update
                gate_n = gate_n + 1;
                if (lane[n].side[s].u.tce !== (lane[n].side[s].u.seq != 6'd32)) begin
                    gate_err = gate_err + 1; if (gate_err < 10) $display("ERR gate lane %0d side %0d: seq %0d tce %b", n, s, lane[n].side[s].u.seq, lane[n].side[s].u.tce);
                end
                if (chk && lane[n].side[s].u.txdata !== held && !lane[n].side[s].u.tx_rst) begin
                    gate_err = gate_err + 1; if (gate_err < 10) $display("ERR gate lane %0d side %0d: paused word not held", n, s);
                end
                chk = (lane[n].side[s].u.seq == 6'd32);
                held = lane[n].side[s].u.txdata;
            end
        end
    end endgenerate

    // ---- user-clock BUFG_GT CLR (~PMA reset done, not synchronized: may cut a runt pulse, UG572) must find the PCS
    //      on that clock already in reset: rx_rst / tx_rst high when rxpmaresetdone / txpmaresetdone falls
    integer clr_err = 0, clr_n = 0;
    generate for (n = 0; n < L; n = n + 1) begin : cl
        for (s = 0; s < 2; s = s + 1) if (M[n]) begin : sd
            always @(negedge lane[n].side[s].u.rxpmad) if (go) begin
                clr_n = clr_n + 1;
                if (!lane[n].side[s].u.rx_rst) begin clr_err = clr_err + 1; $display("ERR lane %0d side %0d: RX BUFG_GT CLR with rx_rst low at %0.3f us", n, s, $realtime/1e6); end
            end
            always @(negedge lane[n].side[s].u.txpmad) if (go) begin
                clr_n = clr_n + 1;
                if (!lane[n].side[s].u.tx_rst) begin clr_err = clr_err + 1; $display("ERR lane %0d side %0d: TX BUFG_GT CLR with tx_rst low at %0.3f us", n, s, $realtime/1e6); end
            end
        end
    end endgenerate

    // ---- PCS reset release on the low-latency lanes: rx_rst / tx_rst fall once per reset episode, only after the
    //      buffer-bypass alignment is done (bb_rxd / bb_txd already 1 at the release), and never re-assert within
    //      RLS_MIN of a release. With the wizard's buffer-bypass controllers never reset (gtwiz_buffbypass_*_reset_in
    //      tied 0, 34107f5), done_out stayed 1 from the previous alignment and the PCS left reset for ~2 cycles at
    //      reset done, then went back into reset for the ~2.3 us alignment: an xpm_fifo_async reset protocol
    //      violation (XPM_FIFO_RESET S-1) for the cut-through RX FIFO behind it. Real retries are >= 100 us apart here.
    localparam real RLS_MIN = 5_000_000.0;      // 5 us
    integer rls_err = 0, rls_n = 0;
    generate for (n = 0; n < L; n = n + 1) begin : rl
        for (s = 0; s < 2; s = s + 1) if (M[n]) begin : sd
            realtime t_rf = -1.0e12, t_tf = -1.0e12;
            always @(negedge lane[n].side[s].u.rx_rst) begin
                rls_n = rls_n + 1; t_rf = $realtime;
                if (lane[n].side[s].u.bb_rxd !== 1'b1 || lane[n].side[s].u.rx_done !== 1'b1) begin
                    rls_err = rls_err + 1; $display("ERR lane %0d side %0d: rx_rst released with rx_done %b bb_rxd %b at %0.3f us", n, s,
                        lane[n].side[s].u.rx_done, lane[n].side[s].u.bb_rxd, $realtime/1e6); end
            end
            always @(posedge lane[n].side[s].u.rx_rst) if ($realtime - t_rf < RLS_MIN) begin
                rls_err = rls_err + 1; $display("ERR lane %0d side %0d: rx_rst re-asserted %0.1f ns after its release at %0.3f us", n, s,
                    ($realtime - t_rf)/1e3, $realtime/1e6); end
            always @(negedge lane[n].side[s].u.tx_rst) begin
                rls_n = rls_n + 1; t_tf = $realtime;
                if (lane[n].side[s].u.bb_txd !== 1'b1 || lane[n].side[s].u.tx_done !== 1'b1) begin
                    rls_err = rls_err + 1; $display("ERR lane %0d side %0d: tx_rst released with tx_done %b bb_txd %b at %0.3f us", n, s,
                        lane[n].side[s].u.tx_done, lane[n].side[s].u.bb_txd, $realtime/1e6); end
            end
            always @(posedge lane[n].side[s].u.tx_rst) if ($realtime - t_tf < RLS_MIN) begin
                rls_err = rls_err + 1; $display("ERR lane %0d side %0d: tx_rst re-asserted %0.1f ns after its release at %0.3f us", n, s,
                    ($realtime - t_tf)/1e3, $realtime/1e6); end
        end
    end endgenerate

    // ---- phase of each lane's fabric RX /2 BUFG_GT against the GT's own RXUSRCLK2 (same source, shared CLR): must
    //      rise on the same edge after every reset, never half a period (3.1 ns) apart (STA treats them as one clock)
    integer ph_err = 0, ph_n = 0;
    generate for (n = 0; n < L; n = n + 1) begin : pm
        for (s = 0; s < 2; s = s + 1) if (M[n]) begin : sd
            realtime t_g = 0, t_t = 0;
            always @(posedge lane[n].side[s].u.urx2) t_g = $realtime;
            always @(posedge lane[n].side[s].u.rxf2) if (lane[n].side[s].u.rxpmad && t_g > 0) begin : chk
                realtime dt;
                dt = $realtime - t_g;     // ~0, or ~6.2 ns when this block runs first at the same time; ~3.1 ns = anti-phase
                ph_n = ph_n + 1;
                if (dt > 1500.0 && dt < 4700.0) begin
                    ph_err = ph_err + 1; if (ph_err < 10) $display("ERR lane %0d side %0d: fabric RX USRCLK2 anti-phase to the GT's at %0.3f us", n, s, $realtime/1e6);
                end
            end
            always @(posedge lane[n].side[s].u.utx2) t_t = $realtime;
            always @(posedge lane[n].side[s].u.txf2) if (lane[n].side[s].u.txpmad && t_t > 0) begin : tchk
                realtime dt;
                dt = $realtime - t_t;
                ph_n = ph_n + 1;
                if (dt > 1500.0 && dt < 4700.0) begin
                    ph_err = ph_err + 1; if (ph_err < 10) $display("ERR lane %0d side %0d: fabric TX USRCLK2 anti-phase to the GT's at %0.3f us", n, s, $realtime/1e6);
                end
            end
        end
    end endgenerate
    // ---- ex_core's cut-through RX FIFO on B lane EVLANE (receiver index 2*EVLANE+1)
    reg core = 0;
    always #(PB * 0.32) core = ~core;           // 156.25 MHz from B's 100 MHz (x 12.5 / 8), half period 3.2 ns x (1 + PPM)
    reg  [31:0] ct_wcnt = 0, ct_rexp = 0;
    integer ct_err = 0, ct_n = 0, ct_max = 0;
    wire        ct_e, ct_rb, ct_ovf, ct_wb;
    wire [138:0] ct_q;
    wire [6:0]  ct_wc;
    // data words = the MAC tap's beats; not during the FIFO's write-reset busy (xpm protocol; note: ex_core
    // writes r_beat without looking at wr_rst_busy, which only matters for a frame right after a lane RX reset)
    wire        ct_we = !rxrst[2*EV+1] && !ct_wb && xrxc[2*EV+1] == 8'h00;
    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("distributed"), .FIFO_WRITE_DEPTH(64), .WRITE_DATA_WIDTH(139), .READ_DATA_WIDTH(139),
        .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .USE_ADV_FEATURES("0005"), .CDC_SYNC_STAGES(2),
        .ECC_MODE("no_ecc"), .RELATED_CLOCKS(0), .DOUT_RESET_VALUE("0"), .FULL_RESET_VALUE(0),
        .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(10), .RD_DATA_COUNT_WIDTH(7), .WR_DATA_COUNT_WIDTH(7),
        .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0)
    ) ct (
        .wr_clk(rxclk[2*EV+1]), .rst(rxrst[2*EV+1]), .wr_en(ct_we), .din({107'd0, ct_wcnt}),
        .full(), .wr_rst_busy(ct_wb), .rd_clk(core), .rd_en(~ct_e & ~ct_rb), .dout(ct_q), .empty(ct_e), .rd_rst_busy(ct_rb),
        .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0), .overflow(ct_ovf), .prog_full(), .wr_data_count(ct_wc),
        .almost_full(), .wr_ack(), .underflow(), .prog_empty(), .almost_empty(), .data_valid(), .sbiterr(), .dbiterr(),
        .rd_data_count()
    );
    always @(posedge rxclk[2*EV+1]) begin
        if (rxrst[2*EV+1]) ct_wcnt <= 0; else if (ct_we) ct_wcnt <= ct_wcnt + 1;
        if (ct_ovf) begin ct_err = ct_err + 1; $display("ERR ct fifo overflow at %0.3f us", $realtime/1e6); end
        if (!rxrst[2*EV+1] && ct_wc > ct_max) ct_max = ct_wc;
    end
    always @(posedge core) begin
        if (ct_rb) ct_rexp <= 0;
        else if (~ct_e) begin
            if (ct_q[31:0] != ct_rexp && !dstb[2*EV+1]) begin ct_err = ct_err + 1; if (ct_err < 10) $display("ERR ct fifo: got %0d want %0d at %0.3f us", ct_q[31:0], ct_rexp, $realtime/1e6); end
            ct_rexp <= ct_q[31:0] + 1; ct_n = ct_n + 1;
        end
    end

`ifdef TRACE
    always @(ql[1]) $display("TRACE ev B qpll0lock=%b at %0.3f us", ql[1], $realtime/1e6);
    always @(lane[1].side[1].u.rxpmad) $display("TRACE ev B lane1 rxpmaresetdone=%b at %0.3f us", lane[1].side[1].u.rxpmad, $realtime/1e6);
    always @(rxrst[3]) $display("TRACE ev B lane1 rx_rst=%b at %0.3f us", rxrst[3], $realtime/1e6);
    always @(lock[3]) $display("TRACE ev B lane1 block_lock=%b at %0.3f us", lock[3], $realtime/1e6);
    always @(rst_b) $display("TRACE ev rst_b=%b at %0.3f us", rst_b, $realtime/1e6);
`endif
    // mark receivers disturbed: an event on B lane m disturbs B lane m's RX and (via its TX) A lane m's RX
    task automatic disturb(input integer m);   // m < 0: every lane
        integer i;
        for (i = 0; i < 2*L; i = i + 1) if (m < 0 || i/2 == m) begin dstb[i] = 1'b1; good[i] = 0; end
    endtask
    task automatic wait_good;
        integer i, done;
        done = 0;
        while (!done) begin
            #(1_000_000);
            done = 1;
            for (i = 0; i < 2*L; i = i + 1) if (dstb[i]) done = 0;
            if ($realtime > 3.0e9) begin $display("ERR: no recovery by 3 ms"); errs = errs + 1; done = 1; end
        end
    endtask

    integer i, j;
    initial begin : main
        wait (lock[0] && lock[1]);
        for (i = 0; i < 2*L; i = i + 1) wait (lock[i]);
        $display("all lanes locked at %0.3f us (LANES %0d, PPM %0d)", $realtime/1e6, L, `PPM);
        #(2_000_000);
        go = 1'b1;
        #(15_000_000);
        for (i = 0; i < `NWD; i = i + 1) begin
            ep = ep + 1; disturb(EV);
            @(posedge rb) man_b[EV] = 1'b1; repeat (4) @(posedge rb); man_b[EV] = 1'b0;
            wait_good; #(3_000_000);
        end
        for (i = 0; i < `NALL; i = i + 1) begin
            ep = ep + 1; disturb(-1);
            rst_b = 1'b1; #(1_000_000 + i * 137_000); rst_b = 1'b0;   // a different TXSEQUENCE phase each time
            wait_good; #(3_000_000);
        end
        for (i = 0; i < `NPULL; i = i + 1) begin
            ep = ep + 1; disturb(EV);
            pull_b[EV] = 1'b1; #(`PULL_US * 1_000_000); pull_b[EV] = 1'b0;
            wait_good; #(3_000_000);
        end
        go = 1'b0; #(2_000_000);
        for (i = 0; i < 2*L; i = i + 1) begin
            real lo, hi;
            lo = 1e12; hi = 0;
            foreach (emin[i][j]) begin
                if (emin[i][j] < lo) lo = emin[i][j];
                if (emax[i][j] > hi) hi = emax[i][j];
            end
            $display("lane %0d %s: %0d frames (%0d lost in events), %0d lock episodes, latency %0.3f .. %0.3f ns (spread %0.3f)", i/2,
                     i % 2 ? "A->B" : "B->A", rcv[i], lost[i], emin[i].num(), lo/1e3, hi/1e3, (hi-lo)/1e3);
            foreach (emin[i][j]) begin
                $display("  episode %0d: %0.3f .. %0.3f ns", j, emin[i][j]/1e3, emax[i][j]/1e3);
                // within one lock: the 1-in-33 pauses (TX sequence 32, RX datavalid) add 0 or 1 gated cycle
                // (6.3 ns: one gated cycle, 6.206 ns, + margin. It was 9.4 ns, fitted to a 9.309 ns episode of the pre-f4ce984
                // split that booked frames decoded between rx_rst release and the lock rising into the old episode: with
                // the split at rx_rst release every episode of wd20 / NWD=6 is <= 6.206 ns, review-ll 2026-12-03)
                if (emax[i][j] - emin[i][j] > 6300.0) begin errs = errs + 1; $display("ERR lane %0d %s episode %0d: spread more than one gated cycle", i/2, i % 2 ? "A->B" : "B->A", j); end
            end
            // across locks, low-latency lane, one direction (UI = 1/10.3125 GHz = 96.97 ps, P = one USRCLK2 / gated
            // cycle = 64 UI = 6.206 ns, USRCLK = 32-bit internal word = P/2). The bench stamps /S/ on the sender's gated
            // TX edge and on the receiver's gated RX edge; the receiver's RX clock is recovered from the sender's TX, so
            // within a lock the two edge grids keep a fixed phase (any PPM) and every latency is L0 or L0 + P.
            //   TX, per relock: USRCLK2's phase against USRCLK (BUFG_GT CLR on ~pmaresetdone)        0 or P/2
            //   TX, per frame:  where the 1-in-33 TXSEQUENCE pause lands (sync gearbox sawtooth, 2 UI
            //                   per block, 0..62 UI) together with the RX gearbox's RXDATAVALID pause:
            //                   both grids are locked, so the sum is one gated cycle                   0 or P
            //   RX, per relock: the deserializer's 32-bit word boundary against the arriving blocks
            //                   (the slip position, whole UI, 0..31 UI) and the fabric RX USRCLK2's
            //                   half-cycle phase pick (0 or 32 UI): the RX gated grid can sit at any of
            //                   the 64 UI positions against the block, so the wait for the edge        0 .. P - 1 UI
            // worst case: P/2 + P + (P - 1 UI) = 2.5 P - 1 UI = 15.418 ns; limit = that + 0.5 ns = 15.918 ns.
            // (13 ns until 2026-12-03 was an observed value: main d87b5d7 measured 14.642 ns with NALL=12.)
            // The buffered lanes (0 / 3: elastic buffers, async gearbox) are not covered by this derivation; they
            // measure <= 8.15 ns in every run so far and are held to the same limit.
            if (hi - lo > 15918.0) begin errs = errs + 1; $display("ERR lane %0d %s: spread over locks more than 15.918 ns", i/2, i % 2 ? "A->B" : "B->A"); end
        end
        $display("TX gate: %0d USRCLK2 edges checked, %0d errors", gate_n, gate_err);
        $display("cut-through RX FIFO (B lane %0d): %0d words read, max fill %0d of 64, %0d errors", EV, ct_n, ct_max, ct_err);
        $display("user-clock CLR: %0d PMA resets after go, %0d with the PCS not in reset", clr_n, clr_err);
        $display("TX / RX fabric clock phase: %0d edges checked, %0d anti-phase", ph_n, ph_err);
        $display("PCS reset releases (low-latency lanes): %0d, %0d before the alignment or re-asserted within %0.0f us", rls_n, rls_err, RLS_MIN/1e6);
        errs = errs + gate_err + ct_err + clr_err + ph_err + rls_err;
        if (ph_n == 0) begin errs = errs + 1; $display("ERR: phase check saw nothing"); end
        if (M != 0 && rls_n == 0) begin errs = errs + 1; $display("ERR: reset release check saw nothing"); end
        if (gate_n == 0 || ct_n == 0) begin errs = errs + 1; $display("ERR: gate or FIFO check saw nothing"); end
        if (errs == 0) $display("PASS tb_gtll"); else $display("FAIL tb_gtll: %0d errors", errs);
        $finish;
    end
    initial begin #(64'd4_000_000_000); $display("FAIL tb_gtll: timeout"); $finish; end
endmodule
`default_nettype wire
