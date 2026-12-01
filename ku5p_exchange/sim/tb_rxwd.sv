// rx_lock_wd (GT RX lock recovery, qsfp10g.v): PHY reset requests while the PCS is in reset are ignored;
// each request outside it gives one RX datapath reset pulse of PULSE freerun cycles and counts a retry;
// a held block lock never triggers the backstop; with no lock and no requests (rxclk stopped) the backstop
// fires every BACKSTOP_MS, and also when rxclk stops with the lock level stuck at 1 (no heartbeat);
// lock-loss episodes count once per outage after a qualified lock (QUAL_US, 200 us here, 10 ms in the
// design), never during bring-up, and not again for lock blips of 2..100 us inside an outage (R3: a CX3
// laser coming up); the manual bit passes through; both Gray counts saturate at 255 (episodes on a
// second instance with a 3 us qualification); a lock drop without a reset request restarts the
// qualification when it is longer than the heartbeat gap limit (HB_GAP: 600 rxclk does, 200 does not).
`timescale 1ns/1ps
module tb_rxwd;
    reg fr = 0;   always #5 fr = ~fr;              // freerun 100 MHz
    reg rxc = 0;  reg rx_run = 1;  always #3.2 if (rx_run) rxc = ~rxc;
    reg rx_rst = 1, req = 0, lock = 0, manual = 0;
    wire dp;  wire [7:0] rg, eg;
    wire [7:0] eg2;
    rx_lock_wd #(.FR_HZ(100_000_000), .BACKSTOP_MS(1), .PULSE(16), .QUAL_US(3)) dut2 (.freerun(fr), .rxclk(rxc),
        .rx_rst(rx_rst), .reset_req(req), .block_lock(lock), .manual(manual), .rx_dp_reset(), .retries_gray(), .episodes_gray(eg2));
    rx_lock_wd #(.FR_HZ(100_000_000), .BACKSTOP_MS(1), .PULSE(16), .QUAL_US(200)) dut (.freerun(fr), .rxclk(rxc), .rx_rst(rx_rst),
        .reset_req(req), .block_lock(lock), .manual(manual), .rx_dp_reset(dp), .retries_gray(rg), .episodes_gray(eg));
    function [7:0] g2b(input [7:0] x); integer i; begin g2b[7] = x[7]; for (i = 6; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ x[i]; end endfunction
    integer err = 0, npulse = 0, w = 0, bad_w = 0;  reg was_manual = 0;
    always @(posedge fr) begin
        if (dp) begin w = w + 1; if (manual) was_manual = 1; end
        else if (w != 0) begin
            if (!was_manual) begin npulse = npulse + 1; if (w != 16) bad_w = bad_w + 1; end
            w = 0;  was_manual = 0;
        end
    end
    task phyreq; begin @(negedge rxc); req = 1; @(negedge rxc); req = 0; end endtask
    task chk(input integer got, input integer want, input string what);
        begin if (got != want) begin $display("FAIL %s: %0d, want %0d", what, got, want); err = err + 1; end
              else $display("ok   %s = %0d", what, got); end
    endtask
    integer i, p0;
    task blip(input integer us); begin lock = 1; #(us * 1000); lock = 0; phyreq; repeat (300) @(posedge rxc); end endtask
    initial begin
        // bring-up: requests during PCS reset are ignored; before the first lock they are raw resets only
        lock = 0;  repeat (50) @(posedge fr);
        repeat (3) begin phyreq; repeat (200) @(posedge rxc); end
        chk(npulse, 0, "pulses from requests during rx_rst");
        rx_rst = 0;
        for (i = 0; i < 5; i = i + 1) begin phyreq; repeat (300) @(posedge rxc); end
        chk(npulse, 5, "pulses from 5 PHY requests before the first lock");
        chk(g2b(rg), 5, "raw resets");
        chk(g2b(eg), 0, "episodes before the first lock");
        // a bring-up with lock blips (laser coming up) before the first qualified lock: still 0
        blip(2); blip(10); blip(50); blip(100);
        chk(g2b(eg), 0, "episodes after bring-up blips of 2..100 us");
        lock = 1;  p0 = npulse;  #3ms;
        chk(npulse - p0, 0, "pulses in 3 ms with block lock held");
        // an outage with 3 retries, a qualified relock (300 us), a second outage with 2 retries
        lock = 0;  for (i = 0; i < 3; i = i + 1) begin phyreq; repeat (300) @(posedge rxc); end
        lock = 1;  #300us;
        lock = 0;  for (i = 0; i < 2; i = i + 1) begin phyreq; repeat (300) @(posedge rxc); end
        chk(g2b(rg), 14, "raw resets after two outages");
        chk(g2b(eg), 2, "episodes after two outages");
        // one outage with lock blips of 2..100 us in it (each followed by a reset): no extra episode
        blip(2); blip(5); blip(10); blip(20); blip(50); blip(100); blip(3); blip(100);
        chk(g2b(eg), 2, "episodes after 8 lock blips of 2..100 us inside an outage");
        // HB_GAP: a lock drop without a reset request inside a lock period. 600 rxclk (3.8 us) is longer
        // than any heartbeat gap, so it restarts the qualification: 150 + 150 us of lock never qualify (200 us)
        // and the next outage adds no episode. 200 rxclk (1.3 us) is shorter than the gap limit: the 300 us
        // count as one lock period, it qualifies, and the next outage adds one.
        lock = 1;  #150us;  lock = 0;  repeat (600) @(posedge rxc);  lock = 1;  #150us;
        lock = 0;  phyreq;  repeat (300) @(posedge rxc);
        chk(g2b(eg), 2, "episodes after 150 + 150 us of lock split by a 600-cycle drop (no qualification)");
        lock = 1;  #150us;  lock = 0;  repeat (200) @(posedge rxc);  lock = 1;  #150us;
        lock = 0;  phyreq;  repeat (300) @(posedge rxc);
        chk(g2b(eg), 3, "episodes after 150 + 150 us of lock with a 200-cycle drop (qualified)");
        lock = 1;  #300us;
        lock = 0;  rx_run = 0;  p0 = npulse;  #3.5ms;
        chk(npulse - p0, 3, "backstop pulses in 3.5 ms without lock or rxclk");
        chk(g2b(eg), 4, "episodes after the backstop recovery (one episode)");
        rx_run = 1;  lock = 1;
        manual = 1;  repeat (100) @(posedge fr);
        chk(dp, 1, "manual reset passes through");
        manual = 0;  #300us;
        rx_run = 0;  p0 = npulse;  #2.5ms;                    // lock level frozen at 1, rxclk stopped
        chk(npulse - p0, 2, "backstop pulses in 2.5 ms with rxclk stopped while locked");
        chk(g2b(eg), 5, "episodes after the stopped-rxclk recovery");
        rx_run = 1;
        // saturation: 300 lock / loss cycles of ~10 us: episodes on dut2 (3 us qualification), raw on both;
        // dut (200 us) counts no episode for them
        for (i = 0; i < 300; i = i + 1) begin
            lock = 1;  repeat (1600) @(posedge rxc);  lock = 0;  phyreq;  repeat (60) @(posedge rxc);
        end
        repeat (20) @(posedge fr);
        chk(g2b(rg), 255, "raw resets saturate");
        chk(g2b(eg2), 255, "episodes saturate (3 us qualification)");
        chk(g2b(eg), 5, "episodes unchanged by 10 us locks (200 us qualification)");
        chk(bad_w, 0, "pulses not 16 cycles wide");
        if (!err) $display("PASS rxwd");
        $finish;
    end
endmodule
