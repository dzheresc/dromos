`timescale 1ps/1fs
// ex_rxcdc under random lane RX resets (any length, any phase) with back-to-back frames (review-dromos's
// bench, PR #6): the read side must never see a beat that is not s_first unless it continues the frame of
// the previous beat (no headless frame, no frame glued to another, no hole in a frame).
// +PPM= lane clock offset (default 200), +NRST= resets (default 3000), +SEED=, +STALL: the core clock also
// stops for 0..400 cycles at random times, so the FIFO fills (a full FIFO must not drop a mid-frame beat).
// Reset shapes (review-ll, tx-ex-gtllm), picked per reset unless +PLAIN: plain pulses (as before); a double
// pulse (released for 2..3 lane cycles, then asserted again: what the low-latency GT lanes did at 34107f5 when
// the wizard's buffer-bypass done stayed 1 across a reset); and the lane RX clock stopping while the reset is
// high (the low-latency lanes' BUFG_GT is cleared through a PMA reset), restarting with the reset still high.
// +RAW (review-am, #22): a non-MAC-like source that ignores the lane reset and keeps sending its frames' beats
// through it and after it, so frames are cut mid-way and their tails arrive after the release: only the
// whole-frame gate's decision keeps those tails out (MUT_RXQ_NOGATE must FAIL this).
module tb_rr;
    int PPM = 200, SEED = 1, NRST = 3000, MAXLEN = 40, STALL = 0, PLAIN = 0, RAW = 0;
    int ndbl = 0, nstop = 0;  string rtag;
    real hp_c = 3200.0, hp_r = 3200.0;
    reg clk_r = 0, rclk_r = 0, cen = 1, ren = 1;
    initial begin
        void'($value$plusargs("PPM=%d", PPM));  void'($value$plusargs("NRST=%d", NRST));
        void'($value$plusargs("SEED=%d", SEED));  STALL = $test$plusargs("STALL");  PLAIN = $test$plusargs("PLAIN");  RAW = $test$plusargs("RAW");
        hp_r = 3200.0 * (1.0 - PPM * 1.0e-6);
    end
    always #(hp_c) clk_r = ~clk_r;  always #(hp_r) rclk_r = ~rclk_r;
    wire rclk = rclk_r & ren;        // lane RX clock, stopped while ren = 0 (ren changes while rclk_r is low)
    wire clk = clk_r & cen;          // core clock, stopped while cen = 0 (cen changes while clk_r is low)
    always @(negedge clk_r) if (STALL) begin : st
        int n;
        if (cen && $urandom_range(0, 299) == 0) cen <= 0;
        else if (!cen && $urandom_range(0, 99) == 0) cen <= 1;
    end
    reg wrst = 1; reg beat = 0, last = 0, first = 0; reg [63:0] d = 0;
    wire sv, sl, su, sf; wire [63:0] sd, sts; wire [7:0] sk;
    ex_rxcdc u (.wr_clk(rclk), .wr_rst(wrst), .r_beat(beat), .r_tlast(last), .r_tuser(1'b0), .r_tfirst(first), .r_tdata(d),
        .r_tkeep(8'hFF), .r_ts(64'd0), .rd_clk(clk), .s_valid(sv), .s_data(sd), .s_keep(sk), .s_last(sl), .s_user(su), .s_first(sf), .s_ts(sts));
    // write side: a MAC-like source, reset with the lane (frame dropped, next beat is a first)
    int fno = 0, bi = 0, flen = 0, gap = 3; bit inf = 0;
    always @(posedge rclk) begin
        beat <= 0; last <= 0; first <= 0;
        if (wrst && !RAW) begin inf = 0; gap = $urandom_range(0, 30); end
        else if (!inf) begin
            if (gap > 0) gap--; else begin inf = 1; fno++; bi = 0; flen = $urandom_range(0, 3) == 0 ? $urandom_range(1, 6) : $urandom_range(8, 60); end
        end
        if ((!wrst || RAW) && inf) begin
            beat <= 1; first <= bi == 0; last <= bi == flen - 1; d <= {32'(fno), 16'(flen), 16'(bi)};
            bi++; if (bi == flen) begin inf = 0; gap = $urandom_range(0, 4) == 0 ? $urandom_range(3, 40) : $urandom_range(1, 3); end
        end
    end
    // read side
    int nerr = 0, nfr = 0, nopen = 0, nhead = 0; bit rin = 0; int rf = 0, rb = 0, rl = 0;
    always @(posedge clk) if (sv) begin
        if (sf) begin
            if (sd[15:0] != 0) begin nerr++; if (nerr < 6) $display("FAIL s_first on beat %0d of frame %0d", sd[15:0], sd[63:32]); end
            if (rin) nopen++;       // previous frame abandoned (cut by a reset): fine
        end else if (!rin || sd[63:32] != rf || sd[15:0] != rb + 1) begin
            nerr++; nhead++; if (nerr < 6) $display("FAIL headless / glued beat: frame %0d beat %0d after frame %0d beat %0d (in frame %0d) t=%0t", sd[63:32], sd[15:0], rf, rb, rin, $time);
        end
        rf = sd[63:32]; rb = sd[15:0]; rin = ~sl;
        if (sl) begin nfr++; if (sd[15:0] != sd[31:16] - 1) begin nerr++; if (nerr < 6) $display("FAIL s_last on beat %0d of %0d", sd[15:0], sd[31:16]); end end
    end
    initial begin
        #1; begin process p = process::self(); p.srandom(SEED); end
        repeat (30) @(posedge rclk); wrst <= 0;
        for (int k = 0; k < NRST; k++) begin
            repeat ($urandom_range(0, 3) == 0 ? $urandom_range(1, 12) : $urandom_range(40, 400)) @(posedge rclk);
            case (PLAIN ? 0 : $urandom_range(0, 3))
              1: begin   // double pulse: release for 2..3 cycles, assert again
                wrst <= 1; repeat ($urandom_range(1, MAXLEN)) @(posedge rclk); wrst <= 0;
                repeat ($urandom_range(2, 3)) @(posedge rclk);
                wrst <= 1; repeat ($urandom_range(0, 2) == 0 ? $urandom_range(1, 3) : $urandom_range(1, MAXLEN)) @(posedge rclk); wrst <= 0;
                ndbl++;
              end
              2: begin   // the lane clock stops with the reset high, restarts with it still high
                wrst <= 1; repeat ($urandom_range(0, 3)) @(posedge rclk_r);
                @(negedge rclk_r) ren <= 0; repeat ($urandom_range(1, 300)) @(posedge rclk_r);
                @(negedge rclk_r) ren <= 1;
                repeat ($urandom_range(1, MAXLEN)) @(posedge rclk); wrst <= 0;
                nstop++;
              end
              default: begin
                wrst <= 1; repeat ($urandom_range(0, 2) == 0 ? $urandom_range(1, 3) : $urandom_range(1, MAXLEN)) @(posedge rclk); wrst <= 0;
              end
            endcase
        end
        repeat (2000) @(posedge rclk);
        rtag = RAW ? "raw source, " : "";
        $display("%s rr: %sstall %0d ppm %0d seed %0d: %0d resets (%0d double, %0d with the lane clock stopped), %0d frames sent, %0d whole frames out, %0d abandoned at a first, %0d headless/glued, errors %0d",
                 nerr == 0 ? "PASS" : "FAIL", rtag, STALL, PPM, SEED, NRST, ndbl, nstop, fno, nfr, nopen, nhead, nerr);
        $finish;
    end
endmodule
