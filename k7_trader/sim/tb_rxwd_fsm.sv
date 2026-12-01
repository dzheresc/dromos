// rx_lock_wd against the real 7-series GT wizard RX startup FSM (gtx10g_rx_startup_fsm.v, generated
// from ip/gtx10g/gtx10g.xci, with the parameters of gtx10g_init.v) and the real eth_phy_10g RX
// watchdog, on a behavioural model of one GTX channel + RX MMCM + RX gearbox / PCS clock (gt_ch below).
// Three channels:
//   ref: data_valid = block lock synchronised into clk (as before rx_lock_wd), eth_phy_10g's reset request unused
//   dut (cage A) and dutb (cage B): as eth10g.v now, data_valid from rx_lock_wd, both RX FSMs on one
//   soft_reset_rx from rx_wd_esc; time-scaled: backstop 1 ms (not 100), escalation after 40 ms
//   without a qualified lock (not 750), holdoff 20 ms (not 10 s); real time: the qualified lock (10 ms,
//   it must stay above the PHY watchdog's ~2.1 ms cadence), the 3 ms DFE-hold gate, the wizard's 3.6 ms
// ref and dut see the same far end; dutb's far end is absent for the first 45 ms (over the 40 ms escalation
// time: a late first lock, no escalation expected, PR #77 review) and clean after that.
// Scenarios: bring-up; 3 ms steady; a wedged RX (block lock toggling every 20 us with bad blocks, as
// with a wedged CDR / DFE: cleared only by GTRXRESET); a stopped RX PCS clock with block lock frozen at 1
// (RX MMCM lost lock: cleared only by an RX MMCM reset); signal loss for 2 ms. ref shows the wizard's
// gaps (it never recovers from the first two), dut recovers from all of them with one restart each,
// and none of them escalates. Then, as on the card with zlab's ens6d1 admin down: A's far end gives
// block lock but sends no control blocks, so eth_phy_10g asks for a reset every ~2.1 ms. 25 ms of it
// (11 or so firings; the 0.2 s bounce on the card, scaled) do not escalate. 100 ms of it (an outage
// that runs on for well over the escalation time after the escalation) escalate exactly once, 40-45 ms
// after it started (the first 2 ms still count as locked); that clears A's DFE AGC hold, which then
// stays clear (restarts every 2.1 ms never let it set); no further escalation, also not after the
// relock (PR #77 review: the hold arming 3 ms into the relock must not meet a saturated timer). Cage B only blips (one short RX restart for the escalation, no watchdog firing).
// Also: no FSM ever asserts QPLL_RESET / CPLL_RESET, and rx_lock_wd's restart counts equal the RX
// MMCM resets the TB saw.
`timescale 1ns/1ps
`default_nettype none

