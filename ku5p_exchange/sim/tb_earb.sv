// tb_earb: ex_earb (per-symbol engine output arbiter, doc/symeng.md) with two stub engines.
// Each stub engine plays a random script on its three streams, following the HLS engine's conventions:
//   OE runs of 1..4 words (last on the final one), MD events of 1..4 words ('Q' last), log records;
//   CLEAR (both engines, at different points of their scripts): OE 'C' 'K' words tagged [278], own symbols ascending,
//     then the epoch beat ([261], last); MD 'X' words, then 'Q's (tagged [259]), then the epoch beat ([258], last);
//     log: the CLEAR-done record (0x20 code 1, aux = its count);
//   snapshot: MD 'Q's tagged [257], own symbols ascending, last on the final one.
// Words carry {engine, per-stream seq} in msg[71:64] / msg[127:96]. Valid gaps are random, but a word once offered
// stays offered until it is taken (AXI-Stream); the tap side back-pressures at random.
// Checks:
//   - every engine word comes out exactly once, in its engine's order; the epoch beats come out as ONE beat per
//     stream, when both engines have reached theirs;
//   - OE (review-am B1): the arbiter is never idle while an engine offers an untagged word (normal mode);
//   - MD: an event (up to its `last`) is never interleaved with another engine's words;
//   - CLEAR: from its first tagged word to the epoch beat only tagged words; OE keys (sym) ascending, MD ('X' < 'Q', sym)
//     ascending; `last` = 0 on all of them, `last` = 1 on the epoch beat;
//   - snapshot: one contiguous run of 4 'Q's, symbols 0..3, `last` only on the 4th;
//   - log: every record once, except ONE CLEAR-done record per CLEAR, with the summed aux, after both epoch beats.
`timescale 1ns/1ps
module tb_earb;
    parameter int SEED = 1, NSCRIPT = 3000;
    reg clk = 0; always #3.2 clk = ~clk;
    reg rst = 1;
    int unsigned seed = SEED;
    function automatic int unsigned rnd(int unsigned n); rnd = $urandom(seed) % n; seed = seed * 1103515245 + 12345; endfunction

    // ---------------- scripts ----------------
    typedef bit [279:0] ow_t;  typedef bit [263:0] mw_t;  typedef bit [511:0] lw_t;
    ow_t oq [2][$];  mw_t mq [2][$];  lw_t lq [2][$];       // to offer
    ow_t oe_x [2][$];  mw_t md_x [2][$];  lw_t lg_x [2][$]; // expected (copies)
    int ns [2][3];                                           // per engine, per stream seq
    int nclr = 0, nsnap = 0;
    function automatic ow_t ow(int e, bit [7:0] t, int sym, int sess, bit last, bit clr, bit ep);
        ow = 0;  ow[7:0] = t;  ow[47:32] = sym;  ow[71:64] = e;  ow[127:96] = ns[e][0]++;
        ow[259:256] = sess;  ow[260] = last;  ow[261] = ep;  ow[278] = clr;
        if (ep) ow[255:0] = 0;
    endfunction
    function automatic mw_t mw(int e, bit [7:0] t, int sym, bit last, bit snap, bit clr, bit ep);
        mw = 0;  mw[7:0] = t;  mw[47:32] = sym;  mw[71:64] = e;  mw[127:96] = ns[e][1]++;
        mw[256] = last;  mw[257] = snap;  mw[258] = ep;  mw[259] = clr;
        if (ep) mw[255:0] = 0;
    endfunction
    function automatic lw_t lw(int e, bit [7:0] kind, bit [15:0] code, bit [31:0] aux);
        lw = 0;  lw[71:64] = 1;  lw[79:72] = kind;  lw[111:96] = code;  lw[255:224] = aux;  lw[263:256] = e;  lw[319:288] = ns[e][2]++;
    endfunction
    task automatic put_o(int e, ow_t w); oq[e].push_back(w); oe_x[e].push_back(w); endtask
    task automatic put_m(int e, mw_t w); mq[e].push_back(w); md_x[e].push_back(w); endtask
    task automatic put_l(int e, lw_t w); lq[e].push_back(w); lg_x[e].push_back(w); endtask
    // normal traffic of one input: an OE run, maybe an MD event, maybe a log record
    task automatic normal(int e);
        int k, sym;
        sym = e + 2 * rnd(2);
        k = 1 + rnd(4);
        for (int i = 0; i < k; i++) begin bit [7:0] t; case (rnd(4)) 0: t = "A"; 1: t = "E"; 2: t = "C"; default: t = "J"; endcase
                put_o(e, ow(e, t, sym, rnd(16), i == k - 1, 0, 0)); end
        if (rnd(2)) begin
            k = 1 + rnd(4);
            for (int i = 0; i < k; i++) put_m(e, mw(e, i == k - 1 ? "Q" : "E", sym, i == k - 1, 0, 0, 0));
        end
        if (rnd(4) == 0) put_l(e, lw(e, 8'h20, 16'd2 + rnd(3), rnd(1000)));
    endtask
    task automatic clear(int e);
        int n = 0;  bit had [4];
        for (int s = e; s < 4; s += 2) begin
            int c = rnd(4);
            had[s] = c != 0;
            for (int i = 0; i < c; i++) begin
                put_o(e, ow(e, "C", s, rnd(16), 0, 1, 0));
                put_m(e, mw(e, "X", s, 0, 0, 1, 0));
                n++;
            end
        end
        for (int s = e; s < 4; s += 2) if (had[s]) put_m(e, mw(e, "Q", s, 0, 0, 1, 0));
        put_o(e, ow(e, 0, 0, 0, 1, 0, 1));
        put_m(e, mw(e, 0, 0, 1, 0, 0, 1));
        put_l(e, lw(e, 8'h20, 16'd1, n));
    endtask
    task automatic snap(int e);
        put_m(e, mw(e, "Q", e, 0, 1, 0, 0));
        put_m(e, mw(e, "Q", e + 2, 1, 1, 0, 0));
    endtask
    initial begin
        // both engines see the same broadcasts (CLEAR / snapshot) in the same order, after different amounts of traffic
        for (int i = 0; i < NSCRIPT; i++) begin
            int kind = rnd(100);
            if (kind < 3) begin clear(0); clear(1); nclr++; end
            else if (kind < 6) begin snap(0); snap(1); nsnap++; end
            else begin normal(rnd(2)); end
        end
    end

    // ---------------- stub engines: offer the scripts with gaps ----------------
    wire [1:0] o_r, m_r, l_r;
    reg  [1:0] o_v = 0, m_v = 0, l_v = 0;
    reg  [559:0] o_d = 0;  reg [527:0] m_d = 0;  reg [1023:0] l_d = 0;
    wire eo_v, em_v, el_v;  wire [279:0] eo_d;  wire [263:0] em_d;  wire [511:0] el_d;
    reg  eo_r = 0, em_r = 0, el_r = 0;
    ex_earb #(.NENG(2)) dut (.clk(clk), .rst(rst),
        .o_v(o_v), .o_d(o_d), .o_r(o_r), .eo_v(eo_v), .eo_d(eo_d), .eo_r(eo_r),
        .m_v(m_v), .m_d(m_d), .m_r(m_r), .em_v(em_v), .em_d(em_d), .em_r(em_r),
        .l_v(l_v), .l_d(l_d), .l_r(l_r), .el_v(el_v), .el_d(el_d), .el_r(el_r));
    always @(posedge clk) if (!rst) begin
        for (int e = 0; e < 2; e++) begin
            if (o_v[e] && o_r[e]) begin o_v[e] <= 0; void'(oq[e].pop_front()); end
            if (m_v[e] && m_r[e]) begin m_v[e] <= 0; void'(mq[e].pop_front()); end
            if (l_v[e] && l_r[e]) begin l_v[e] <= 0; void'(lq[e].pop_front()); end
        end
        // (re-)offer: the head of each queue, at random; a taken word is replaced by the next one at once or later
        for (int e = 0; e < 2; e++) begin
            if (!(o_v[e] && !o_r[e])) begin
                automatic int k = 0;   // (a word taken this cycle is already popped above)
                if (oq[e].size() > k && rnd(10) < 7) begin o_v[e] <= 1; o_d[280*e +: 280] <= oq[e][k]; end
            end
            if (!(m_v[e] && !m_r[e])) begin
                automatic int k = 0;   // (a word taken this cycle is already popped above)
                if (mq[e].size() > k && rnd(10) < 7) begin m_v[e] <= 1; m_d[264*e +: 264] <= mq[e][k]; end
            end
            if (!(l_v[e] && !l_r[e])) begin
                automatic int k = 0;   // (a word taken this cycle is already popped above)
                if (lq[e].size() > k && rnd(10) < 7) begin l_v[e] <= 1; l_d[512*e +: 512] <= lq[e][k]; end
            end
        end
        eo_r <= rnd(10) < 8;  em_r <= rnd(10) < 7;  el_r <= rnd(10) < 8;
    end

    // ---------------- checks ----------------
    int err = 0, no = 0, nm = 0, nl = 0, nep_o = 0, nep_m = 0, nclr_l = 0, nsn = 0, nidle = 0;
    task automatic fail(string s); begin if (err < 20) $display("FAIL %s (t %0t)", s, $time); err++; end endtask
    // sticky hold (review-am): transfers of the other engine while an engine's untagged OE head waits; bound 4
    int ohold [2] = '{0, 0}, ohold_max = 0;
    always @(posedge clk) if (!rst) for (int e = 0; e < 2; e++) begin
        if (o_v[e] && !o_d[280*e + 278] && !o_d[280*e + 261] && !o_r[e]) begin
            if (eo_v && eo_r) ohold[e]++;
            if (ohold[e] > ohold_max) ohold_max = ohold[e];
        end else ohold[e] = 0;
    end
    // OE
    bit o_in_clr = 0;  int o_last_key = -1;
    always @(posedge clk) if (!rst) begin
        // B1: never idle while an engine offers an untagged OE word (and no CLEAR merge is pending on both)
        if (!eo_v && ((o_v[0] && !o_d[278] && !o_d[261]) || (o_v[1] && !o_d[558] && !o_d[541]))) begin
            nidle++;  fail("OE arbiter idle while an engine offers an untagged word (B1)");
        end
        if (eo_v && eo_r) begin
            ow_t w = eo_d;
            no++;
            if (w[261]) begin
                if (!w[260]) fail("OE epoch beat without last");
                for (int e = 0; e < 2; e++)
                    if (oe_x[e].size() == 0 || !oe_x[e][0][261]) fail($sformatf("OE epoch beat out, engine %0d not at its epoch", e));
                    else void'(oe_x[e].pop_front());
                nep_o++;  o_in_clr = 0;  o_last_key = -1;
            end else begin
                int e = w[71:64];
                ow_t x;
                if (e > 1 || oe_x[e].size() == 0) begin fail($sformatf("OE word from engine %0d unexpected", e)); end
                else begin
                    x = oe_x[e].pop_front();
                    if (x[278]) begin                        // CLEAR word: last cleared, keys ascending
                        if (w[260]) fail("OE CLEAR word with last");
                        x[260] = 0;
                        if (int'(w[47:32]) < o_last_key) fail($sformatf("OE CLEAR sym %0d after %0d", w[47:32], o_last_key));
                        o_last_key = w[47:32];  o_in_clr = 1;
                    end else if (o_in_clr) fail("untagged OE word inside a CLEAR merge");
                    if (w !== x) fail($sformatf("OE engine %0d word seq %0d out, want seq %0d", e, w[127:96], x[127:96]));
                end
            end
        end
    end
    // MD
    bit m_in_clr = 0;  int m_last_key = -1;  int m_ev = -1;  int snap_n = 0, snap_sym = -1;
    always @(posedge clk) if (!rst) begin
        if (em_v && em_r) begin
            mw_t w = em_d;
            nm++;
            if (w[258]) begin
                if (!w[256]) fail("MD epoch beat without last");
                for (int e = 0; e < 2; e++)
                    if (md_x[e].size() == 0 || !md_x[e][0][258]) fail($sformatf("MD epoch beat out, engine %0d not at its epoch", e));
                    else void'(md_x[e].pop_front());
                nep_m++;  m_in_clr = 0;  m_last_key = -1;
                if (m_ev >= 0) fail("MD epoch inside an event");
            end else begin
                int e = w[71:64];
                mw_t x;
                if (e > 1 || md_x[e].size() == 0) fail($sformatf("MD word from engine %0d unexpected", e));
                else begin
                    x = md_x[e].pop_front();
                    if (x[259]) begin
                        int key = (w[7:0] == "Q") * 16 + w[47:32];
                        if (w[256]) fail("MD CLEAR word with last");
                        x[256] = 0;
                        if (key < m_last_key) fail($sformatf("MD CLEAR key %0d after %0d", key, m_last_key));
                        m_last_key = key;  m_in_clr = 1;
                    end else if (m_in_clr) fail("untagged MD word inside a CLEAR merge");
                    if (x[257]) begin                        // snapshot: one run of 4, symbols 0..3, last on the 4th
                        if (snap_n == 0 && m_ev >= 0) fail("snapshot inside an MD event");
                        if (int'(w[47:32]) != snap_n) fail($sformatf("snapshot 'Q' sym %0d at position %0d", w[47:32], snap_n));
                        if (w[256] != (snap_n == 3)) fail($sformatf("snapshot 'Q' %0d last %0d", snap_n, w[256]));
                        x[256] = w[256];
                        snap_n = snap_n == 3 ? 0 : snap_n + 1;
                        if (snap_n == 0) nsn++;
                    end else begin
                        if (snap_n != 0) fail("an MD word inside the snapshot run");
                        if (!x[259]) begin                    // normal event: atomic
                            if (m_ev >= 0 && m_ev != e) fail($sformatf("MD event of engine %0d interleaved with engine %0d", m_ev, e));
                            m_ev = w[256] ? -1 : e;
                        end
                    end
                    if (w !== x) fail($sformatf("MD engine %0d word seq %0d out, want seq %0d", e, w[127:96], x[127:96]));
                end
            end
        end
    end
    // log
    int pend_clr_o = 0, pend_clr_m = 0;
    always @(posedge clk) if (!rst) begin
        if (el_v && el_r) begin
            lw_t w = el_d;
            nl++;
            if (w[79:72] == 8'h20 && w[111:96] == 16'd1) begin
                lw_t a, b;
                if (lg_x[0].size() == 0 || lg_x[1].size() == 0 || lg_x[0][0][111:96] != 1 || lg_x[1][0][111:96] != 1 ||
                    lg_x[0][0][79:72] != 8'h20 || lg_x[1][0][79:72] != 8'h20) fail("CLEAR-done out, not both engines at theirs");
                else begin
                    a = lg_x[0].pop_front();  b = lg_x[1].pop_front();
                    if (w[255:224] != a[255:224] + b[255:224]) fail($sformatf("CLEAR-done aux %0d, want %0d + %0d", w[255:224], a[255:224], b[255:224]));
                end
                if (nep_o <= nclr_l || nep_m <= nclr_l) fail("CLEAR-done before both epoch beats");
                nclr_l++;
            end else begin
                int e = w[263:256];
                lw_t x;
                if (e > 1 || lg_x[e].size() == 0) fail("log record unexpected");
                else begin x = lg_x[e].pop_front(); if (w !== x) fail($sformatf("log engine %0d seq %0d, want %0d", e, w[319:288], x[319:288])); end
            end
        end
    end

    initial begin
        repeat (5) @(posedge clk);  rst = 0;
        repeat (NSCRIPT * 40) @(posedge clk);
        for (int e = 0; e < 2; e++) if (oe_x[e].size() || md_x[e].size() || lg_x[e].size())
            fail($sformatf("engine %0d: %0d OE / %0d MD / %0d log words never came out", e, oe_x[e].size(), md_x[e].size(), lg_x[e].size()));
        if (nep_o != nclr || nep_m != nclr || nclr_l != nclr) fail($sformatf("%0d CLEARs: %0d OE / %0d MD epoch beats, %0d CLEAR-done", nclr, nep_o, nep_m, nclr_l));
        if (ohold_max > 4) fail($sformatf("sticky hold %0d > 4 transfers (review-am)", ohold_max));
        $display("OE sticky hold max %0d transfers (bound 4)", ohold_max);
        if (nsn != nsnap) fail($sformatf("%0d snapshots, %0d snapshot runs out", nsnap, nsn));
        $display("seed %0d: OE %0d, MD %0d, log %0d words out; %0d CLEARs, %0d snapshots; errors %0d", SEED, no, nm, nl, nclr, nsnap, err);
        if (err == 0) $display("PASS earb (TEST PASSED)"); else $display("FAIL earb (TEST FAILED)");
        $finish;
    end
endmodule
