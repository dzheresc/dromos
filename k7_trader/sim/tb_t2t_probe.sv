// Tick-to-trade table for the k7_trader shell (tr_shell alone, the RX beat stream driven directly, the TX
// side always ready): MD datagram shapes that fire one order, each run REP times on fresh symbols, with an
// OE 'C' after every order so the next one is not held by the one-outstanding rule. The t2t of every order
// is the shell's own counter (tr_tx: cycle of the MD frame's first beat after the CDC -> cycle of the
// order's first beat to the MAC; the value tr_t2t accumulates into T2T_* and the histogram).
// Prints one line per shape: min / max / mean cycles. Works on the shell before and after FCS speculation.
`timescale 1ns/1ps
module tb_t2t_probe #(parameter integer HLS = 0, parameter integer REP = 4);
    reg clk = 0, uclk = 0;
    always #3.2 clk = ~clk;
    always #2.0 uclk = ~uclk;
    reg rst = 1, urst = 1;
    localparam [47:0] K7_MAC = 48'h02_4B_37_00_00_6E, EX_MAC = 48'h02_4B_55_00_02_01;
    localparam [31:0] K7_IP = 32'h0A140001, EX_IP = 32'h0A140002;

    reg         rb_valid = 0, rb_last = 0, rb_user = 0;
    reg  [63:0] rb_data = 0;
    reg  [7:0]  rb_keep = 0;
    wire        ot_valid, ot_last, ot_user;  wire [63:0] ot_data;  wire [7:0] ot_keep;
    reg         req = 0, we = 0;  reg [11:2] addr = 0;  reg [31:0] wdata = 0;  wire [31:0] rdata;
    tr_shell #(.LOCAL_MAC(K7_MAC), .LOCAL_IP(K7_IP), .STATS_PERIOD(1000000), .HLS_CORE(HLS)) shell (
        .clk(clk), .rst_i(rst),
        .rb_valid(rb_valid), .rb_data(rb_data), .rb_keep(rb_keep), .rb_last(rb_last), .rb_user(rb_user),
        .ot_valid(ot_valid), .ot_ready(1'b1), .ot_data(ot_data), .ot_keep(ot_keep), .ot_last(ot_last),
`ifdef SPEC
        .ot_user(ot_user),