module gt_ch (
    input  wire clk,           // 100 MHz, the FSM's STABLE_CLOCK
    input  wire gtrxreset, input wire mmcm_reset,
    input  wire sig,           // far end present and clean
    input  wire junk,          // far end gives block lock but sends no control blocks (CX3 admin down)
    input  wire wedge_set,     // pulse: RX wedges (lock toggles, bad blocks) until the next GTRXRESET
    input  wire freeze_set,    // pulse: RX MMCM loses lock, PCS clock stops, until the next RX MMCM reset
    output reg  rxresetdone = 1'b0, output reg mmcm_lock = 1'b0, output reg recclk_stable = 1'b0,
    output wire pcs_clk, output wire pcs_rst, output reg block_lock = 1'b0, output wire reset_req
);
    // recovered clock stability: the init wrapper's CDR lock timer (WAIT_TIME_CDRLOCK = 100000 / 10.3125 / 10)
    integer cdr = 0;
    always @(posedge clk) begin
        if (gtrxreset) begin cdr <= 0; recclk_stable <= 1'b0; end
        else if (cdr == 969) recclk_stable <= 1'b1;
        else cdr <= cdr + 1;
    end
    // RX reset done 5 us after GTRXRESET falls; MMCM lock 20 us after its reset falls
    integer rd = 0, ml = 0;
    reg wedged = 1'b0, frozen = 1'b0;
    always @(posedge clk) begin
        if (gtrxreset) begin rd <= 0; rxresetdone <= 1'b0; end
        else if (rd == 500) rxresetdone <= 1'b1;
        else rd <= rd + 1;
        if (mmcm_reset) begin ml <= 0; mmcm_lock <= 1'b0; end
        else if (frozen) mmcm_lock <= 1'b0;
        else if (ml == 2000) mmcm_lock <= 1'b1;
        else ml <= ml + 1;
        if (gtrxreset) wedged <= 1'b0; else if (wedge_set) wedged <= 1'b1;
        if (mmcm_reset) frozen <= 1'b0; else if (freeze_set) frozen <= 1'b1;
    end
    // PCS clock: 156.25 MHz while the RX gearbox is out of reset (eth10g: BUFGCE on rx_valid). A freeze
    // stops it at once, before the PCS reset (from MMCM lock, one clk later) can be clocked in, so block
    // lock stays at its last value; on a normal reset the clock may still give the PCS reset an edge.
    reg c156 = 1'b0;  always #3.2 c156 = ~c156;
    wire run = mmcm_lock & rxresetdone;
    reg  run_q = 1'b0;  always @(negedge c156) run_q <= run & ~frozen;   // glitch-free gate
    assign pcs_clk = c156 & run_q & ~frozen;
    reg [2:0] rs = 3'b111;                                     // eth10g rst_sync
    always @(posedge pcs_clk or negedge run) if (!run) rs <= 3'b111; else rs <= {rs[1:0], 1'b0};
    assign pcs_rst = rs[2];
    // block lock (eth_phy_10g frame sync, behavioural): 64 good headers to lock; wedged: 20 us on / 20 us off
    integer good = 0, ph = 0;
    reg [1:0] hdr = 2'b01;  reg bad = 1'b0;
    always @(posedge pcs_clk) begin
        ph  <= (ph == 6249) ? 0 : ph + 1;                      // 40 us at 156.25 MHz
        bad <= 1'b0;  hdr <= 2'b01;                            // idles: control sync header
        if (pcs_rst || !sig) begin good <= 0; block_lock <= 1'b0; hdr <= 2'b00; end
        else if (wedged) begin block_lock <= (ph < 3125); bad <= 1'b1; hdr <= ph[0] ? 2'b10 : 2'b00; end
        else if (good == 64) begin block_lock <= 1'b1;  if (junk) hdr <= 2'b10; end
        else good <= good + 1;
    end
    eth_phy_10g_rx_watchdog #(.HDR_WIDTH(2), .COUNT_125US(125000/6.4)) u_phywd (
        .clk(pcs_clk), .rst(pcs_rst), .serdes_rx_hdr(hdr), .serdes_rx_reset_req(reset_req),
        .rx_bad_block(bad), .rx_sequence_error(1'b0), .rx_block_lock(block_lock), .rx_high_ber(1'b0),
        .rx_status());
endmodule

