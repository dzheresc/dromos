// rx_lock_wd (K7 GT RX lock recovery, eth10g.v), unit level, with the design's PULSE (150 us) and a
// 1 ms backstop: data_valid follows block lock; PHY reset requests while the PCS is in reset are
// ignored; each request outside it forces data_valid low for exactly PULSE freerun cycles and counts
// a retry; a held block lock never triggers the backstop; with no lock and rxclk stopped the backstop
// fires every BACKSTOP_MS, and also when rxclk stops with the lock level stuck at 1 (no heartbeat),
// then with data_valid forced low, and when the PCS is held in reset (lock there is no heartbeat);
// restarts count rising edges of gt_restart (a long high counts once, a high from configuration not at
// all); esc_req rises after ESC_MS (25 ms here) without a qualified lock (10 ms of lock with heartbeats,
// real time, above the 3 ms hold gate), whatever the number of firings in between, stays until esc_ack
// (which restarts the time), and a lock frozen at 1 without heartbeats is not qualified; it needs a
// possibly set DFE hold: data_valid 3 ms after the last gt_restart / soft_rx, cleared by soft_rx; and
// the time counts only while the hold is armed: a late first lock and a relock after an outage longer
// than ESC_MS past an escalation raise no request (PR #77 review); Gray counts step one bit at a time and saturate.
// rx_wd_esc (time-scaled: 1 ms = 100 cycles, holdoff 1000 cycles): a held request escalates once per
// holdoff, exactly HOLDOFF + 1 cycles apart, with a 100-cycle soft_reset_rx pulse and an ack to the
// requesting cage(s); per-cage counts, also for a request by both; saturating at 255.
`timescale 1ns/1ps
module tb_rxwd;
    reg fr = 0;   always #5 fr = ~fr;              // freerun 100 MHz
    reg rxc = 0;  reg rx_run = 1;  always #3.2 if (rx_run) rxc = ~rxc;
    reg rx_rst = 1, req = 0, lock = 0, gtr = 1;   // gt_restart high from configuration, as the wizard FSM's
    reg eack = 0, srx = 0;
    wire dv, ereq;  wire [7:0] rg, sg;
    rx_lock_wd #(.FR_HZ(100_000_000), .BACKSTOP_MS(1), .STABLE_MS(10), .ESC_MS(25)) dut (.freerun(fr), .rxclk(rxc), .rx_rst(rx_rst),
        .reset_req(req), .block_lock(lock), .gt_restart(gtr), .data_valid(dv), .retries_gray(rg),
        .restarts_gray(sg), .esc_req(ereq), .esc_ack(eack), .soft_rx(srx));
    reg  [1:0] ereq2 = 2'b00;  wire [1:0] eack2;  wire srst;  wire [7:0] ga, gb;
    rx_wd_esc #(.FR_HZ(100_000), .HOLDOFF_MS(10)) esc (.freerun(fr), .req(ereq2), .ack(eack2), .soft_reset_rx(srst),
        .esc_gray_a(ga), .esc_gray_b(gb));
    localparam integer PULSE = 15_000;             // the module default, used by eth10g.v
    function [7:0] g2b(input [7:0] x); integer i; begin g2b[7] = x[7]; for (i = 6; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ x[i]; end endfunction
    function integer popc(input [7:0] x); integer i; begin popc = 0; for (i = 0; i < 8; i = i + 1) popc = popc + x[i]; end endfunction
    // forced-low windows of data_valid, counted while mon (set only while lock is steady at 1)
    integer err = 0, npulse = 0, w = 0, bad_w = 0, gray_bad = 0;  reg mon = 0;
    reg [7:0] rg_d = 0, sg_d = 0, ga_d = 0, gb_d = 0;
    // rx_wd_esc: soft_reset_rx pulses, widths, spacing of their starts, acks
    integer np2 = 0, pw = 0, badpw = 0, cyc = 0, last_start = -1, mingap = 1 << 30, nack_a = 0, nack_b = 0;
    reg srst_d = 0;
    integer ecyc = 0, e0;                         // cycles with esc_req high
    always @(posedge fr) if (ereq) ecyc = ecyc + 1;
    always @(posedge fr) begin
        cyc = cyc + 1;
        if (srst) pw = pw + 1; else if (pw != 0) begin np2 = np2 + 1; if (pw != 100) badpw = badpw + 1; pw = 0; end
        if (srst && !srst_d) begin if (last_start >= 0 && cyc - last_start < mingap) mingap = cyc - last_start; last_start = cyc; end
        srst_d <= srst;
        if (eack2[0]) nack_a = nack_a + 1;
        if (eack2[1]) nack_b = nack_b + 1;
        if (ga != ga_d && popc(ga ^ ga_d) != 1) gray_bad = gray_bad + 1;
        if (gb != gb_d && popc(gb ^ gb_d) != 1) gray_bad = gray_bad + 1;
        ga_d <= ga;  gb_d <= gb;
    end
    always @(posedge fr) begin
        if (mon && !dv) w = w + 1;
        else if (w != 0) begin
            npulse = npulse + 1;  if (w != PULSE) begin bad_w = bad_w + 1; $display("     window %0d cycles", w); end
            w = 0;
        end
        if (rg != rg_d && popc(rg ^ rg_d) != 1) gray_bad = gray_bad + 1;
        if (sg != sg_d && popc(sg ^ sg_d) != 1) gray_bad = gray_bad + 1;
        rg_d <= rg;  sg_d <= sg;
    end
    task phyreq; begin @(negedge rxc); req = 1; @(negedge rxc); req = 0; end endtask
    task srx_pulse; begin @(posedge fr); srx <= 1; repeat (100) @(posedge fr); srx <= 0; repeat (3) @(posedge fr); end endtask
    task ack_pulse; begin @(posedge fr); eack <= 1; @(posedge fr); eack <= 0; repeat (3) @(posedge fr); end endtask
    // n PHY requests; the first one 5 cycles in, so a lock that just ended is no longer counted as stable
    task nreq(input integer n); integer k; begin repeat (5) @(posedge fr); for (k = 0; k < n; k = k + 1) begin phyreq; repeat (200) @(posedge rxc); end end endtask
    task restart(input integer cyc); begin @(posedge fr); gtr <= 1; repeat (cyc) @(posedge fr); gtr <= 0; repeat (3) @(posedge fr); end endtask
    task chk(input integer got, input integer want, input string what);
        begin if (got != want) begin $display("FAIL %s: %0d, want %0d", what, got, want); err = err + 1; end
              else $display("ok   %s = %0d", what, got); end
    endtask
    integer i, p0, r0;
    initial begin
        repeat (20) @(posedge fr);  gtr <= 0;
        chk(dv, 0, "data_valid without lock");
        lock = 1;  repeat (20) @(posedge fr);
        chk(dv, 1, "data_valid follows block lock");
        mon = 1;
        repeat (3) begin phyreq; repeat (200) @(posedge rxc); end
        chk(npulse, 0, "forced-low windows from requests during rx_rst");
        rx_rst = 0;
        for (i = 0; i < 5; i = i + 1) begin phyreq; repeat (PULSE * 2) @(posedge fr); end
        chk(npulse, 5, "forced-low windows from 5 PHY requests");
        chk(g2b(rg), 5, "retries");
        p0 = npulse;  #3ms;
        chk(npulse - p0, 0, "windows in 3 ms with block lock held");
        mon = 0;  lock = 0;  rx_run = 0;  r0 = g2b(rg);  #3.5ms;
        chk(g2b(rg) - r0, 3, "backstop firings in 3.5 ms without lock or rxclk");
        chk(dv, 0, "data_valid without lock (rxclk stopped)");
        rx_run = 1;  lock = 1;  repeat (PULSE + 20) @(posedge fr);
        chk(dv, 1, "data_valid back with lock");
        mon = 1;  rx_run = 0;  p0 = npulse;  r0 = g2b(rg);  #2.5ms;   // lock level frozen at 1, rxclk stopped
        chk(g2b(rg) - r0, 2, "backstop firings in 2.5 ms with rxclk stopped while locked");
        chk(npulse - p0, 2, "forced-low windows in 2.5 ms with rxclk stopped while locked");
        rx_run = 1;  repeat (PULSE + 20) @(posedge fr);
        rx_rst = 1;  r0 = g2b(rg);  #2.5ms;                    // lock 1, rxclk running, PCS held in reset
        chk(g2b(rg) - r0, 2, "backstop firings in 2.5 ms with lock but the PCS held in reset");
        rx_rst = 0;  repeat (PULSE + 20) @(posedge fr);
        chk(g2b(sg), 0, "restarts with gt_restart high only from configuration");
        restart(1);  restart(5);  restart(20000);
        chk(g2b(sg), 3, "restarts after 3 gt_restart pulses (1, 5, 20000 cycles)");
        chk(bad_w, 0, "forced-low windows not PULSE cycles");
        mon = 0;

        // escalation request (rx_lock_wd): first the DFE-hold gate
        srx_pulse;  lock = 0;  #30ms;
        chk(ereq, 0, "esc_req 30 ms without lock, no lock since soft_rx (hold not set)");
        srx_pulse;  lock = 1;  #2ms;  lock = 0;  #30ms;
        chk(ereq, 0, "esc_req 30 ms without lock, lock only 2 ms after soft_rx");
        srx_pulse;  lock = 1;  #2ms;  restart(1);  #2ms;  lock = 0;  #30ms;
        chk(ereq, 0, "esc_req 30 ms without lock, lock 4 ms after soft_rx but 2 ms after a restart");
        // late first lock: no lock for 30 ms (over ESC) since soft_rx; the hold arms 3 ms into the lock
        srx_pulse;  lock = 0;  #30ms;  e0 = ecyc;  lock = 1;  #15ms;
        chk(ecyc - e0, 0, "esc_req cycles in the 15 ms after a late first lock (30 ms without lock before)");
        // time without a qualified lock (armed from here on)
        lock = 0;  #24.5ms;
        chk(ereq, 0, "esc_req 24.5 ms after losing lock");
        #1ms;
        chk(ereq, 1, "esc_req 25.5 ms after losing lock");
        nreq(1);  chk(ereq, 1, "esc_req held until esc_ack");
        ack_pulse;
        chk(ereq, 0, "esc_req after esc_ack");
        #24.5ms;  chk(ereq, 0, "esc_req 24.5 ms after esc_ack, still no lock");
        #1ms;     chk(ereq, 1, "esc_req 25.5 ms after esc_ack, still no lock (hold not cleared)");
        // an escalation (ack, then soft_rx clears the hold), the outage goes on for 30 ms more, relock
        ack_pulse;  srx_pulse;  #30ms;  e0 = ecyc;  lock = 1;  #15ms;
        chk(ecyc - e0, 0, "esc_req cycles in the 15 ms after relock, outage 30 ms past the escalation");
        // the card's case: a far end that gives block lock between PHY reset requests (each restart drops
        // the lock for 50 us), 12 firings in 3 ms then a qualified lock; then 110 firings in 26 ms
        for (i = 0; i < 12; i = i + 1) begin nreq(1);  lock = 0;  #50us;  lock = 1;  #190us; end
        chk(ereq, 0, "esc_req after 12 firings in 3 ms (no qualified lock between)");
        #11ms;
        for (i = 0; i < 12; i = i + 1) begin nreq(1);  lock = 0;  #50us;  lock = 1;  #190us; end
        #11ms;
        chk(ereq, 0, "esc_req after a qualified lock, 12 more firings in 3 ms and 11 ms of lock");
        for (i = 0; i < 110; i = i + 1) begin nreq(1);  lock = 0;  #50us;  lock = 1;  #190us; end
        chk(ereq, 1, "esc_req after 110 firings in 26 ms (lock between, never qualified)");
        ack_pulse;  lock = 1;  #11ms;
        rx_run = 0;  #26ms;                                     // lock frozen at 1, no heartbeat
        chk(ereq, 1, "esc_req 26 ms with the lock level frozen at 1");
        rx_run = 1;  srx_pulse;
        chk(ereq, 0, "esc_req after soft_rx (hold cleared)");
        ack_pulse;  #3.2ms;  lock = 0;  #26ms;                  // lock from ~0 to 3.2 ms after soft_rx
        chk(ereq, 1, "esc_req 26 ms without lock, lock until 3.2 ms after soft_rx (gate errs early: 3 ms)");
        ack_pulse;  lock = 1;  #11ms;

        // rx_wd_esc
        ereq2 = 2'b01;  repeat (3500) @(posedge fr);  ereq2 = 2'b00;  repeat (200) @(posedge fr);
        chk(np2, 4, "escalations in 3500 cycles with A's request held (holdoff 1000)");
        chk(mingap, 1001, "cycles between escalation starts");
        chk(nack_a, 4, "acks to A");  chk(nack_b, 0, "acks to B");
        chk(g2b(ga), 4, "escalations counted for A");  chk(g2b(gb), 0, "escalations counted for B");
        repeat (1100) @(posedge fr);
        @(posedge fr);  ereq2 <= 2'b11;  @(posedge eack2[0]);  @(posedge fr);  ereq2 <= 2'b00;  repeat (200) @(posedge fr);
        chk(np2, 5, "escalations after a request by both");
        chk(nack_a * 10 + nack_b, 51, "acks to A and B (x10 + y)");
        chk(g2b(ga) * 10 + g2b(gb), 51, "escalations counted for A and B (x10 + y)");
        @(posedge fr);  ereq2 <= 2'b10;  @(posedge eack2[1]);  @(posedge fr);  ereq2 <= 2'b00;  repeat (200) @(posedge fr);
        chk(np2, 6, "escalations after B's request (waited for the holdoff)");
        chk(g2b(gb), 2, "escalations counted for B");
        chk(mingap, 1001, "cycles between escalation starts");
        ereq2 = 2'b01;  repeat (300 * 1001) @(posedge fr);  ereq2 = 2'b00;  repeat (200) @(posedge fr);
        chk(g2b(ga), 255, "escalations for A saturate");
        chk(badpw, 0, "soft_reset_rx pulses not 100 cycles");

        for (i = 0; i < 300; i = i + 1) begin phyreq; repeat (60) @(posedge rxc); end
        for (i = 0; i < 300; i = i + 1) restart(2);
        repeat (20) @(posedge fr);
        chk(g2b(rg), 255, "retries saturate");
        chk(g2b(sg), 255, "restarts saturate");
        chk(gray_bad, 0, "Gray steps changing more than one bit");
        if (!err) $display("PASS rxwd");
        $finish;
    end
endmodule