`endif
        .link(1'b1), .uclk(uclk), .urst(urst), .req(req), .we(we), .addr(addr), .wdata(wdata),
        .rdata(rdata), .log_dma_mode(1'b0), .log_dma_ready(), .log_dma_data(), .log_dma_take(1'b1));

    typedef byte unsigned bq_t[$];
    function automatic void put16be(ref bq_t f, input [15:0] v); f.push_back(v[15:8]); f.push_back(v[7:0]); endfunction
    function automatic void put32be(ref bq_t f, input [31:0] v); put16be(f, v[31:16]); put16be(f, v[15:0]); endfunction
    function automatic void putle(ref bq_t f, input [63:0] v, input int n); for (int i = 0; i < n; i++) f.push_back(v[8*i +: 8]); endfunction
    function automatic bq_t udp_frame(input [15:0] sport, input [15:0] dport, input bq_t pl);
        bq_t f;  int ul = 8 + pl.size();
        for (int i = 5; i >= 0; i--) f.push_back(K7_MAC[8*i +: 8]);
        for (int i = 5; i >= 0; i--) f.push_back(EX_MAC[8*i +: 8]);
        put16be(f, 16'h0800);
        f.push_back(8'h45); f.push_back(8'h00); put16be(f, 20 + ul); put16be(f, 16'h1234);
        put16be(f, 16'h4000); f.push_back(8'd64); f.push_back(8'd17); put16be(f, 16'h0000);
        put32be(f, EX_IP); put32be(f, K7_IP);
        put16be(f, sport); put16be(f, dport); put16be(f, ul); put16be(f, 16'h0000);
        foreach (pl[i]) f.push_back(pl[i]);
        return f;
    endfunction
    function automatic bq_t hdr(input [15:0] magic, input int count, input [31:0] seq, input [7:0] epoch);
        bq_t h;
        putle(h, magic, 2); h.push_back(count); h.push_back(2); putle(h, seq, 4);
        h.push_back(epoch); h.push_back(0); putle(h, 48'h1122_3344_5566, 6);
        return h;
    endfunction
    function automatic bq_t msg_q(input [15:0] sym, input [31:0] bpx, input [31:0] bq, input [31:0] apx, input [31:0] aq);
        bq_t m;
        m.push_back("Q"); m.push_back(8'h03); putle(m, 0, 2); putle(m, sym, 2); putle(m, 0, 2);
        putle(m, bpx, 4); putle(m, bq, 4); putle(m, apx, 4); putle(m, aq, 4); putle(m, 64'd777, 8);
        return m;
    endfunction
    function automatic bq_t msg_a(input [15:0] sym);           // MD 'A' add (the core only skips it)
        bq_t m;
        m.push_back("A"); m.push_back("S"); putle(m, 0, 2); putle(m, sym, 2); putle(m, 0, 2);
        putle(m, 32'h1000, 4); putle(m, 10200, 4); putle(m, 7, 4); putle(m, 0, 4); putle(m, 64'd1, 8);
        return m;
    endfunction
    function automatic bq_t fire(input int s); return msg_q(s, 10090, 20, 10094, 30); endfunction   // buys
    function automatic bq_t quiet(input int s); return msg_q(s, 10096, 15, 10104, 30); endfunction  // no edge

    // RX beat driver: back-to-back beats, idle cycles after the frame
    task automatic send(input bq_t f, input int idle = 8);
        int n = f.size();
        for (int w = 0; w * 8 < n; w++) begin
            @(posedge clk);
            rb_valid <= 1;  rb_last <= (w * 8 + 8 >= n);  rb_user <= 0;
            for (int i = 0; i < 8; i++) begin
                rb_data[8*i +: 8] <= (w * 8 + i < n) ? f[w * 8 + i] : 8'h00;
                rb_keep[i] <= (w * 8 + i < n);
            end
        end
        @(posedge clk);  rb_valid <= 0;  rb_last <= 0;
        repeat (idle) @(posedge clk);
    endtask
    int md_seq = 1, oe_seq = 1, tok = 0;
    task automatic md(input bq_t msgs[$]);
        bq_t pl = hdr(16'h444D, msgs.size(), md_seq, 1);
        foreach (msgs[i]) begin bq_t m = msgs[i]; foreach (m[j]) pl.push_back(m[j]); end
        md_seq += msgs.size();
        send(udp_frame(16'd9100, 16'd9100, pl));
    endtask
    task automatic ack(input int t, input int sym);           // final response 'C' for token t
        bq_t pl = hdr(16'h454F, 1, oe_seq, 1);  bq_t c;
        c.push_back("C"); c.push_back("I"); putle(c, 0, 2); putle(c, sym, 2); putle(c, 100, 2);
        putle(c, t, 4); putle(c, 0, 4); putle(c, 0, 4); putle(c, 1000 + t, 4); putle(c, 0, 8);
        foreach (c[i]) pl.push_back(c[i]);
        oe_seq++;
        send(udp_frame(16'd9000, 16'd9200, pl));
    endtask
    task automatic wr(input [11:0] a, input [31:0] d);
        @(posedge uclk); req <= 1; we <= 1; addr <= a[11:2]; wdata <= d;
        @(posedge uclk); req <= 0; we <= 0;
        repeat (3) @(posedge uclk);
    endtask


    // ---- stage probes (hls-profile): cycle stamps relative to the MD frame's first beat ----
    wire o_valid_w = shell.o_valid;
    int cyc = 0; always @(posedge clk) cyc <= cyc + 1;
    int p_f0 = -1, p_fl = -1, p_acc[$], p_ov = -1, p_or = -1, p_tx = -1, p_eh = -1;
    reg pv_q = 0, ov_q = 0, ot_q = 0;
    always @(posedge clk) begin
        pv_q <= rb_valid;  ov_q <= o_valid_w;  ot_q <= ot_valid;
        if (rb_valid & ~pv_q & p_f0 < 0) p_f0 = cyc;
        if (rb_valid & rb_last & p_fl < 0) p_fl = cyc;
        if (shell.e_valid & shell.e_hdr & shell.e_pop & p_eh < 0 & p_f0 >= 0) p_eh = cyc;
        if (shell.c_acc & p_f0 >= 0) begin p_acc.push_back(cyc); end
        if (o_valid_w & ~ov_q & p_ov < 0 & p_f0 >= 0) p_ov = cyc;
        if (o_valid_w & shell.o_ready & p_or < 0 & p_f0 >= 0) p_or = cyc;
        if (ot_valid & ~ot_q & p_tx < 0 & p_f0 >= 0) p_tx = cyc;
    end
    // HLS core FSM state per cycle from the frame's first beat (first rep of each shape), 'T' = core take, 'O' = order valid
    string p_tr = ""; int p_trn = 0;
    function automatic int st_of(input [63:0] v); int k; st_of = 0; for (k = 0; k < 64; k++) if (v[k]) st_of = k + 1; endfunction
    generate if (HLS) begin : g_tr
        always @(posedge clk) if (p_f0 >= 0 && p_trn < 80) begin
            p_tr = {p_tr, $sformatf(" %0d%s%s", st_of(shell.g_core.u_core.core.ap_CS_fsm), shell.c_acc ? "T" : "", shell.o_valid ? "O" : "")};
            p_trn++;
        end
    end endgenerate
    task automatic probe_clr; p_tr = ""; p_trn = 0; p_f0 = -1; p_fl = -1; p_acc.delete(); p_ov = -1; p_or = -1; p_tx = -1; p_eh = -1; endtask
    task automatic probe_print(input string name);
        string a = "";
        foreach (p_acc[i]) a = {a, $sformatf(" %0d", p_acc[i] - p_f0)};
        $display("PROBE %-24s last_beat %0d hdr_pop %0d core_take[%s ] order_valid %0d order_hs %0d mac_first %0d",
                 name, p_fl - p_f0, p_eh - p_f0, a, p_ov - p_f0, p_or - p_f0, p_tx - p_f0);
        if (HLS) $display("FSM %-24s%s", name, p_tr);
    endtask
    // t2t of every order
    int lat[$];
    always @(posedge clk) if (shell.t2t_v) lat.push_back(shell.t2t);
    int errors = 0;
`ifdef SPEC
    always @(posedge clk) if (ot_valid & ot_last & ot_user) begin $display("FAIL a good order was killed on the wire"); errors++; end
