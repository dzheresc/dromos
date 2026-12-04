// FCS speculation, directed (tr_shell alone: the RX beat stream driven directly, the TX side always ready).
// Every MD datagram here is speculative. Checked, with the stub and with the HLS core:
//   - bad FCS on a 1-message and on a 4-message datagram whose 'Q' fires (first, second): no order of a
//     failed datagram reaches the exchange intact (dropped before the wire, or killed: tuser on its last
//     beat); one 0x30/0x0122 per aborted order, one 0x0121 rollback per failed datagram, a synthetic 'C'
//     (reason 'V', header record code 3) per aborted order, a rollback marker (header code 3) per failed
//     datagram;
//   - truncation after every beat count 1..23 of a 4-message datagram whose first 'Q' fires, with a good
//     and with a bad FCS on the cut beat;
//   - back-to-back frames (no idle beat): failed then good, good then failed;
//   - an order started early whose frame then stalls on its last beats: killed (verdict still pending);
//   - an order pending on a frame that stalls (no beats for longer than tr_tx.TMO): dropped (aux 3);
//   - after each failure: the MD seq state was not advanced (the same seq again is no gap); the core's
//     outstanding order was ended (a fresh 'Q' on the same symbol fires again), no timeout (0x30/3) ever,
//     and every good datagram's order goes out intact;
//   - (verif B1/B2) a sweep over message count 1..40 x trigger position, bad and good FCS, and two firing
//     symbols in one datagram; (B4) every frame's OE seq and ip_id contiguous, a killed frame uses neither;
//     (B6) an OE fill with a bad FCS moves nothing; (B9) KILL engaged while an order is pending: dropped;
//     T2T_COUNT counts only frames not killed;
//   - review: MAC backpressure throughout (ot_ready low 30 % of cycles) and every frame's IP checksum; a
//     parameter-write order on a top whose datagram is still pending, after a synthetic 'C' (must carry the
//     datagram's dep); the RX buffer full while the core is stalled (marker room, <= 128 entries every cycle);
//     the log's datagram structure (no input record inside another datagram);
//   - id collisions: a 'C' waiting at the head across a marker's id cycle and across an order's first beat
//     (MAC ready low); the injection must wait (review of 922edcb: kills id_may without the marker term, and
//     tr_tx's id_may tied low);
//   - the rollback marker: a parameter write after a failed datagram does not fire on its 'Q';
//   - the counters: SPEC_ROLLBACKS, SPEC_ABORTS, ORDERS (frames started, killed ones included).
`timescale 1ns/1ps
module tb_spec #(parameter integer HLS = 0);
    reg clk = 0, uclk = 0;
    always #3.2 clk = ~clk;
    always #2.0 uclk = ~uclk;
    reg rst = 1, urst = 1;
    localparam [47:0] K7_MAC = 48'h02_4B_37_00_00_6E, EX_MAC = 48'h02_4B_55_00_02_01;
    localparam [31:0] K7_IP = 32'h0A140001, EX_IP = 32'h0A140002;

    reg         rb_valid = 0, rb_last = 0, rb_user = 0;
    // MAC backpressure: ot_ready low on random cycles (bp_pct %), so kills happen with the frame stalled too
    reg         ot_ready = 1;
    int         bp_pct = 30;
    always @(posedge clk) ot_ready <= $urandom_range(0, 99) >= bp_pct;
    reg  [63:0] rb_data = 0;
    reg  [7:0]  rb_keep = 0;
    wire        ot_valid, ot_last, ot_user;  wire [63:0] ot_data;  wire [7:0] ot_keep;
    reg         req = 0, we = 0;  reg [11:2] addr = 0;  reg [31:0] wdata = 0;  wire [31:0] rdata;
    tr_shell #(.LOCAL_MAC(K7_MAC), .LOCAL_IP(K7_IP), .STATS_PERIOD(10000000), .HLS_CORE(HLS)) shell (
        .clk(clk), .rst_i(rst),
        .rb_valid(rb_valid), .rb_data(rb_data), .rb_keep(rb_keep), .rb_last(rb_last), .rb_user(rb_user),
        .ot_valid(ot_valid), .ot_ready(ot_ready), .ot_data(ot_data), .ot_keep(ot_keep), .ot_last(ot_last), .ot_user(ot_user),
        .link(1'b1), .uclk(uclk), .urst(urst), .req(req), .we(we), .addr(addr), .wdata(wdata),
        .rdata(rdata), .log_dma_mode(1'b0), .log_dma_ready(), .log_dma_data(), .log_dma_take(1'b0));

    int errors = 0;
    task automatic fail(input string s); $display("FAIL: %s  (t=%0t)", s, $time); errors++; endtask

    typedef byte unsigned bq_t[$];
    function automatic void put16be(ref bq_t f, input [15:0] v); f.push_back(v[15:8]); f.push_back(v[7:0]); endfunction
    function automatic void put32be(ref bq_t f, input [31:0] v); put16be(f, v[31:16]); put16be(f, v[15:0]); endfunction
    function automatic void putle(ref bq_t f, input [63:0] v, input int n); for (int i = 0; i < n; i++) f.push_back(v[8*i +: 8]); endfunction
    function automatic int unsigned le16(input bq_t f, input int i); return (int'(f[i + 1]) << 8) | f[i]; endfunction
    function automatic int unsigned le32(input bq_t f, input int i); return (le16(f, i + 2) << 16) | le16(f, i); endfunction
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
    function automatic bq_t fire(input int s); return msg_q(s, 10090, 20, 10094, 30); endfunction
    function automatic bq_t quiet(input int s); return msg_q(s, 10096, 15, 10104, 30); endfunction

    // ---------------- RX beat driver ----------------
    // beats: how many beats to send (0 = the whole frame; fewer = cut short, the last one sent has tlast);
    // bad: tuser (bad FCS) on the last beat sent; stall_at / stall: stop for `stall` cycles before beat stall_at
    task automatic send(input bq_t f, input int beats = 0, input bit bad = 0, input int idle = 8,
                        input int stall_at = -1, input int stall = 0);
        int n = (f.size() + 7) / 8;
        if (beats == 0 || beats > n) beats = n;
        for (int w = 0; w < beats; w++) begin
            if (w == stall_at) begin @(posedge clk); rb_valid <= 0; repeat (stall - 1) @(posedge clk); end
            @(posedge clk);
            rb_valid <= 1;  rb_last <= (w == beats - 1);  rb_user <= (w == beats - 1) & bad;
            for (int i = 0; i < 8; i++) begin
                rb_data[8*i +: 8] <= (w * 8 + i < f.size()) ? f[w * 8 + i] : 8'h00;
                rb_keep[i] <= (w * 8 + i < f.size());
            end
        end
        @(posedge clk);  rb_valid <= 0;  rb_last <= 0;  rb_user <= 0;
        repeat (idle) @(posedge clk);
    endtask
    int md_seq = 1, oe_seq = 1;
    function automatic bq_t md_f(input bq_t msgs[$], input int seq);
        bq_t pl = hdr(16'h444D, msgs.size(), seq, 1);
        foreach (msgs[i]) begin bq_t m = msgs[i]; foreach (m[j]) pl.push_back(m[j]); end
        return udp_frame(16'd9100, 16'd9100, pl);
    endfunction
    // a good MD datagram (advances the seq)
    task automatic md(input bq_t msgs[$], input int idle = 8);
        send(md_f(msgs, md_seq), 0, 0, idle);
        md_seq += msgs.size();
    endtask
    task automatic ack(input int t, input int sym);
        bq_t pl = hdr(16'h454F, 1, oe_seq, 1);  bq_t c;
        c.push_back("C"); c.push_back("I"); putle(c, 0, 2); putle(c, sym, 2); putle(c, 100, 2);
        putle(c, t, 4); putle(c, 0, 4); putle(c, 0, 4); putle(c, 1000 + t, 4); putle(c, 0, 8);
        foreach (c[i]) pl.push_back(c[i]);
        oe_seq++;
        send(udp_frame(16'd9000, 16'd9200, pl));
    endtask

    // ---------------- register bus ----------------
    task automatic wr(input [11:0] a, input [31:0] d);
        @(posedge uclk); req <= 1; we <= 1; addr <= a[11:2]; wdata <= d;
        @(posedge uclk); req <= 0; we <= 0;
        repeat (3) @(posedge uclk);
    endtask
    task automatic rd(input [11:0] a, output [31:0] d);
        @(posedge uclk); req <= 1; we <= 0; addr <= a[11:2];
        @(posedge uclk); req <= 0;
        #0.1 d = rdata;
        repeat (2) @(posedge uclk);
    endtask
    typedef bit [511:0] rec_t;
    rec_t logq[$];
    task automatic drain_log();
        bit [31:0] n, w;
        rd(12'hE00, n);
        for (int r = 0; r < n; r++) begin
            rec_t x;
            for (int i = 0; i < 16; i++) begin rd(12'hE04, w); x[32*i +: 32] = w; end
            logq.push_back(x);
        end
    endtask

    // ---------------- order frames on the wire ----------------
    typedef struct { bq_t b; bit killed; } fr_t;
    fr_t txq[$];
    bq_t cur;
    function automatic int unsigned be16(input bq_t f, input int i); return (int'(f[i]) << 8) | f[i + 1]; endfunction
    // every frame carries the next OE seq and ip_id; a killed one uses neither up (the next frame repeats them)
    int unsigned w_seq = 1, w_ipid = 0;
    always @(posedge clk) if (ot_valid & ot_ready & ot_last) begin
        automatic bq_t f = cur;
        automatic int sum = 0;
        for (int i = 0; i < 8; i++) if (ot_keep[i]) f.push_back(ot_data[8*i +: 8]);
        for (int i = 14; i < 34; i += 2) sum += be16(f, i);
        while (sum >> 16) sum = (sum & 16'hFFFF) + (sum >> 16);
        if (sum != 16'hFFFF) fail($sformatf("order frame ip_id %0d: bad IP header checksum", be16(f, 18)));
        if (le32(f, 46) != w_seq || be16(f, 18) != w_ipid[15:0])
            fail($sformatf("order frame OE seq %0d ip_id %0d, want %0d / %0d", le32(f, 46), be16(f, 18), w_seq, w_ipid[15:0]));
        if (!ot_user) begin w_seq++;  w_ipid++; end
    end
    always @(posedge clk) if (ot_valid & ot_ready) begin
        for (int i = 0; i < 8; i++) if (ot_keep[i]) cur.push_back(ot_data[8*i +: 8]);
        if (ot_user & ~ot_last) fail("ot_user before the last beat");
        if (ot_user & ot_last) begin   // a killed frame: held, then the next frame (if one is waiting) right after
        end
        if (ot_last) begin
            fr_t x;  x.b = cur;  x.killed = ot_user;
            txq.push_back(x);  cur = {};
        end
    end

    int tok = 0;            // the core's tokens: one per fired order (dropped / killed ones included)
    int n_good = 0, n_killed = 0;
    // wait, then take every frame: good ones must be on symbol `sym` (if >= 0); counts returned
    task automatic collect(output int good, output int killed, input int sym = -1, input int ns = 4000);
        #(ns);
        good = 0;  killed = 0;
        while (txq.size()) begin
            fr_t x = txq.pop_front();
            if (x.killed) killed++;
            else begin
                good++;
                if (sym >= 0 && le16(x.b, 62) != sym) fail($sformatf("good order on symbol %0d, want %0d", le16(x.b, 62), sym));
            end
        end
        n_good += good;  n_killed += killed;
    endtask
    // one good firing datagram on symbol s: exactly one intact order; acked so the next can fire
    task automatic good_fire(input int s, input string what);
        int g, k;
        automatic bq_t m[$];
        m.push_back(fire(s));
        md(m);
        collect(g, k, s);
        tok++;
        if (g != 1 || k != 0) fail($sformatf("%s: %0d good and %0d killed orders, want 1 / 0", what, g, k));
        ack(tok, s);
        #2000;
    endtask

    // a failed datagram on symbol s: no intact order; any fired order aborted (dropped or killed)
    int n_aborts_exp = 0, n_rb_exp = 0, n_kill_ab = 0;
    task automatic bad_dgram(input bq_t f, input int beats, input bit bad, input int s, input bit may_fire,
                             input string what, input int exp_rb, input int stall_at = -1, input int stall = 0,
                             input int nfire = 1);
        int g, k, a0, r0;  bit [31:0] v;
        a0 = shell.n_abort;  r0 = shell.n_rollback;
        send(f, beats, bad, 8, stall_at, stall);
        collect(g, k);
        if (shell.n_rollback - r0 != exp_rb) fail($sformatf("%s: %0d rollbacks, want %0d", what, shell.n_rollback - r0, exp_rb));
        n_rb_exp += exp_rb;
        if (g != 0) fail($sformatf("%s: %0d intact orders from a failed datagram", what, g));
        if (shell.n_abort - a0 > nfire) fail($sformatf("%s: %0d aborts for one datagram", what, shell.n_abort - a0));
        if (!may_fire && shell.n_abort != a0) fail($sformatf("%s: an abort, but the firing message never arrived", what));
        tok += shell.n_abort - a0;
        n_aborts_exp += shell.n_abort - a0;
    endtask

    int t_dec0;
    // dgram ids: an injected 'C' takes its id only in a cycle where tr_rx and tr_tx take none (its id is idc)
    int n_inj_defer = 0, n_inj_forced = 0;  bit forcing = 0;
    // collision probes: a 'C' at the head (b_left == 0) in a cycle where the core is ready and tr_rx takes the
    // marker's id / tr_tx takes the order's id at its first beat: the injection must wait (id_may)
    bit hit_mk = 0, hit_tx = 0;
    always @(posedge clk) if (!rst && shell.inj_v && shell.b_left == 0 && shell.c_ready) begin
        if (shell.u_rx.mk == 2'd1) hit_mk = 1;
        if (shell.u_tx.go && shell.u_tx.w == 4'd0) hit_tx = 1;
    end
    always @(posedge clk) if (!rst) begin
        if (shell.inj_id_req & (shell.rx_id_req | shell.tx_id_req)) fail("an injected 'C' took a dgram id in the same cycle as RX / TX");
        if (shell.inj_v & (shell.b_left == 0) & (shell.rx_id_may | shell.tx_id_may)) begin
            if (forcing) n_inj_forced++; else n_inj_defer++;
        end
    end
    always @(posedge clk) if (!rst && 8'(shell.u_rx.wp - shell.u_rx.rp) > 128)
        fail($sformatf("RX buffer holds %0d entries (> 128)", 8'(shell.u_rx.wp - shell.u_rx.rp)));
`ifdef DBG
    always @(posedge clk) begin
        if (shell.u_rx.spec_go) $display("dbg %0t spec_go sq %0d", $time, shell.u_rx.sq_ctr);
        if (shell.u_rx.sp_close) $display("dbg %0t sp_close sq %0d bad %b", $time, shell.u_rx.sp_sq, shell.u_rx.sp_bad);
        if (rb_valid & shell.u_rx.b == 8) $display("dbg %0t b8 cand %b md %b err %h ulen_ok %b tl_ok %b count %0d ovf %b used %0d last %b",
            $time, shell.u_rx.cand, shell.u_rx.is_md, shell.u_rx.err, shell.u_rx.ulen_ok, shell.u_rx.tl_ok, shell.u_rx.count,
            shell.u_rx.ovf, shell.u_rx.used, rb_last);
        if (rb_valid & rb_last) $display("dbg %0t last beat b=%0d user %b cand %b spec %b", $time, shell.u_rx.b, rb_user, shell.u_rx.cand, shell.u_rx.spec);
    end
