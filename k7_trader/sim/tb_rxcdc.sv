// tr_rxcdc (k7_trader RX crossing) directed + random bench.
// Clocks: rx_clk and tx_clk at 6.206 ns +- PPM, each gated 1 edge in 33 (the gearboxes' BUFGCE), random phase.
// Source: MAC-like frames (back to back, 1..24 beats, some bad on the last beat); beat data = {id, beat index, tag}.
// Phase 1 (quiet): no resets. Every frame must come out whole, in order, with its verdict; latency first beat
//   written -> first beat out, against the axis_async_fifo 512 that trader_port had before (same stream).
// Phase 2 (chaos): wr_rst asserted asynchronously at random points, half of them mid-frame by construction (at
//   least 10 per run), sometimes with rx_clk stopped for a while (GT reset), released at an rx_clk edge >= 3 edges
//   after it runs again (as rst_sync); rd_rst pulses (the consumer, as tr_shell, is reset one cycle
//   longer); tx_clk stalls of 70..150 cycles without reset (the FIFO fills: the whole-frame gate), half of them with
//   the source then idle for ~100 cycles (a frame cut by the full FIFO is the last one: the empty timeout closes it).
// Consumer checks on the output (what tr_rx / the responder's frame FIFO need):
//   - every frame starts with beat 0 of a frame (no headless frame), its beats are that frame's, consecutive;
//   - a frame ending good (user 0) is a complete good source frame, ids increasing;
//   - a frame open at a wr_rst assertion is closed (bad) within 3 core cycles; an open frame never waits > TMO+3
//     empty core cycles for its next beat.
//   - in phase 1: every frame delivered, good ones good, bad ones bad.
`timescale 1ps / 1ps
`default_nettype none
module tb_rxcdc;
    parameter int SEED = 1, PPM = 150, NQ = 3000, NC = 20000, RDREG = 0;
    localparam real P = 6206.0;
    localparam real PR = P * (1.0 + PPM * 1e-6), PT = P;
    int unsigned seed = SEED;
    function automatic int unsigned rnd(int unsigned n); rnd = $urandom(seed) % n; seed = seed * 1103515245 + 12345; endfunction

    reg rclk = 0, tclk = 0;
    reg rstop = 0, tstop = 0;
    initial begin automatic int c = 0; #1777; forever begin
        if (rstop) begin #(PR/2); end
        else if (c % 33 == 32) begin #(PR); c++; end
        else begin rclk = 1; #(PR/2); rclk = 0; #(PR/2); c++; end
    end end
    initial begin automatic int c = 5; forever begin
        if (tstop) begin #(PT/2); end
        else if (c % 33 == 32) begin #(PT); c++; end
        else begin tclk = 1; #(PT/2); tclk = 0; #(PT/2); c++; end
    end end

    reg wrst = 1, rrst = 1;
    reg sv = 0, sl = 0, su = 0; reg [63:0] sd = 0; reg [7:0] sk = 0;
    wire mv, ml, mu; wire [63:0] md; wire [7:0] mk;
    tr_rxcdc #(.RD_REG(RDREG)) u_dut (.wr_clk(rclk), .wr_rst(wrst), .s_valid(sv), .s_last(sl), .s_user(su), .s_data(sd), .s_keep(sk),
        .rd_clk(tclk), .rd_rst(rrst), .m_valid(mv), .m_data(md), .m_keep(mk), .m_last(ml), .m_user(mu));
    wire av, al;
    axis_async_fifo #(.DEPTH(512), .DATA_WIDTH(64), .KEEP_ENABLE(1), .KEEP_WIDTH(8), .LAST_ENABLE(1),
        .USER_ENABLE(1), .USER_WIDTH(1), .FRAME_FIFO(0)) u_old (
        .s_clk(rclk), .s_rst(wrst), .s_axis_tdata(sd), .s_axis_tkeep(sk), .s_axis_tvalid(sv), .s_axis_tready(),
        .s_axis_tlast(sl), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(su),
        .m_clk(tclk), .m_rst(rrst), .m_axis_tdata(), .m_axis_tkeep(), .m_axis_tvalid(av), .m_axis_tready(1'b1),
        .m_axis_tlast(al), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(), .s_status_bad_frame(),
        .s_status_good_frame(), .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame());

    integer err = 0;
    task automatic fail(input string m); begin if (err < 20) $display("FAIL %s (t %0t)", m, $time); err++; end endtask

    // ---------------- source (rx_clk) ----------------
    int nbeats [int]; bit fbad [int]; bit fcomplete [int]; real t_first [int];
    int id = 0, bi = 0, nb = 0, gap = 0, phase = 0, nsent = 0;
    bit infr = 0, pause_src = 0;
    int nwr_mid = 0;
    function automatic [63:0] word(int i, int b); word = {i[31:0], b[15:0], 16'hA5C3 ^ i[15:0]}; endfunction
    always @(posedge rclk or posedge wrst) begin
        if (wrst) begin
            sv <= 0;  if (infr) begin fcomplete[id] = 0; infr = 0; id++; end  bi = 0;  gap = 3;
        end else begin
            if (infr) begin
                if (bi == 0) t_first[id] = $realtime;
                if (bi == nb - 1) begin infr = 0; fcomplete[id] = 1; id++; nsent++; gap = 1 + ((rnd(4) == 0) ? rnd(12) : 0); end
                bi++;
            end
            if (!infr && gap > 0) begin gap--; sv <= 0; end
            else if (!infr && !pause_src && ((phase == 1 && id < NQ) || (phase == 2 && nsent < NQ + NC))) begin
                infr = 1; bi = 0; nb = 1 + rnd(24); nbeats[id] = nb; fbad[id] = (rnd(8) == 0); fcomplete[id] = 0;
            end else if (!infr) sv <= 0;
            if (infr) begin
                sv <= 1; sd <= word(id, bi); sl <= (bi == nb - 1); su <= (bi == nb - 1) & fbad[id];
                sk <= (bi == nb - 1) ? 8'hFF >> rnd(8) : 8'hFF;
            end
        end
    end

    // ---------------- consumer (tx_clk), reset one cycle longer than rd_rst (as tr_shell) ----------------
    reg rrst_d = 1; always @(posedge tclk) rrst_d <= rrst;
    wire crst = rrst | rrst_d;
    bit cin = 0; int maxempt = 0; int cid = -1, cb = 0, lastgood = -1, empt = 0, nout = 0, nbad = 0, ngood = 0;
    bit got_good [int]; bit got_bad [int];
    real lat_new [$], lat_old [$];
    always @(posedge tclk) begin
        if (crst) begin cin = 0; empt = 0; end
        else if (mv) begin
            automatic int i = md[63:32], b = md[31:16];
            empt = 0;
            if (!cin) begin
                if (b != 0 || !nbeats.exists(i)) fail($sformatf("headless frame: first beat id %0d beat %0d", i, b));
                else begin cin = 1; cid = i; cb = 0; if (phase == 1) lat_new.push_back($realtime - t_first[i]); end
            end else if (!(ml && mu && (i != cid || b != cb))) begin
                if (i != cid || b != cb) fail($sformatf("frame %0d beat %0d: got id %0d beat %0d", cid, cb, i, b));
            end
            if (cin) begin
                if (ml) begin
                    cin = 0; nout++;
                    if (!mu) begin
                        if (i != cid || b != cb || !fcomplete[cid] || cb != nbeats[cid] - 1 || fbad[cid])
                            fail($sformatf("good end on id %0d beat %0d (frame %0d of %0d beats, bad %0d complete %0d)", i, b, cid, nbeats[cid], fbad[cid], fcomplete[cid]));
                        if (cid <= lastgood) fail($sformatf("good frame %0d after %0d", cid, lastgood));
                        lastgood = cid; got_good[cid] = 1; ngood++;
                    end else begin got_bad[cid] = 1; nbad++; end
                end
                cb++;
            end
        end else if (cin) begin
            empt++;
            if (phase == 1 && empt > maxempt) maxempt = empt;
            if (empt > 8 + 3 + RDREG) fail($sformatf("frame %0d open, %0d empty cycles", cid, empt));
        end
    end
    // a frame open at a wr_rst assertion is closed within 3 core cycles
    int since_wrst = -1;
    always @(posedge tclk) begin
        if (wrst && since_wrst < 0) since_wrst = 0; else if (since_wrst >= 0) since_wrst++;
        if (!wrst) since_wrst = -1;
        if (since_wrst > 3 + RDREG && cin && !crst) begin fail($sformatf("frame %0d still open %0d core cycles into wr_rst", cid, since_wrst)); cin = 0; end
    end
    // old FIFO latency (phase 1)
    bit ain = 0; int aid = 0;
    always @(posedge tclk) if (!rrst && av && phase == 1) begin
        if (!ain) begin lat_old.push_back($realtime); end
        ain = ~al;
    end

    function automatic void stats(string w, ref real a [$]);
        real mn = 1e12, mx = 0, s = 0;
        foreach (a[k]) begin s += a[k]; if (a[k] < mn) mn = a[k]; if (a[k] > mx) mx = a[k]; end
        $display("LAT %s: %0d frames, mean %0.3f ns (%0.2f cycles), min %0.3f max %0.3f", w, a.size(), s/a.size()/1e3, s/a.size()/P, mn/1e3, mx/1e3);
    endfunction

    initial begin
        automatic int nwr = 0, nrd = 0, nst = 0;
        nwr_mid = 0;
        #200_000; @(posedge rclk) wrst <= 0; @(posedge tclk) rrst <= 0;
        repeat (50) @(posedge tclk);
        phase = 1;
        wait (id >= NQ); repeat (200) @(posedge tclk);
        // phase 1 checks
        for (int i = 0; i < NQ; i++) begin
            if (fbad[i] && !got_bad.exists(i)) fail($sformatf("quiet: bad frame %0d not delivered as bad", i));
            if (!fbad[i] && !got_good.exists(i)) fail($sformatf("quiet: good frame %0d lost", i));
        end
        stats("new (tr_rxcdc)    first beat written -> out", lat_new);
        $display("EMPTY quiet phase: at most %0d empty core cycles inside a frame (the timeout closes a frame at 8)", maxempt);
        begin automatic real s = 0; automatic int n = 0; foreach (lat_old[k]) if (k < NQ) begin s += lat_old[k] - t_first[k]; n++; end
              $display("LAT old (axis_async_fifo 512) first beat written -> out: %0d frames, mean %0.3f ns (%0.2f cycles)", n, s/n/1e3, s/n/P); end
        // phase 2
        phase = 2;
        fork
            begin
                while (nsent < NQ + NC) begin
                    repeat (200 + rnd(3000)) @(posedge tclk);
                    case (rnd(3))
                        0: begin                                   // wr_rst, asserted asynchronously
                            // half of them exactly mid-frame: at a random beat of the frame being sent
                            if (rnd(2)) begin
                                automatic int k = 1 + rnd(6);
                                wait (infr && bi >= 1);
                                repeat (k) @(posedge rclk);
                                #(rnd(6000));
                            end else #(rnd(6000));
                            if (infr) nwr_mid++;
                            wrst = 1; nwr++;
                            if (rnd(2)) begin rstop = 1; #(rnd(400_000)); rstop = 0; end
                            repeat (3 + rnd(20)) @(posedge rclk); wrst <= 0;   // rst_sync: >= 3 edges after release
                        end
                        1: begin @(posedge tclk) rrst <= 1; repeat (1 + rnd(6)) @(posedge tclk); rrst <= 0; nrd++; end
                        2: begin                                   // tx_clk stall: the FIFO fills
                            automatic bit ps = rnd(2);
                            #(rnd(6000)); tstop = 1; nst++;
                            #((40 + rnd(80)) * P); pause_src = ps;   // (then no new frame: a frame cut by full
                            #(30 * P); tstop = 0;                      //  is the last one, only the timeout closes it)
                            #(100 * P); pause_src = 0;
                        end
                    endcase
                end
            end
        join
        repeat (300) @(posedge tclk);
        $display("seed %0d ppm %0d: sent %0d frames (%0d complete), out %0d frames (%0d good, %0d bad), wr_rst %0d (mid-frame %0d), rd_rst %0d, tx stalls %0d, errors %0d",
                 SEED, PPM, id, nsent, nout, ngood, nbad, nwr, nwr_mid, nrd, nst, err);
        if (nwr_mid < 10) fail($sformatf("only %0d mid-frame wr_rst", nwr_mid));
        if (err == 0) $display("PASS rxcdc (TEST PASSED)"); else $display("FAIL rxcdc (TEST FAILED)");
        $finish;
    end
endmodule
`default_nettype wire