module rx_chan #(parameter WD = 1) (
    input wire clk, input wire soft_reset, input wire sig, input wire junk, input wire wedge_set, input wire freeze_set,
    output wire fsm_done, output wire block_lock, output wire pcs_clk, output wire gtrxreset, output wire mmcm_reset,
    output wire pll_reset, output wire [7:0] retries_gray, output wire [7:0] restarts_gray,
    output wire esc_req, input wire esc_ack, output wire agc_hold
);
    reg uclk = 1'b0;  always #1.5515 uclk = ~uclk;             // RXUSRCLK 322.27 MHz
    wire rxresetdone, mmcm_lock, recclk_stable, pcs_rst, reset_req, dv, qr, cr;
    gt_ch u_ch (.clk(clk), .gtrxreset(gtrxreset), .mmcm_reset(mmcm_reset), .sig(sig), .junk(junk), .wedge_set(wedge_set),
        .freeze_set(freeze_set), .rxresetdone(rxresetdone), .mmcm_lock(mmcm_lock), .recclk_stable(recclk_stable),
        .pcs_clk(pcs_clk), .pcs_rst(pcs_rst), .block_lock(block_lock), .reset_req(reset_req));
    if (WD) begin : wd
        rx_lock_wd #(.FR_HZ(100_000_000), .BACKSTOP_MS(1), .STABLE_MS(10), .ESC_MS(40)) u_wd (.freerun(clk), .rxclk(pcs_clk),
            .rx_rst(pcs_rst), .reset_req(reset_req), .block_lock(block_lock), .gt_restart(mmcm_reset), .data_valid(dv),
            .retries_gray(retries_gray), .restarts_gray(restarts_gray), .esc_req(esc_req), .esc_ack(esc_ack), .soft_rx(soft_reset));
    end else begin : nowd
        (* ASYNC_REG = "TRUE" *) reg [1:0] s = 2'b00;
        always @(posedge clk) s <= {s[0], block_lock};
        assign dv = s[1];
        assign retries_gray = 8'd0, restarts_gray = 8'd0, esc_req = 1'b0;
    end
    gtx10g_RX_STARTUP_FSM #(.EXAMPLE_SIMULATION(0), .EQ_MODE("DFE"), .STABLE_CLOCK_PERIOD(10),
        .RETRY_COUNTER_BITWIDTH(8), .TX_QPLL_USED("TRUE"), .RX_QPLL_USED("TRUE"), .PHASE_ALIGNMENT_MANUAL("FALSE")
    ) u_fsm (
        .STABLE_CLOCK(clk), .RXUSERCLK(uclk), .SOFT_RESET(soft_reset), .DONT_RESET_ON_DATA_ERROR(1'b0),
        .QPLLREFCLKLOST(1'b0), .CPLLREFCLKLOST(1'b0), .QPLLLOCK(1'b1), .CPLLLOCK(1'b1),
        .RXRESETDONE(rxresetdone), .MMCM_LOCK(mmcm_lock), .RECCLK_STABLE(recclk_stable),
        .RECCLK_MONITOR_RESTART(1'b0), .DATA_VALID(dv), .TXUSERRDY(1'b1),
        .GTRXRESET(gtrxreset), .MMCM_RESET(mmcm_reset), .QPLL_RESET(qr), .CPLL_RESET(cr),
        .RX_FSM_RESET_DONE(fsm_done), .RXUSERRDY(), .RUN_PHALIGNMENT(), .PHALIGNMENT_DONE(1'b1),
        .RESET_PHALIGNMENT(), .RXDFEAGCHOLD(agc_hold), .RXDFELFHOLD(), .RXLPMLFHOLD(), .RXLPMHFHOLD(), .RETRY_COUNTER());
    assign pll_reset = qr | cr;
endmodule

module tb_rxwd_fsm;
    reg clk = 1'b0;  always #5 clk = ~clk;
    reg soft_ref = 1'b1, soft_dut = 1'b1, sig = 1'b1, sigb = 1'b0, junk = 1'b0, wedge = 1'b0, freeze = 1'b0;
    wire done_r, done_d, done_b, bl_r, bl_d, bl_b, pc_r, pc_d, pc_b, gtr_r, gtr_d, gtr_b, mr_r, mr_d, mr_b;
    wire pr_r, pr_d, pr_b, agc_d, agc_b, eq_a, eq_b, esc_rst;
    wire [1:0] ack;
    wire [7:0] rg, sg, rgb, sgb, ea, eb, u0, u1;
    rx_chan #(.WD(0)) ref_ch (.clk(clk), .soft_reset(soft_ref), .sig(sig), .junk(junk), .wedge_set(wedge), .freeze_set(freeze),
        .fsm_done(done_r), .block_lock(bl_r), .pcs_clk(pc_r), .gtrxreset(gtr_r), .mmcm_reset(mr_r), .pll_reset(pr_r),
        .retries_gray(u0), .restarts_gray(u1), .esc_req(), .esc_ack(1'b0), .agc_hold());
    rx_chan #(.WD(1)) dut_ch (.clk(clk), .soft_reset(soft_dut | esc_rst), .sig(sig), .junk(junk), .wedge_set(wedge), .freeze_set(freeze),
        .fsm_done(done_d), .block_lock(bl_d), .pcs_clk(pc_d), .gtrxreset(gtr_d), .mmcm_reset(mr_d), .pll_reset(pr_d),
        .retries_gray(rg), .restarts_gray(sg), .esc_req(eq_a), .esc_ack(ack[0]), .agc_hold(agc_d));
    rx_chan #(.WD(1)) dutb_ch (.clk(clk), .soft_reset(soft_dut | esc_rst), .sig(sigb), .junk(1'b0), .wedge_set(1'b0), .freeze_set(1'b0),
        .fsm_done(done_b), .block_lock(bl_b), .pcs_clk(pc_b), .gtrxreset(gtr_b), .mmcm_reset(mr_b), .pll_reset(pr_b),
        .retries_gray(rgb), .restarts_gray(sgb), .esc_req(eq_b), .esc_ack(ack[1]), .agc_hold(agc_b));
    rx_wd_esc #(.FR_HZ(100_000_000), .HOLDOFF_MS(20)) u_esc (.freerun(clk), .req({eq_b, eq_a}), .ack(ack),
        .soft_reset_rx(esc_rst), .esc_gray_a(ea), .esc_gray_b(eb));
    function [7:0] g2b(input [7:0] x); integer i; begin g2b[7] = x[7]; for (i = 6; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ x[i]; end endfunction

    // RX restarts per channel = rising edges of GTRXRESET; MMCM resets likewise; PLL resets ever;
    // escalation pulses and their spacing; cage B's longest stretch without block lock
    integer rs_r = 0, rs_d = 0, rs_b = 0, mm_d = 0, mm_b = 0, pll = 0, nesc = 0, esc_gap = 0, b_run = 0, b_max = 0;
    time    esc_t = 0;
    reg gtr_r_q = 1'b0, gtr_d_q = 1'b0, gtr_b_q = 1'b0, mr_d_q = 1'b1, mr_b_q = 1'b1, esc_q = 1'b0, mon_b = 1'b0;
    always @(posedge clk) begin
        gtr_r_q <= gtr_r;  gtr_d_q <= gtr_d;  gtr_b_q <= gtr_b;  mr_d_q <= mr_d;  mr_b_q <= mr_b;  esc_q <= esc_rst;
        if (gtr_r && !gtr_r_q) rs_r = rs_r + 1;
        if (gtr_d && !gtr_d_q) rs_d = rs_d + 1;
        if (gtr_b && !gtr_b_q) rs_b = rs_b + 1;
        if (mr_d && !mr_d_q) mm_d = mm_d + 1;
        if (mr_b && !mr_b_q) mm_b = mm_b + 1;
        if (pr_r || pr_d || pr_b) pll = pll + 1;
        if (esc_rst && !esc_q) begin
            if (nesc != 0 && (esc_gap == 0 || $time - esc_t < esc_gap)) esc_gap = $time - esc_t;
            nesc = nesc + 1;  esc_t = $time;
        end
        if (mon_b && !bl_b) begin b_run = b_run + 1;  if (b_run > b_max) b_max = b_run; end else b_run = 0;
    end
    // PCS clock edges per channel in a window (a stopped clock = no edges)
    integer pe_r = 0, pe_d = 0, pe_b = 0;
    always @(posedge pc_r) pe_r = pe_r + 1;
    always @(posedge pc_d) pe_d = pe_d + 1;
    always @(posedge pc_b) pe_b = pe_b + 1;
    // healthy: FSM done, block lock, PCS clock running (edges in the last 10 us)
    reg hb_ok;
    task health(output reg hr, output reg hd);
        integer a, b, c; begin a = pe_r; b = pe_d; c = pe_b; #10us;
            hr = done_r && bl_r && pe_r - a > 1000; hd = done_d && bl_d && pe_d - b > 1000; hb_ok = done_b && bl_b && pe_b - c > 1000; end
    endtask

    integer err = 0;
    task chk(input integer got, input integer want, input string what);
        begin if (got != want) begin $display("FAIL %s: %0d, want %0d", what, got, want); err = err + 1; end
              else $display("ok   %s = %0d", what, got); end
    endtask
    task chk_ge(input integer got, input integer lo, input string what);
        begin if (got < lo) begin $display("FAIL %s: %0d, want >= %0d", what, got, lo); err = err + 1; end
              else $display("ok   %s = %0d (>= %0d)", what, got, lo); end
    endtask
    task chk_le(input integer got, input integer hi, input string what);
        begin if (got > hi) begin $display("FAIL %s: %0d, want <= %0d", what, got, hi); err = err + 1; end
              else $display("ok   %s = %0d (<= %0d)", what, got, hi); end
    endtask
    task do_wedge;  begin @(negedge clk); wedge = 1'b1;  @(negedge clk); wedge = 1'b0;  end endtask
    task do_freeze; begin @(negedge clk); freeze = 1'b1; @(negedge clk); freeze = 1'b0; end endtask
    // put ref back into a clean state (its own wedge / freeze outlive anything it does)
    task reset_ref; begin @(posedge clk); soft_ref = 1'b1; repeat (100) @(posedge clk); soft_ref = 1'b0; end endtask

    reg hr, hd;
    integer r0, d0, b0, w0, f0;
    time    t_j;
    initial begin
        repeat (100) @(posedge clk);  soft_ref = 1'b0;  soft_dut = 1'b0;
        #1ms;  health(hr, hd);
        chk(hr, 1, "ref up after bring-up");      chk(hd, 1, "dut up after bring-up");  chk(hb_ok, 0, "dutb down (no far end yet)");
        chk(rs_r, 1, "ref RX restarts at bring-up");  chk(rs_d, 1, "dut RX restarts at bring-up");
        chk(g2b(rg), 0, "dut watchdog retries at bring-up");

        r0 = rs_r;  d0 = rs_d;  #3ms;  health(hr, hd);
        chk(rs_r - r0, 0, "ref restarts in 3 ms steady");  chk(rs_d - d0, 0, "dut restarts in 3 ms steady");
        chk(hd, 1, "dut up after 3 ms steady");  chk(g2b(rg), 0, "dut watchdog retries after 3 ms steady");

        // wedged RX: block lock toggles every 20 us with bad blocks (the wizard's 100 us timer never expires)
        r0 = rs_r;  d0 = rs_d;  w0 = g2b(rg);  do_wedge;  #6ms;  health(hr, hd);
        chk(rs_r - r0, 0, "ref restarts in 6 ms wedged (wizard gap)");  chk(hr, 0, "ref up after 6 ms wedged");
        chk(rs_d - d0, 1, "dut restarts in 6 ms wedged");              chk(hd, 1, "dut up after 6 ms wedged");
        chk(g2b(rg) - w0, 1, "dut watchdog retries for the wedge (PHY reset request)");
        reset_ref;  #1ms;  health(hr, hd);  chk(hr, 1, "ref up after its soft reset");

        // RX MMCM loses lock: PCS clock stops with block lock frozen at 1
        r0 = rs_r;  d0 = rs_d;  w0 = g2b(rg);  do_freeze;  #3ms;  health(hr, hd);
        chk(rs_r - r0, 0, "ref restarts in 3 ms frozen (wizard gap)");  chk(hr, 0, "ref up after 3 ms frozen");
        chk(done_r && bl_r, 1, "ref FSM done and block lock (frozen) while its PCS clock is stopped");
        chk(rs_d - d0, 1, "dut restarts in 3 ms frozen");              chk(hd, 1, "dut up after 3 ms frozen");
        chk(g2b(rg) - w0, 1, "dut watchdog retries for the frozen clock (backstop)");
        reset_ref;  #1ms;  health(hr, hd);  chk(hr, 1, "ref up after its soft reset");

        // far end gone for 2 ms: the wizard's own 100 us retries in both, both come back
        r0 = rs_r;  d0 = rs_d;  @(posedge clk);  sig = 1'b0;  #2ms;  sig = 1'b1;  #1ms;  health(hr, hd);
        chk_ge(rs_r - r0, 5, "ref restarts in 2 ms without signal");  chk_ge(rs_d - d0, 5, "dut restarts in 2 ms without signal");
        chk(hr, 1, "ref up after the signal returns");  chk(hd, 1, "dut up after the signal returns");

        // late first lock on B: its far end appears at 45 ms (no lock since configuration, over 40 ms)
        chk(nesc, 0, "escalations so far (wedge, freeze, 2 ms loss: none)");
        if ($time < 45_000_000) #(45_000_000 - $time);           // (a wait() on $time never wakes up)
        sigb = 1'b1;  #15ms;  health(hr, hd);
        chk(hb_ok, 1, "dutb up 15 ms after its far end appeared");
        chk(nesc, 0, "escalations after B's late first lock");

        // escalation: A's far end gives lock but no control blocks (B keeps a clean link)
        #12ms;  health(hr, hd);                                  // a qualified lock (10 ms) first
        chk(hd && hb_ok, 1, "dut and dutb up before the junk stream");
        chk(nesc, 0, "escalations so far");
        chk(agc_d, 1, "dut DFE AGC hold set (over 3.6 ms locked)");
        b0 = rs_b;  w0 = g2b(rgb);  f0 = g2b(rg);  mon_b = 1'b1;
        @(posedge clk);  junk = 1'b1;  #25ms;  junk = 1'b0;     // the 0.2 s bounce, scaled
        chk_ge(g2b(rg) - f0, 9, "dut watchdog firings in 25 ms of the junk stream (PHY requests, ~2.1 ms apart)");
        chk_le(g2b(rg) - f0, 13, "dut watchdog firings in 25 ms of the junk stream (PHY requests, ~2.1 ms apart)");
        chk(nesc, 0, "escalations after 25 ms of it (40 ms without a qualified lock needed)");
        chk(agc_d, 1, "dut DFE AGC hold still set (per-cage restarts keep it)");
        #15ms;  health(hr, hd);
        chk(hd, 1, "dut up 15 ms after the junk stream ended (qualified lock again)");
        f0 = g2b(rg);  @(posedge clk);  t_j = $time;  junk = 1'b1;  #100ms;  junk = 1'b0;  // a long outage, scaled
        chk(nesc, 1, "escalations in 100 ms of the junk stream");
        chk_ge(esc_t - t_j, 40_000_000, "ns from the start of the junk stream to the escalation");
        chk_le(esc_t - t_j, 45_000_000, "ns from the start of the junk stream to the escalation");
        chk_ge(g2b(rg) - f0, 40, "dut watchdog firings in the 100 ms");
        chk(agc_d, 0, "dut DFE AGC hold cleared by the escalation and not set again");
        chk(g2b(ea), 1, "escalations counted for A");  chk(g2b(eb), 0, "escalations counted for B");
        chk(rs_b - b0, 1, "dutb RX restarts during A's junk streams (one, for the escalation)");
        chk_le(b_max, 20_000, "dutb longest stretch without block lock (clk cycles, 200 us)");
        chk(g2b(rgb) - w0, 0, "dutb watchdog retries during A's junk streams");
        #5ms;  health(hr, hd);
        chk(hd, 1, "dut up after the junk stream ended");  chk(hb_ok, 1, "dutb up at the end");
        #25ms;
        chk(nesc, 1, "escalations 30 ms after the junk stream ended (no more, also not 3 ms into the relock)");
        mon_b = 1'b0;

        chk(pll, 0, "cycles with QPLL_RESET / CPLL_RESET from any RX FSM");
        chk(g2b(sg), mm_d > 255 ? 255 : mm_d, "dut restart count vs RX MMCM resets seen (saturating)");
        chk(rs_d, mm_d, "dut GTRXRESETs vs RX MMCM resets");
        chk(g2b(sgb), mm_b > 255 ? 255 : mm_b, "dutb restart count vs RX MMCM resets seen (saturating)");
        if (!err) $display("PASS rxwd_fsm");
        $finish;
    end
endmodule
`default_nettype wire