`endif

    task automatic shape(input string name, input bq_t msgs[$], input int fs);
        int mn = 1 << 30, mx = 0, sum = 0, n0;
        for (int r = 0; r < REP; r++) begin
            n0 = lat.size();
            probe_clr();
            md(msgs);
            repeat (300) @(posedge clk);
            if (lat.size() != n0 + 1) begin
                $display("FAIL %s rep %0d: %0d orders", name, r, lat.size() - n0);  errors++;
            end else begin
                tok++;
                mn = lat[n0] < mn ? lat[n0] : mn;  mx = lat[n0] > mx ? lat[n0] : mx;  sum += lat[n0];
                if (r == 0) probe_print(name);
                probe_clr();
                ack(tok, fs);
                repeat (200) @(posedge clk);
                if (r == 0) $display("PROBE_OE 1-msg OE 'C' frame: last_beat %0d core_take %0d", p_fl - p_f0, p_acc.size() ? p_acc[0] - p_f0 : -1);
            end
        end
        $display("T2T %-34s min %3d  max %3d  mean %6.2f cycles", name, mn, mx, real'(sum) / REP);
    endtask

    initial begin
        repeat (20) @(posedge clk);
        rst = 0;  urst = 0;
        repeat (300) @(posedge clk);
        wr(12'hE18, 1000);
        for (int s = 0; s < 4; s++) begin
            wr(12'hE40 + 32 * s, 10100);  wr(12'hE44 + 32 * s, 5);  wr(12'hE48 + 32 * s, 10);
            wr(12'hE4C + 32 * s, 100000);  wr(12'hE50 + 32 * s, 1);
        end
        repeat (500) @(posedge clk);
        // every symbol's top known and quiet first (one snapshot-like datagram of quiet tops)
        begin bq_t m[$]; for (int s = 0; s < 4; s++) m.push_back(quiet(s)); md(m); end
        repeat (300) @(posedge clk);
        if (lat.size() != 0) begin $display("FAIL quiet tops fired"); errors++; end

        begin bq_t m[$]; m.push_back(fire(0)); shape("1 msg: Q", m, 0); end
        begin bq_t m[$]; m.push_back(fire(0)); m.push_back(quiet(1)); m.push_back(quiet(2)); m.push_back(quiet(3));
              shape("4 msg: Q fires first", m, 0); end
        begin bq_t m[$]; m.push_back(quiet(1)); m.push_back(fire(0)); m.push_back(quiet(2)); m.push_back(quiet(3));
              shape("4 msg: Q fires second", m, 0); end
        begin bq_t m[$]; m.push_back(quiet(1)); m.push_back(quiet(2)); m.push_back(quiet(3)); m.push_back(fire(0));
              shape("4 msg: Q fires last", m, 0); end
        begin bq_t m[$]; m.push_back(msg_a(0)); m.push_back(fire(0)); shape("2 msg: A, Q", m, 0); end
        begin bq_t m[$]; m.push_back(msg_a(0)); m.push_back(msg_a(1)); m.push_back(msg_a(2)); m.push_back(fire(0));
              shape("4 msg: A, A, A, Q", m, 0); end
        begin bq_t m[$]; for (int i = 0; i < 7; i++) m.push_back(msg_a(i % 4)); m.push_back(fire(0));
              shape("8 msg: 7 A, Q", m, 0); end
        begin bq_t m[$]; m.push_back(fire(0)); for (int i = 0; i < 15; i++) m.push_back(msg_a(i % 4));
              shape("16 msg: Q, 15 A", m, 0); end

        if (errors == 0) $display("TEST PASSED");
        else $display("TEST FAILED (%0d errors)", errors);
        $finish;
    end
    initial begin #5ms; $display("TEST FAILED (timeout)"); $finish; end
endmodule
