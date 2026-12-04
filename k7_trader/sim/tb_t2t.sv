// Tick-to-trade table for the k7_trader shell (tr_shell alone, the RX beat stream driven directly, the TX
// side always ready): MD datagram shapes that fire one order, each run REP times on fresh symbols, with an
// OE 'C' after every order so the next one is not held by the one-outstanding rule. The t2t of every order
// is the shell's own counter (tr_tx: cycle of the MD frame's first beat after the CDC -> cycle of the
// order's first beat to the MAC; the value tr_t2t accumulates into T2T_* and the histogram).
// Prints one line per shape: min / max / mean cycles. Works on the shell before and after FCS speculation.
`timescale 1ns/1ps
module tb_t2t #(parameter integer HLS = 0, parameter integer REP = 4);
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
    task automatic md1(input bq_t x);                         // one message (a block-local queue in a loop
        bq_t m[$];  m.push_back(x);  md(m);                   // of the static initial block would keep growing)
    endtask
    task automatic ack(input int t, input int sym);           // final response 'C' for token t
        bq_t pl = hdr(16'h454F, 1, oe_seq, 1);  bq_t c;
        c.push_back("C"); c.push_back("I"); putle(c, 0, 2); putle(c, sym, 2); putle(c, 100, 2);
        putle(c, t, 4); putle(c, 0, 4); putle(c, 0, 4); putle(c, 1000 + t, 4); putle(c, 0, 8);
        foreach (c[i]) pl.push_back(c[i]);
        oe_seq++;
        send(udp_frame(16'd9000, 16'd9200, pl));
    endtask
    // one OE response alone in its datagram (as the exchange's ME_FAST packing, PR #15): type ty, byte 1 rs ('C' reason /
    // 'E' side), byte 2 liq ('E': A aggressor), token t, px, qty, leaves 0
    task automatic oe1(input [7:0] ty, input [7:0] rs, input [7:0] liq, input int t, input int sym, input int px, input int q);
        bq_t pl = hdr(16'h454F, 1, oe_seq, 1);  bq_t c;
`ifdef MUT_OE_NOEND
        if (ty != 8'h41) ty = 8'h58;               // control: the closing 'C' / 'E' becomes an unknown type 'X'
`endif
        c.push_back(ty); c.push_back(rs); c.push_back(liq); c.push_back(0); putle(c, sym, 2); putle(c, 100, 2);
        putle(c, t, 4); putle(c, px, 4); putle(c, q, 4); putle(c, 1000 + t, 4); putle(c, 0, 8);
        foreach (c[i]) pl.push_back(c[i]);
        oe_seq++;
        send(udp_frame(16'd9000, 16'd9200, pl));
    endtask
    // an IOC's partial fill and its 'C' I together in one OE datagram (count 2): 'E' (aggressor, qty f, leaves rem)
    // then 'C' 'I' (qty rem)
    task automatic oe_ec(input int t, input int sym, input int px, input int f, input int rem);
        bq_t pl = hdr(16'h454F, 2, oe_seq, 1);  bq_t e, c;
        e.push_back("E"); e.push_back("B"); e.push_back("A"); e.push_back(0); putle(e, sym, 2); putle(e, 100, 2);
        putle(e, t, 4); putle(e, px, 4); putle(e, f, 4); putle(e, 1000 + t, 4); putle(e, 1, 4); putle(e, rem, 4);
        c.push_back("C"); c.push_back("I"); c.push_back(0); c.push_back(0); putle(c, sym, 2); putle(c, 100, 2);
        putle(c, t, 4); putle(c, px, 4); putle(c, rem, 4); putle(c, 1000 + t, 4); putle(c, 0, 8);
        foreach (e[i]) pl.push_back(e[i]);
        foreach (c[i]) pl.push_back(c[i]);
        oe_seq += 2;
        send(udp_frame(16'd9000, 16'd9200, pl));
    endtask
    // the core's S_DONE records (kind 0x20 code 4): count and the last aux (filled qty)
    int n_done = 0;  bit [31:0] done_aux = 0;
    generate if (HLS != 0) begin : g_done
        always @(posedge clk)
            if (shell.g_core.u_core.l_valid & shell.g_core.u_core.l_ready & (shell.g_core.u_core.l_rec[79:72] == 8'h20)
                & (shell.g_core.u_core.l_rec[111:96] == 16'd4)) begin n_done++; done_aux = shell.g_core.u_core.l_rec[255:224]; end
    end endgenerate
    // the log as it leaves the FIFO (this bench ties the DMA take high: every record is taken at the head)
    typedef bit [511:0] rec_t;
    rec_t logq[$];
    // the log FIFO's write-side reset window after a shell reset, and what it costs the order path: cycles with
    // wr_rst_busy, the core's busiest log room during it, and cycles the core refused an input it was offered
    int wb_cyc = 0, wb_last = 0, core_wait = 0;  bit in_rst_win = 0;
    always @(posedge clk) begin
        if (rst) begin in_rst_win <= 1; wb_cyc <= 0; core_wait <= 0; end
        else if (in_rst_win) begin
            if (shell.u_log.wr_busy) wb_cyc <= wb_cyc + 1;
            if (shell.c_valid && !shell.c_ready) core_wait <= core_wait + 1;
            if (!shell.u_log.wr_busy && wb_cyc > 0) begin in_rst_win <= 0; wb_last <= wb_cyc; end
        end
    end
    always @(posedge uclk) if (shell.u_log.rd_en && shell.u_log.have && !shell.u_log.mark_head) logq.push_back(shell.u_log.dout);
    task automatic drain_log(ref rec_t q[$]);
        q = logq;  logq.delete();
    endtask
    task automatic wr(input [11:0] a, input [31:0] d);
        @(posedge uclk); req <= 1; we <= 1; addr <= a[11:2]; wdata <= d;
        @(posedge uclk); req <= 0; we <= 0;
        repeat (3) @(posedge uclk);
    endtask

    task automatic rd(input [11:0] a, output [31:0] d);
        @(posedge uclk); req <= 1; we <= 0; addr <= a[11:2];
        @(posedge uclk); req <= 0;
        @(posedge uclk); d = rdata;            // rdata: the cycle after req, sampled after that edge's update
        repeat (2) @(posedge uclk);
    endtask

`ifdef DBG
    always @(posedge clk) if (shell.pf_push) $display("%0t PF beat %h", $time, shell.pf_d);
    always @(posedge clk) if (shell.ev_v) $display("%0t EV code %0d", $time, shell.ev_code);
    always @(posedge clk) if (shell.pf_valid & shell.pf_ready) $display("%0t PF taken %h", $time, shell.pf_q);
`endif
    // reset test values: every replayable item distinct per symbol
    localparam [31:0] R_USER = 32'd4660, R_RATE = 32'd977, R_ACKUS = 32'd50;
    function automatic [31:0] r_fv(input int s);     return 20000 + 1000 * s; endfunction
    function automatic [31:0] r_edge(input int s);   return 3 + 2 * s; endfunction
    function automatic [31:0] r_clip(input int s);   return s % 2 ? 70 + 50 * s : 40 + 10 * s; endfunction
    function automatic [31:0] r_maxpos(input int s); return s % 2 ? 50 + 10 * s : 60 + 10 * s; endfunction
    function automatic [31:0] r_qty(input int s);    return r_clip(s) < r_maxpos(s) ? r_clip(s) : r_maxpos(s); endfunction
    // buy at the edge (ask = fv - edge - dn, qty 1000 > clip, max_pos; bid far below)
    function automatic bq_t r_buy(input int s, input int dn);
        return msg_q(s, r_fv(s) - 500, 5, r_fv(s) - r_edge(s) - dn, 1000); endfunction
    function automatic bq_t r_near(input int s);     // one tick inside the edge on both sides: nothing fires
        return msg_q(s, r_fv(s) + r_edge(s) - 1, 1000, r_fv(s) - r_edge(s) + 1, 1000); endfunction
    function automatic bq_t r_quiet(input int s); return msg_q(s, r_fv(s) - 500, 5, r_fv(s) + 500, 5); endfunction
    // the core's parameter input and its orders
    bit [47:0] pbeats[$];
    always @(posedge clk) if (shell.pf_valid & shell.pf_ready) pbeats.push_back(shell.pf_q);
    bit [255:0] ords[$];
    always @(posedge clk) if (shell.o_valid & shell.o_ready) ords.push_back(shell.o_msg);
    int n_tx = 0;
    always @(posedge clk) if (shell.ev_tx) n_tx++;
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
            md(msgs);
            repeat (300) @(posedge clk);
            if (lat.size() != n0 + 1) begin
                $display("FAIL %s rep %0d: %0d orders", name, r, lat.size() - n0);  errors++;
            end else begin
                tok++;
                mn = lat[n0] < mn ? lat[n0] : mn;  mx = lat[n0] > mx ? lat[n0] : mx;  sum += lat[n0];
                ack(tok, fs);
                repeat (200) @(posedge clk);
            end
        end
        $display("T2T %-34s min %3d  max %3d  mean %6.2f cycles", name, mn, mx, real'(sum) / REP);
    endtask

    initial begin
        repeat (20) @(posedge clk);
        rst = 0;  urst = 0;
        repeat (300) @(posedge clk);
        // power-up: nothing written yet, so the replay sends nothing (no beat, no S_PARAM record)
        if (pbeats.size() != 0) begin $display("FAIL power-up: %0d parameter beats before any write", pbeats.size()); errors++; end
        if (shell.rp_act) begin $display("FAIL power-up: replay still active"); errors++; end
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

        // ---- an IOC's responses in separate OE datagrams (the exchange's ME_FAST packing, PR #15): the order's 'A'
        //      alone, then its 'C' I (no fill) or its last 'E' (leaves 0) in the next datagram. The order stays
        //      outstanding after the lone 'A' (core modes: one outstanding per symbol), ends on the 'C' / 'E' (the
        //      next firing top fires again), and the core counts no unmatched / late response and no ack timeout.
        //      MUT_OE_NOEND (the closing message sent as an unknown type) must FAIL here (hls / rtl). ----
        begin
            int no0, unm0, tmo0, late0, t, px, q;
            md1(quiet(0));  repeat (300) @(posedge clk);   // (a parameter write re-evaluates: no firing top left)
            wr(12'hE3C, 20);                               // ACK_TO 20 us
            repeat (200) @(posedge clk);
            unm0 = shell.c_unm;  tmo0 = shell.c_tmo;  late0 = shell.c_late;
            for (int c = 0; c < 3; c++) begin               // 0: 'A' + 'C' I, 1: 'A' + aggressor 'E' (leaves 0),
                                                            // 2: 'A', then 'E' (leaves > 0) + 'C' I in one datagram
                int nd0;
                no0 = ords.size();  md1(fire(0));  repeat (300) @(posedge clk);
                if (ords.size() != no0 + 1) begin $display("FAIL split %0d: %0d orders, want 1", c, ords.size() - no0); errors++; end
                t = ords[no0][95:64];  px = ords[no0][127:96];  q = ords[no0][159:128];
                md1(quiet(0));  repeat (300) @(posedge clk);
                oe1("A", 8'h00, 8'h00, t, 0, px, q);  repeat (300) @(posedge clk);
                if (HLS != 0) begin
                    no0 = ords.size();  md1(fire(0));  repeat (300) @(posedge clk);
                    if (ords.size() != no0) begin $display("FAIL split %0d: an order after the lone 'A' (still outstanding)", c); errors++; end
                    md1(quiet(0));  repeat (300) @(posedge clk);
                end
                nd0 = n_done;
                if (c == 0) oe1("C", "I", 8'h00, t, 0, px, 0);
                else if (c == 1) oe1("E", "B", "A", t, 0, px, q);
                else        oe_ec(t, 0, px, q - 1, 1);       // filled q - 1, the last 1 canceled
                repeat (300) @(posedge clk);
                if (HLS != 0 && c == 2) begin                // S_DONE on the 'C' I: aux = the filled qty
                    if (n_done != nd0 + 1 || done_aux != q - 1) begin
                        $display("FAIL split 2: %0d S_DONE records, aux %0d, want 1 with aux %0d (the filled qty)", n_done - nd0, done_aux, q - 1);
                        errors++;
                    end else $display("SPLIT partial fill + 'C' I in one datagram: S_DONE aux %0d = filled qty", done_aux);
                end
                no0 = ords.size();  md1(fire(0));  repeat (300) @(posedge clk);
                if (ords.size() != no0 + 1) begin $display("FAIL split %0d: %0d orders after the %0s, want 1", c, ords.size() - no0, c ? "'E'" : "'C'"); errors++; end
                else begin
                    t = ords[no0][95:64];
                    md1(quiet(0));  repeat (300) @(posedge clk);
                    ack(t, 0);  repeat (300) @(posedge clk);
                end
            end
            repeat (6250) @(posedge clk);                   // 40 us > ACK_TO; the core checks timeouts per event
            md1(quiet(1));  repeat (300) @(posedge clk);
            if (shell.c_unm != unm0 || shell.c_tmo != tmo0 || shell.c_late != late0) begin
                $display("FAIL split: unmatched %0d, timeouts %0d, late %0d, want 0", shell.c_unm - unm0, shell.c_tmo - tmo0, shell.c_late - late0);
                errors++;
            end else $display("SPLIT 'A' / 'C' I and 'A' / 'E' in separate datagrams: order ends on the 'C' / 'E', 0 unmatched / timeouts / late");
            wr(12'hE3C, 1000);
            repeat (200) @(posedge clk);
        end

        // ---- shell reset mid-run (as tx_pcs_rst after a GT soft reset / por on the card; the uclk side keeps
        //      its state). Every replayable item gets a distinct value first; after the reset the core must get
        //      all 19 back (checked at the core's parameter input), trading is off, the readback says so, and
        //      re-enabling each symbol alone trades with its own fv / edge / clip / max_pos and the host's USER /
        //      RATE / ACK_TO. MUT_NO_REPLAY and every skip mutant (MUT_SKIP_LO..HI) must FAIL here. ----
        begin
            bit [31:0] v;  int ntx0, no0, nb;  bit [31:0] got[20][4];  int cnt[20][4];
            for (int s = 0; s < 4; s++) wr(12'hE50 + 32 * s, 0);        // off while the parameters change
            wr(12'hE14, R_USER);  wr(12'hE18, R_RATE);  wr(12'hE3C, R_ACKUS);
            for (int s = 0; s < 4; s++) begin
                wr(12'hE40 + 32 * s, r_fv(s));    wr(12'hE44 + 32 * s, r_edge(s));
                wr(12'hE48 + 32 * s, r_clip(s));  wr(12'hE4C + 32 * s, r_maxpos(s));
            end
            repeat (500) @(posedge clk);
            pbeats.delete();
            // the log across the reset: no record dropped, no log_seq gap, every replayed item's S_PARAM record
            // there (verif-am, HW: the first replay records were lost after each vio_rst). MUT_LOG_NOHOLD must FAIL.
            begin
                rec_t lq[$];  bit [31:0] d0, d1, s_last;  int nparam;
                repeat (2000) @(posedge uclk);
                drain_log(lq);  rd(12'hE08, d0);
                s_last = lq.size() ? lq[$][159:128] : 32'd0;
                @(posedge clk); rst <= 1;  repeat (20) @(posedge clk);  rst <= 0;
                repeat (300) @(posedge clk);
                repeat (2000) @(posedge uclk);
                lq.delete();  drain_log(lq);  rd(12'hE08, d1);
                nparam = 0;
                begin bit gap; gap = 0;
                    foreach (lq[i]) begin
                        if (!gap && lq[i][159:128] != s_last + 1 + i) begin
                            $display("FAIL reset log: record %0d has log_seq %0d, want %0d (a gap: records lost)", i, lq[i][159:128], s_last + 1 + i);
                            errors++;  gap = 1;
                        end
                        if (lq[i][79:72] == 8'h20 && lq[i][111:96] == 16'd1) nparam++;
                    end
                end
                if (d1 != d0) begin $display("FAIL reset log: LOG_DROPS %0d -> %0d across the reset (%0d records after it, first seq %0d, last before %0d)", d0, d1, lq.size(), lq.size() ? lq[0][159:128] : 0, s_last); errors++; end
                if (HLS != 0 && nparam != 19) begin $display("FAIL reset log: %0d S_PARAM records after the reset, want 19", nparam); errors++; end
                $display("RESET log: the FIFO write side was busy %0d cycles after the reset; the core refused an offered input %0d cycles in that window", wb_last, core_wait);
                if (d1 == d0) $display("RESET log: %0d records after the reset, log_seq from %0d without a gap, LOG_DROPS %0d unchanged, %0d S_PARAM", lq.size(), s_last + 1, d1, nparam);
            end
            // the replay at the core's parameter input: each of the 19 items exactly once, with the host's value
            for (int i = 0; i < 20; i++) for (int j = 0; j < 4; j++) begin cnt[i][j] = 0; got[i][j] = 0; end
            nb = pbeats.size();
            for (int k = 0; k < nb; k++) begin
                bit [7:0] id, sy;
                id = pbeats[k][47:40];  sy = pbeats[k][39:32];
                if ((id >= 1 && id <= 4 && sy < 4) || (id >= 17 && id <= 19 && sy == 0)) begin
                    cnt[id][sy]++;  got[id][sy] = pbeats[k][31:0];
                end else begin $display("FAIL reset: unexpected parameter beat %h", pbeats[k]); errors++; end
            end
            for (int s = 0; s < 4; s++) for (int id = 1; id <= 4; id++) begin
                bit [31:0] w = id == 1 ? r_fv(s) : id == 2 ? r_edge(s) : id == 3 ? r_clip(s) : r_maxpos(s);
                if (cnt[id][s] != 1 || got[id][s] != w) begin
                    $display("FAIL reset: replay id %0d sym %0d: %0d beats, value %0d, want 1 beat %0d", id, s, cnt[id][s], got[id][s], w);
                    errors++;
                end
            end
            for (int id = 17; id <= 19; id++) begin
                bit [31:0] w = id == 17 ? R_USER : id == 18 ? R_RATE : R_ACKUS;
                if (cnt[id][0] != 1 || got[id][0] != w) begin
                    $display("FAIL reset: replay id %0d: %0d beats, value %0d, want 1 beat %0d", id, cnt[id][0], got[id][0], w);
                    errors++;
                end
            end
            if (nb == 19) $display("RESET replay: 19 beats, all host values");
            // disabled: tops that would fire on every symbol do nothing
            ntx0 = n_tx;
            begin bq_t m[$]; for (int s = 0; s < 4; s++) m.push_back(r_buy(s, 0)); md(m); end
            repeat (300) @(posedge clk);
            if (n_tx != ntx0) begin $display("FAIL reset: %0d orders while disabled", n_tx - ntx0); errors++; end
            begin bq_t m[$]; for (int s = 0; s < 4; s++) m.push_back(r_quiet(s)); md(m); end   // last top: quiet
            repeat (300) @(posedge clk);
            repeat (2000) @(posedge uclk);   // readback copies refresh
            for (int s = 0; s < 4; s++) begin
                rd(12'hE50 + 32 * s, v); if (v != 0) begin $display("FAIL reset: ENABLE[%0d] reads %0d, want 0", s, v); errors++; end
                rd(12'hE40 + 32 * s, v); if (v != r_fv(s)) begin $display("FAIL reset: FV[%0d] reads %0d", s, v); errors++; end
                rd(12'hE48 + 32 * s, v); if (v != r_clip(s)) begin $display("FAIL reset: CLIP[%0d] reads %0d", s, v); errors++; end
            end
            // re-enable each symbol alone (as trctl enable s on): a top just inside the edge does nothing, one at
            // the edge buys at the ask, qty min(clip, max_pos) (the ask qty is larger), with the host's USER
            for (int s = 0; s < 4; s++) begin
                ntx0 = n_tx;
                wr(12'hE50 + 32 * s, 1);
                repeat (300) @(posedge clk);
                md1(r_near(s));
                repeat (300) @(posedge clk);
                if (n_tx != ntx0) begin $display("FAIL reset: sym %0d: %0d orders inside the edge", s, n_tx - ntx0); errors++; end
                no0 = ords.size();  ntx0 = n_tx;
                md1(r_buy(s, 0));
                repeat (300) @(posedge clk);
                if (n_tx != ntx0 + 1 || ords.size() != no0 + 1) begin
                    $display("FAIL reset: %0d orders after re-enabling symbol %0d, want 1", n_tx - ntx0, s); errors++;
                end else begin
                    bit [255:0] o = ords[no0];
                    if (o[7:0] != "O" || o[15:8] != "B" || o[47:32] != s || o[63:48] != R_USER ||
                        o[127:96] != r_fv(s) - r_edge(s) || o[159:128] != r_qty(s)) begin
                        $display("FAIL reset: sym %0d order %0s side %0s sym %0d user %0d px %0d qty %0d, want B %0d %0d %0d %0d",
                                 s, o[7:0], o[15:8], o[47:32], o[63:48], o[127:96], o[159:128], s, R_USER, r_fv(s) - r_edge(s), r_qty(s));
                        errors++;
                    end else $display("RESET sym %0d: B px %0d qty %0d user %0d", s, o[127:96], o[159:128], o[63:48]);
                    if (s < 3) begin ack(o[95:64], s); repeat (200) @(posedge clk); end   // the core's token
                end
                md1(r_quiet(s));   // (the stub has no one-outstanding rule)
                repeat (300) @(posedge clk);
            end
            // ACK_TO (HLS core; the stub has no timeouts): symbol 3's order is never answered: timed out after
            // R_ACKUS us, well before the core's default of 1000 us (checked at the next event: a quiet top)
            if (HLS) begin
                int t0 = shell.c_tmo;
                repeat (R_ACKUS * 1000 * 2 * 10 / 64) @(posedge clk);
                md1(r_quiet(3));   // the core checks timeouts per event
                repeat (300) @(posedge clk);
                if (shell.c_tmo != t0 + 1) begin $display("FAIL reset: %0d ack timeouts after %0d us, want 1", shell.c_tmo - t0, 2 * R_ACKUS); errors++; end
            end
        end

        // ---- a host ENABLE right after a reset (S2): the replay goes first, so the first order already carries the
        //      host's USER. ENABLE written just after rst falls (d uclk cycles), or queued in the CDC FIFO across the
        //      reset (d < 0), with a firing top on its heels; MUT_NO_RP_HOLD must FAIL here. ----
        begin
            int nfire = 0, no0;
            for (int d = -6; d <= 24; d += 2) begin
                int en_at, rp_last;
                no0 = ords.size();
                pbeats.delete();
                if (d < 0) begin                       // the write is still in the CDC FIFO when rst rises
                    fork
                        wr(12'hE50, 1);
                        begin repeat (-d) @(posedge clk); rst <= 1;  repeat (20) @(posedge clk);  rst <= 0;  pbeats.delete(); end
                    join
                    md1(r_buy(0, 0));
                end else begin
                    @(posedge clk); rst <= 1;  repeat (20) @(posedge clk);  rst <= 0;  pbeats.delete();
                    fork
                        begin repeat (d) @(posedge uclk);  wr(12'hE50, 1); end
                        begin repeat (d) @(posedge clk);
                              md1(r_buy(0, 0));
                              md1(r_buy(0, 1)); end
                    join
                end
                repeat (600) @(posedge clk);
                // at the core's parameter input, from rst's release: the host's ENABLE only after the whole
                // replay (19 beats)
                en_at = -1;  rp_last = -1;
                foreach (pbeats[k]) if (pbeats[k][47:40] == 5) begin if (en_at < 0) en_at = k; end else rp_last = k;
                if (rp_last != 18 || (en_at >= 0 && en_at < rp_last)) begin
                    $display("FAIL reset race d=%0d: host ENABLE at beat %0d, last replay beat at %0d (want 18, before the ENABLE)", d, en_at, rp_last);
                    errors++;
                end
                for (int k = no0; k < ords.size(); k++) begin
                    nfire++;
                    if (ords[k][63:48] != R_USER) begin
                        $display("FAIL reset race d=%0d: order with user %0d, want %0d", d, ords[k][63:48], R_USER); errors++;
                    end
                end
                if (d < 0) begin                       // the queued write: applied after the replay, or lost with
                    bit [31:0] v;                      // the FIFO's reset; the readback must agree with the core
                    repeat (2000) @(posedge uclk);
                    rd(12'hE50, v);
                    $display("RESET race d=%0d: queued ENABLE %0s, %0d orders", d, v ? "applied" : "lost", ords.size() - no0);
                    if ((v != 0) != (ords.size() > no0)) begin $display("FAIL reset race d=%0d: ENABLE reads %0d with %0d orders", d, v, ords.size() - no0); errors++; end
                end
            end
            if (nfire == 0) begin $display("FAIL reset race: no order in any case"); errors++; end
            else $display("RESET race: %0d orders, all with the host's USER", nfire);
        end

        // no log record lost anywhere in the run, all the reset races included (tr_log holds its sources while
        // the FIFO's write side is busy after a reset; MUT_LOG_NOHOLD fails here and in the reset section)
        begin bit [31:0] d; rd(12'hE08, d); if (d != 0) begin $display("FAIL LOG_DROPS %0d at the end of the run", d); errors++; end
              else $display("RESET log: LOG_DROPS 0 at the end of the run (every reset race included)"); end
        if (errors == 0) $display("TEST PASSED");
        else $display("TEST FAILED (%0d errors)", errors);
        $finish;
    end
    initial begin #10ms; $display("TEST FAILED (timeout)"); $finish; end
endmodule