`endif
    // ---------------- test ----------------
    initial begin
        bit [31:0] v;  int g, k;
        repeat (20) @(posedge clk);
        rst = 0;  urst = 0;
        repeat (300) @(posedge clk);
        wr(12'hE18, 1000);
        wr(12'hE3C, 50);                      // ack timeout 50 us: a stuck outstanding order would show
        for (int s = 0; s < 4; s++) begin
            wr(12'hE40 + 32 * s, 10100);  wr(12'hE44 + 32 * s, 5);  wr(12'hE48 + 32 * s, 10);
            wr(12'hE4C + 32 * s, 100000);  wr(12'hE50 + 32 * s, 1);
        end
        repeat (500) @(posedge clk);
        begin bq_t m[$]; for (int s = 0; s < 4; s++) m.push_back(quiet(s)); md(m); end
        collect(g, k);
        if (g + k != 0) fail("quiet tops fired");

        good_fire(0, "first good");

        // ---- bad FCS, 1 message: the order is never sent intact ----
        begin bq_t m[$]; m.push_back(fire(0)); bad_dgram(md_f(m, md_seq), 0, 1, 0, 1, "1 msg, bad FCS", 1); end
        good_fire(0, "after 1 msg bad FCS (same seq again, no gap)");

        // ---- bad FCS, 4 messages, the 'Q' first: started early, killed on the wire ----
        begin
            bq_t m[$]; m.push_back(fire(0)); m.push_back(quiet(1)); m.push_back(quiet(2)); m.push_back(quiet(3));
            bad_dgram(md_f(m, md_seq), 0, 1, 0, 1, "4 msg, Q first, bad FCS", 1);
            if (n_killed == 0) fail("4 msg, Q first, bad FCS: the order was not started early and killed");
        end
        good_fire(0, "after 4 msg bad FCS");
        // ---- bad FCS, 4 messages, the 'Q' second ----
        begin
            bq_t m[$]; m.push_back(quiet(1)); m.push_back(fire(0)); m.push_back(quiet(2)); m.push_back(quiet(3));
            bad_dgram(md_f(m, md_seq), 0, 1, 0, 1, "4 msg, Q second, bad FCS", 1);
        end
        good_fire(0, "after 4 msg Q second bad FCS");

        // ---- truncation after every beat count, good and bad FCS on the cut beat ----
        for (int cut = 1; cut <= 23; cut++)
            for (int bad = 0; bad < 2; bad++) begin
                automatic bq_t m[$];
                m.push_back(fire(0)); m.push_back(quiet(1)); m.push_back(quiet(2)); m.push_back(quiet(3));
                // the 'Q' is complete with beat 11 (12 beats); a cut before beat 5 is not a datagram to us at all;
                // the header is released on beat 8 unless that is the last beat: from 10 beats on, a rollback
                bad_dgram(md_f(m, md_seq), cut, bad, 0, cut >= 12, $sformatf("cut at %0d beats, %s FCS", cut, bad ? "bad" : "good"),
                          cut >= 10);
                good_fire(0, $sformatf("after a cut at %0d beats", cut));
            end

        // ---- back to back: failed then good, good then failed (no idle beat between) ----
        begin
            bq_t m[$], m2[$];  int a0 = shell.n_abort;
            m.push_back(fire(0)); m.push_back(quiet(1)); m.push_back(quiet(2)); m.push_back(quiet(3));
            m2.push_back(fire(1));
            send(md_f(m, md_seq), 0, 1, 0);                  // fails (bad FCS), seq not advanced
            send(md_f(m2, md_seq), 0, 0, 8);  md_seq += 1;     // good, same seq
            collect(g, k, 1);
            if (g != 1) fail($sformatf("back to back, failed then good: %0d intact orders, want 1", g));
            tok += 1 + (shell.n_abort - a0);  n_aborts_exp += shell.n_abort - a0;  n_rb_exp++;
            if (shell.n_abort - a0 != 1) fail("back to back, failed then good: the first order not aborted");
            ack(tok, 1);  #2000;
            a0 = shell.n_abort;
            m = {};  m.push_back(fire(1)); m.push_back(quiet(0)); m.push_back(quiet(2)); m.push_back(quiet(3));
            m2 = {}; m2.push_back(fire(2));
            send(md_f(m, md_seq), 0, 0, 0);  md_seq += 4;      // good
            send(md_f(m2, md_seq), 0, 1, 8);                   // fails
            collect(g, k, 1);
            if (g != 1) fail($sformatf("back to back, good then failed: %0d intact orders, want 1", g));
            tok += 1;  ack(tok, 1);  #2000;
            tok += shell.n_abort - a0;  n_aborts_exp += shell.n_abort - a0;  n_rb_exp++;
            good_fire(2, "after back to back");
        end

        // ---- an order pending on a frame that stalls: dropped after TMO cycles (aux 3), even though
        //      the frame then ends good ----
        begin
            bq_t m[$];  int a0 = shell.n_abort;
            m.push_back(fire(3));
            for (int i = 0; i < 15; i++) m.push_back(quiet(i % 3));
            send(md_f(m, md_seq), 0, 0, 8, 30, 6000);  md_seq += 16;   // 6000 idle cycles before beat 30
            collect(g, k);
            if (g + k != 0) fail("stalled frame: the pending order went out");
            if (shell.n_abort - a0 != 1) fail("stalled frame: the pending order was not dropped");
            tok += 1;  n_aborts_exp += 1;
            good_fire(3, "after the stalled frame");
        end

        // ---- B1 / B2: sweep over (message count, trigger position), bad and good FCS: a bad datagram never
        //      lets an intact order out; a good one sends exactly one (none killed). Plus two firing symbols
        //      in one datagram (both aborted / both sent). ----
        begin
            int cnts[7] = '{1, 2, 3, 4, 8, 16, 40};
            int k0 = n_killed;
            foreach (cnts[ci]) begin
                automatic int n;
                automatic int poss[$];
                n = cnts[ci];
                poss = '{0};  if (n > 1) poss.push_back(1);  if (n > 3) poss.push_back(n / 2);  if (n > 2) poss.push_back(n - 1);
                foreach (poss[pi]) for (int bad = 1; bad >= 0; bad--) begin
                    automatic bq_t m[$];
                    for (int i = 0; i < n; i++) begin
                        if (i == poss[pi]) m.push_back(fire(0));
                        else m.push_back(quiet(1 + i % 3));
                    end
                    if (bad) bad_dgram(md_f(m, md_seq), 0, 1, 0, 1, $sformatf("sweep %0d msg, Q at %0d, bad FCS", n, poss[pi]), 1);
                    else begin
                        md(m);
                        collect(g, k, 0);
                        tok++;
                        if (g != 1 || k != 0) fail($sformatf("sweep %0d msg, Q at %0d, good: %0d intact / %0d killed", n, poss[pi], g, k));
                        ack(tok, 0);  #2000;
                    end
                end
            end
            $display("sweep: %0d orders killed on the wire", n_killed - k0);
            // two symbols fire in one datagram (Q sym 0 at 0, Q sym 1 at 2 of 4): bad, then good
            begin
                automatic bq_t m[$];
                m.push_back(fire(0)); m.push_back(quiet(2)); m.push_back(fire(1)); m.push_back(quiet(3));
                bad_dgram(md_f(m, md_seq), 0, 1, 0, 1, "two symbols, bad FCS", 1, -1, 0, 2);
                md(m);
                collect(g, k);
                if (g != 2 || k != 0) fail($sformatf("two symbols, good: %0d intact / %0d killed", g, k));
                tok += 2;  ack(tok - 1, 0);  ack(tok, 1);  #2000;
            end
        end

        drain_log();                          // keep the 4096-record log FIFO from overflowing (RTL core: 32 orders killed on the wire vs 17 with HLS)
        // ---- B6: an OE fill with a bad FCS changes nothing (OE responses are held until the FCS) ----
        begin
            automatic bq_t pl = hdr(16'h454F, 1, oe_seq, 1);
            automatic bq_t e;
            automatic bit [127:0] p0 = shell.c_pos;  automatic int f0 = shell.n_fills;
            e.push_back("E"); e.push_back("B"); e.push_back("R"); e.push_back(0); putle(e, 0, 2); putle(e, 100, 2);
            putle(e, 9999, 4); putle(e, 10094, 4); putle(e, 7, 4); putle(e, 5, 4); putle(e, 9, 4); putle(e, 0, 4);
            foreach (e[i]) pl.push_back(e[i]);
            send(udp_frame(16'd9000, 16'd9200, pl), 0, 1);           // bad FCS; oe_seq not advanced
            #3000;
            if (shell.c_pos !== p0 || shell.n_fills != f0) fail("an OE fill with a bad FCS moved the position");
        end

        // ---- B9: KILL engaged while a speculative order is pending: dropped (aux 4), the core gets its 'C';
        //      the frame then ends good ----
        begin
            automatic bq_t m[$];  int a0 = shell.n_abort;
            m.push_back(fire(3));
            for (int i = 0; i < 15; i++) m.push_back(quiet(i % 3));
            fork
                begin send(md_f(m, md_seq), 0, 0, 8, 30, 1500);  md_seq += 16; end
                begin repeat (200) @(posedge clk);  wr(12'hE10, 1); end
            join
            collect(g, k);
            if (g + k != 0) fail("KILL while pending: the order went out");
            if (shell.n_abort - a0 != 1) fail("KILL while pending: not one abort");
            tok += 1;  n_aborts_exp += 1;  n_kill_ab++;
            begin automatic bq_t q[$]; for (int s = 0; s < 4; s++) q.push_back(quiet(s)); md(q); end   // nothing to fire
            #4000;                                  // the core has applied the quiet tops (HLS: ~13 cycles a 'Q')
            wr(12'hE10, 0);
            collect(g, k);
            if (g + k != 0) fail("KILL release fired");
            good_fire(3, "after KILL while pending");
        end

        // ---- stub/core dep: an order fired by a parameter write while a speculative datagram's verdict is still
        //      pending carries that datagram's dep, even if a synthetic 'C' (an OE input, dep 0) reached the
        //      core in between. The datagram ends in trailing bytes after its messages, stalled: its sym-0 order
        //      starts early and is killed (pending at its last beat), the 'C' goes in during the stall, then an
        //      edge write makes sym 1 fire on the pending top; the frame then ends with a bad FCS ----
        begin
            automatic bq_t m[$], f;  int a0 = shell.n_abort, r0 = shell.n_rollback;
            m.push_back(fire(0));  m.push_back(msg_q(1, 10090, 20, 10098, 30));   // sym 1 fires once edge <= 2
            f = md_f(m, md_seq);
            repeat (24) f.push_back(8'h00);                                       // trailing bytes: beats 16..18
            fork
                send(f, 0, 1, 8, 16, 3000);                                       // stall before beat 16
                begin repeat (1500) @(posedge clk);  wr(12'hE44 + 32 * 1, 2); end
            join
            collect(g, k);
            if (g != 0) fail($sformatf("param-write order on a pending top: %0d intact orders from a failed datagram", g));
            if (shell.n_abort - a0 != 2) fail($sformatf("param-write order on a pending top: %0d aborts, want 2", shell.n_abort - a0));
            if (shell.n_rollback - r0 != 1) fail("param-write order on a pending top: no rollback");
            tok += shell.n_abort - a0;  n_aborts_exp += shell.n_abort - a0;  n_rb_exp++;
            wr(12'hE44 + 32 * 1, 5);  #2000;
            good_fire(0, "after the param-write order on a pending top");
        end

        // ---- RX buffer full (the core stalled): a speculative datagram that starts with room for its marker
        //      only overflows and is rolled back (E_RX_OVF, 0x0121); one that starts with < 2 free entries is not
        //      speculative (held, dropped); the buffer never holds more than 128 (checked every cycle) ----
        begin
            automatic bq_t q40[$], q1[$], q2[$];  int r0, d0;
            for (int i = 0; i < 40; i++) q40.push_back(quiet(1 + i % 3));
            q1.push_back(quiet(1));  q2.push_back(quiet(2));  q2.push_back(quiet(3));
            for (int ph = 0; ph < 2; ph++) begin
                r0 = shell.n_rollback;  d0 = shell.n_drop;
                force shell.e_pop = 1'b0;
                forever begin
                    automatic int u = 8'(shell.u_rx.wp - shell.u_rx.rp);
                    if (u >= (ph ? 126 : 123)) break;
                    // 40-message fills, then 1-message ones (+2 entries) to 123; a 2-message one (+3) to 126: every
                    // fill datagram fits (a 1-message one started at 125 would itself overflow)
                    if (u < 80) md(q40); else if (u == 123) md(q2); else md(q1);
                end
                send(md_f(q40, md_seq), 0, 0, 8);           // phase 0: spec, overflows; phase 1: held, dropped
                send(md_f(q1, md_seq), 0, 0, 8);            // phase 0: no room at all, dropped; phase 1: fits (held)
                if (ph) md_seq += 1;
                #2000;
                release shell.e_pop;
                #40000;                                     // the core works through the backlog
                if (shell.n_rollback - r0 != (ph ? 0 : 1))
                    fail($sformatf("buffer full, phase %0d: %0d rollbacks, want %0d", ph, shell.n_rollback - r0, ph ? 0 : 1));
                if (shell.n_drop - d0 != 2 - ph) fail($sformatf("buffer full, phase %0d: %0d drops, want %0d", ph, shell.n_drop - d0, 2 - ph));
                n_rb_exp += shell.n_rollback - r0;
                collect(g, k);
                if (g + k != 0) fail("buffer full: an order from quiet tops");
                good_fire(0, $sformatf("after the full buffer, phase %0d", ph));
            end
        end

        drain_log();                          // keep the 4096-record log FIFO from overflowing (RTL core: 32 orders killed on the wire vs 17 with HLS)
        // ---- injection deferral: (a) tr_rx's id_may forced high for a while, so a 'C' waits while datagrams flow
        //      past it, then goes in; (b) back-to-back bad / good datagrams, so the 'C' of each abort meets the
        //      next frame's id cycles for real. Ids and the 'C' order are checked on the whole log at the end ----
        begin
            automatic bq_t m[$], m1[$];  int a0;
            forcing = 1;  force shell.rx_id_may = 1'b1;
            m.push_back(fire(0));
            bad_dgram(md_f(m, md_seq), 0, 1, 0, 1, "deferred C: bad FCS", 1);
            if (shell.inj_v !== 1'b1) fail("deferred C: no 'C' waiting");
            good_fire(1, "deferred C: a datagram past the waiting 'C'");
            release shell.rx_id_may;  forcing = 0;
            #2000;
            if (shell.inj_v !== 1'b0) fail("deferred C: the 'C' did not go in after the release");
            good_fire(0, "after the deferred C");
            for (int i = 0; i < 20; i++) begin
                m = {};  m.push_back(fire(i % 2));  m1 = {};  m1.push_back(quiet(2 + i % 2));
                a0 = shell.n_abort;
                send(md_f(m, md_seq), 0, 1, i % 4);           // bad, then 0..3 idle cycles
                send(md_f(m1, md_seq), 0, 0, 8);  md_seq += 1;
                collect(g, k);
                if (g != 0) fail("back-to-back deferral: an intact order from a failed datagram");
                tok += shell.n_abort - a0;  n_aborts_exp += shell.n_abort - a0;  n_rb_exp++;
            end
            #5000;
            good_fire(0, "after the back-to-back deferral stream");
            good_fire(1, "after the back-to-back deferral stream");
        end

        // ---- id collisions (review of 922edcb): (A) a 'C' waits across a failed frame's marker cycle: a 1-message
        //      datagram with trailing bytes stalls; its order starts early and is killed during the stall ('C');
        //      the core takes input only in marker cycles (c_ready forced to mk == 1), so the 'C' is at the head,
        //      the core ready, exactly when the marker takes its id. (B) a 'C' waits across an order's first beat
        //      with the MAC holding ready low: the core takes input only in the cycle tr_tx takes the order's id.
        //      In both, the injection must wait (no id taken twice; checked every cycle and on the whole log) ----
        begin
            automatic bq_t m[$], f;  int a0, r0;
            // (A)
            a0 = shell.n_abort;  r0 = shell.n_rollback;
            m = {};  m.push_back(fire(0));
            f = md_f(m, md_seq);  repeat (24) f.push_back(8'h00);          // trailing bytes: beats 12..14
            fork
                send(f, 0, 1, 8, 12, 3000);                                 // stall before beat 12, then bad FCS
                begin
                    @(posedge clk iff (shell.c_acc && shell.c_msg[7:0] == "Q"));
                    force shell.c_ready = shell.u_rx.mk == 2'd1;
                end
            join
            repeat (20) @(posedge clk);
            if (!hit_mk) fail("collision (A): no 'C' at the head in a marker cycle");
            release shell.c_ready;
            collect(g, k);
            if (g != 0) fail("collision (A): an intact order");
            tok += shell.n_abort - a0;  n_aborts_exp += shell.n_abort - a0;  n_rb_exp += shell.n_rollback - r0;
            if (shell.n_abort - a0 != 1 || shell.n_rollback - r0 != 1) fail("collision (A): not one abort and one rollback");
            good_fire(0, "after collision (A)");
            // (B): a good, stalled datagram (Q sym 0 fires, Q sym 1 near); sym 0's order is killed in the stall ('C'),
            //      the core is then shut (c_ready 0), an edge write fires sym 1 (pending top, early start), the MAC
            //      holds ready low at its first beat, then the core takes input only in tr_tx's id cycle
            a0 = shell.n_abort;  r0 = shell.n_rollback;
            m = {};  m.push_back(fire(0));  m.push_back(msg_q(1, 10090, 20, 10098, 30));
            f = md_f(m, md_seq);  repeat (24) f.push_back(8'h00);          // trailing bytes: beats 16..18
            fork
                begin send(f, 0, 0, 8, 16, 4000);  md_seq += 2; end        // stall before beat 16, then good
                begin
                    @(posedge clk iff (shell.c_acc && shell.c_msg[7:0] == "Q" && shell.c_msg[47:32] == 1));
                    force shell.c_ready = 1'b0;
                    @(posedge clk iff shell.inj_v);                          // sym 0 killed: its 'C' waits
                    force ot_ready = 1'b0;
                    wr(12'hE44 + 32 * 1, 2);                                 // sym 1 fires
                    @(posedge clk iff (shell.u_tx.busy && shell.u_tx.w == 4'd0));
                    repeat (50) @(posedge clk);                              // first beat held, the 'C' waiting
                    force shell.c_ready = shell.u_tx.go & (shell.u_tx.w == 4'd0);
                    release ot_ready;
                    repeat (40) @(posedge clk);
                end
            join
            if (!hit_tx) fail("collision (B): no 'C' at the head in tr_tx's id cycle");
            release shell.c_ready;
            collect(g, k);
            if (g != 0) fail($sformatf("collision (B): %0d intact orders on a pending top", g));
            tok += shell.n_abort - a0;  n_aborts_exp += shell.n_abort - a0;
            if (shell.n_abort - a0 != 2 || shell.n_rollback != r0) fail($sformatf("collision (B): %0d aborts (want 2), %0d rollbacks (want 0)",
                                                                             shell.n_abort - a0, shell.n_rollback - r0));
            wr(12'hE44 + 32 * 1, 5);  #2000;
            good_fire(0, "after collision (B)");
            good_fire(1, "after collision (B)");
        end

        // ---- late verdict: the order started early (its datagram <= 6 beats from the end), then the frame
        //      stalls; on its last beat the verdict is still pending, so it is killed although the datagram
        //      then ends good (no rollback); the core gets its 'C' ----
        begin
            automatic bq_t m[$];  int a0 = shell.n_abort, r0 = shell.n_rollback;
            m.push_back(fire(2)); m.push_back(quiet(0)); m.push_back(quiet(1)); m.push_back(quiet(3));
            send(md_f(m, md_seq), 0, 0, 8, 21, 60);  md_seq += 4;     // 60 idle cycles before beat 21
            collect(g, k);
            if (g != 0 || k != 1) fail($sformatf("late verdict: %0d intact, %0d killed; want 0 / 1", g, k));
            if (shell.n_rollback != r0) fail("late verdict: a rollback for a good datagram");
            tok += 1;  n_aborts_exp += shell.n_abort - a0;
            if (shell.n_abort - a0 != 1) fail("late verdict: not one abort");
            good_fire(2, "after the late verdict");
        end

        // ---- the rollback marker clears the tops: a failed datagram carries a 'Q' that does not fire under
        //      the current parameters; a parameter write that makes it fire must find the top unknown ----
        begin
            automatic bq_t m[$];
            m.push_back(msg_q(1, 10090, 20, 10098, 30));        // ask 10098: fires once edge <= 2
            bad_dgram(md_f(m, md_seq), 0, 1, 1, 0, "near top, bad FCS", 1);
            wr(12'hE44 + 32 * 1, 2);                            // edge 2 on symbol 1: re-evaluated
            collect(g, k);
            if (g + k != 0) fail("a parameter write fired on the top of a failed datagram (no rollback marker?)");
            wr(12'hE44 + 32 * 1, 5);
            #2000;
            good_fire(1, "after the near-top rollback");
        end

        // ---- no timeout anywhere: every aborted order got its 'C' ----
        #100000;                              // > 50 us ack timeout
        drain_log();
        begin
            int n_ab[5] = '{0, 0, 0, 0, 0}, n_rb = 0, n_h3 = 0, n_vc = 0, n_tmo = 0, n_gap = 0;
            foreach (logq[i]) begin
                rec_t x = logq[i];
                if (x[79:72] == 8'h30 && x[111:96] == 16'h0122) n_ab[x[226:224]]++;
                if (x[79:72] == 8'h30 && x[111:96] == 16'h0121) n_rb++;
                if (x[79:72] == 8'h30 && x[111:96] == 16'h0003) n_tmo++;
                if (x[79:72] == 8'h30 && x[111:96] == 16'h0118) n_gap++;
                if (x[79:72] == 8'h05 && x[111:96] == 16'h0003) n_h3++;
                if (x[79:72] == 8'h01 && x[263:256] == "C" && x[271:264] == "V") n_vc++;
            end
            $display("log: %0d records; 0x0121 rollbacks %0d, 0x0122 aborts dropped %0d / killed %0d / timeout %0d, header code 3 %0d, 'C' 'V' %0d",
                     logq.size(), n_rb, n_ab[1], n_ab[2], n_ab[3], n_h3, n_vc);
            $display("orders: %0d intact, %0d killed on the wire; aborts %0d", n_good, n_killed, n_aborts_exp);
            if (n_rb != n_rb_exp) fail($sformatf("%0d rollback records, want %0d", n_rb, n_rb_exp));
            if (n_ab[4] != n_kill_ab) fail($sformatf("%0d KILL drops, want %0d", n_ab[4], n_kill_ab));
            if (n_ab[1] + n_ab[2] + n_ab[3] + n_ab[4] != n_aborts_exp) fail($sformatf("%0d abort records, want %0d", n_ab[1] + n_ab[2] + n_ab[3] + n_ab[4], n_aborts_exp));
            if (n_ab[2] != n_killed) fail($sformatf("%0d killed records, %0d killed frames", n_ab[2], n_killed));
            if (n_ab[3] != 1) fail($sformatf("%0d timeout drops, want 1", n_ab[3]));
            if (n_h3 != n_rb_exp + n_aborts_exp) fail($sformatf("%0d synthetic header records, want %0d markers + %0d cancels", n_h3, n_rb_exp, n_aborts_exp));
            if (n_vc != n_aborts_exp) fail($sformatf("%0d synthetic 'C's in the log, want %0d", n_vc, n_aborts_exp));
            if (n_tmo != 0) fail($sformatf("%0d order timeouts", n_tmo));
            if (n_gap != 0) fail($sformatf("%0d MD seq gaps (a failed datagram must not advance the seq)", n_gap));
            // no record was lost anywhere in the run (the counts above are only meaningful then; the RTL core fires
            // more orders before the frame ends: 32 killed on the wire against 17 with the HLS core)
            begin bit [31:0] drops; rd(12'hE08, drops); if (drops != 0) fail($sformatf("LOG_DROPS %0d", drops)); end
            if (n_ab[1] == 0 || n_ab[2] == 0) fail("not both abort kinds (dropped, killed) covered");
            // datagram structure: every input message record (0x04 / 0x01) belongs to the datagram of the last
            // header record (0x05 code 1 / 3) and comes right after it or its other messages, `count` of them
            // (header byte 2); nothing (no injected 'C') in the middle of a datagram
            begin
                int cur_id = -1, left = 0, nbad = 0;
                foreach (logq[i]) begin
                    rec_t x = logq[i];
                    if (x[79:72] == 8'h05 && (x[111:96] == 1 || x[111:96] == 3)) begin
                        // only a rollback marker (synthetic, magic MD) may cut a datagram short
                        if (left != 0 && !(x[111:96] == 3 && x[271:256] == 16'h444D) && nbad++ < 5) $display("  rec %0d: header of dgram %0d with %0d messages of dgram %0d still due", i, x[127:112], left, cur_id);
                        cur_id = x[127:112];  left = x[279:272];
                    end else if (x[79:72] == 8'h04 || x[79:72] == 8'h01) begin
                        if ((x[127:112] != cur_id || left == 0) && nbad++ < 5)
                            $display("  rec %0d: message of dgram %0d, current %0d with %0d due", i, x[127:112], cur_id, left);
                        left--;
                    end
                end
                if (nbad) fail($sformatf("log: %0d datagram structure errors (interleaved input records)", nbad));
            end
            // every dgram id taken (header records 0x05 code 1 in / 2 out / 3 synthetic) exactly once, 1..N without
            // a gap; the synthetic 'C's reach the core in the order of their 0x0122 records (same tokens)
            begin
                bit seen [int];  int mx = 0, ndup = 0;  int ab_tok[$], c_tok[$];
                foreach (logq[i]) begin
                    rec_t x = logq[i];
                    if (x[79:72] == 8'h05) begin
                        if (seen.exists(x[127:112])) ndup++;
                        seen[x[127:112]] = 1;  if (x[127:112] > mx) mx = x[127:112];
                    end
                    if (x[79:72] == 8'h30 && x[111:96] == 16'h0122) ab_tok.push_back(x[351:320]);
                    if (x[79:72] == 8'h01 && x[263:256] == "C" && x[271:264] == "V") c_tok.push_back(x[351:320]);
                end
                for (int d = 1; d <= mx; d++) if (!seen.exists(d)) $display("  dgram id %0d: no header record", d);
                if (ndup || seen.size() != mx) fail($sformatf("dgram ids: %0d duplicates, %0d distinct, max %0d", ndup, seen.size(), mx));
                if (ab_tok != c_tok) fail("synthetic 'C' tokens not in the order of the abort records");
                $display("dgram ids: %0d, 1..%0d each once; %0d synthetic 'C's in abort order; injection deferred %0d cycles (+%0d forced)",
                         seen.size(), mx, c_tok.size(), n_inj_defer, n_inj_forced);
                if (n_inj_forced == 0) fail("the forced injection deferral never happened");
            end
        end
        repeat (2 * 4096 + 200) @(posedge clk);
        rd(12'hFD4, v);  if (v != n_rb_exp) fail($sformatf("SPEC_ROLLBACKS %0d, want %0d", v, n_rb_exp));
        rd(12'hFD8, v);  if (v != n_aborts_exp) fail($sformatf("SPEC_ABORTS %0d, want %0d", v, n_aborts_exp));
        rd(12'hED0, v);  if (v != n_good + n_killed) fail($sformatf("ORDERS %0d, want %0d frames", v, n_good + n_killed));
        rd(12'hEF8, v);  if (v != n_good) fail($sformatf("T2T_COUNT %0d, want %0d (killed frames excluded)", v, n_good));

        if (errors == 0) $display("TEST PASSED");
        else $display("TEST FAILED (%0d errors)", errors);
        $finish;
    end
    initial begin #20ms; $display("TEST FAILED (timeout)"); $finish; end
endmodule
