// tb_earb: ex_earb (per-symbol engine output arbiter, doc/symeng.md) with two stub engines.
// Each stub engine is ONE sequential writer across its three streams, in the HLS engine's write order (review-am B1):
//   an order: OE 'A', then per fill OE 'E' (resting), OE 'E' (aggressor), MD 'E'; then MD 'A' / 'Q'; sometimes a log
//     record; 1..7 fills, so an OE run is up to 15 words (last on the final OE word of the input);
//   CLEAR (both engines, at the same input position of their own streams): per resting order OE 'C' 'K' (tagged [278])
//     and MD 'X' (tagged [259]), own symbols ascending; MD 'Q's (tagged); then, as the HLS writes them with its one-deep
//     hold: the CLEAR-done log record (0x20 code 1, aux = its count), the OE epoch beat ([261], last), the MD epoch
//     beat ([258], last);
//   snapshot: MD 'Q's tagged [257] for its own symbols, last on the final one.
// DEPTH = each stream's output buffering, as the engine's AXI-Stream register slices: 2 = register_mode=both (the
// engine, default), 1 = one register, 0 = no buffer (a write blocks until it is taken). With DEPTH 0 the CLEAR must
// deadlock (ex_earb holds the CLEAR-done record until both epoch beats are out, which the engine writes after it):
// the TB then passes only if it detects that deadlock (EXPECT_DEADLOCK = 1), which proves the slices are needed.
// The tap side back-pressures at random, with long stretches (up to 40 cycles) of no ready.
// Checks:
//   - every engine word comes out exactly once, in its engine's order; ONE epoch beat per stream per CLEAR, when both
//     engines have reached theirs;
//   - OE (review-am B1): never idle while an engine offers a non-epoch word; round-robin hold: an engine's offered word
//     waits at most 1 transfer of the other engine (bound 1, review-am);
//   - MD: an event is never interleaved with another engine's words; CLEAR: from its first tagged word to the epoch only
//     tagged words, keys ('X' < 'Q', sym) ascending, last = 0 except the epoch beat;
//   - snapshot: one contiguous run of 4 'Q's, symbols 0..3, last only on the 4th;
//   - log: every record once, except ONE CLEAR-done record per CLEAR with the summed aux, after both epoch beats;
//   - no deadlock (no transfer for 3000 cycles while words are pending), unless EXPECT_DEADLOCK.
// (The CLEAR `last` clearing on MD is exercised here only: on the real engines a CLEAR's 'X' / 'Q' never carry last.)
`timescale 1ns/1ps
module tb_earb;
    parameter int SEED = 1, NSCRIPT = 3000, DEPTH = 2, EXPECT_DEADLOCK = 0, TMAX = 2000000;
    reg clk = 0; always #3.2 clk = ~clk;
    reg rst = 1;
    int unsigned seed = SEED;
    function automatic int unsigned rnd(int unsigned n); rnd = $urandom(seed) % n; seed = seed * 1103515245 + 12345; endfunction

    // ---------------- scripts: per engine one ordered list of (stream, word) ----------------
    typedef bit [511:0] w_t;                                 // OE 280 / MD 264 / log 512 bits, zero-extended
    typedef struct { int s; w_t w; } it_t;                   // s: 0 OE, 1 MD, 2 log
    it_t scr [2][$];
    w_t oe_x [2][$], md_x [2][$], lg_x [2][$];               // expected per engine and stream
    int ns [2][3];
    int nclr = 0, nsnap = 0;
    function automatic w_t ow(int e, bit [7:0] t, int sym, int sess, bit last, bit clr, bit ep);
        w_t w = 0;  w[7:0] = t;  w[47:32] = sym;  w[71:64] = e;  w[127:96] = ns[e][0]++;
        w[259:256] = sess;  w[260] = last;  w[261] = ep;  w[278] = clr;
        if (ep) w[255:0] = 0;
        return w;
    endfunction
    function automatic w_t mw(int e, bit [7:0] t, int sym, bit last, bit snap, bit clr, bit ep);
        w_t w = 0;  w[7:0] = t;  w[47:32] = sym;  w[71:64] = e;  w[127:96] = ns[e][1]++;
        w[256] = last;  w[257] = snap;  w[258] = ep;  w[259] = clr;
        if (ep) w[255:0] = 0;
        return w;
    endfunction
    function automatic w_t lw(int e, bit [7:0] kind, bit [15:0] code, bit [31:0] aux);
        w_t w = 0;  w[71:64] = 1;  w[79:72] = kind;  w[111:96] = code;  w[255:224] = aux;  w[263:256] = e;  w[319:288] = ns[e][2]++;
        return w;
    endfunction
    task automatic put(int e, int s, w_t w);
        it_t it;  it.s = s;  it.w = w;  scr[e].push_back(it);
        if (s == 0) oe_x[e].push_back(w); else if (s == 1) md_x[e].push_back(w); else lg_x[e].push_back(w);
    endtask
    // one order input: OE 'A', per fill OE 'E' 'E' + MD 'E', then MD 'A' (rests) and 'Q'
    task automatic order(int e);
        int k = rnd(4) == 0 ? 1 + rnd(7) : rnd(2), sym = e + 2 * rnd(2);
        bit rest = rnd(2);
        int sess = rnd(16);
        put(e, 0, ow(e, "A", sym, sess, k == 0, 0, 0));
        for (int i = 0; i < k; i++) begin
            put(e, 0, ow(e, "E", sym, rnd(16), 0, 0, 0));
            put(e, 0, ow(e, "E", sym, sess, i == k - 1, 0, 0));
            put(e, 1, mw(e, "E", sym, 0, 0, 0, 0));
        end
        if (rest) put(e, 1, mw(e, "A", sym, 0, 0, 0, 0));
        put(e, 1, mw(e, "Q", sym, 1, 0, 0, 0));
        if (rnd(5) == 0) put(e, 2, lw(e, 8'h20, 16'd2 + rnd(3), rnd(1000)));
    endtask
    task automatic clear(int e);
        int n = 0;  bit had [4];
        for (int s = e; s < 4; s += 2) begin
            int c = rnd(3) == 0 ? 0 : rnd(5);                // sometimes an engine with an empty book
            had[s] = c != 0;
            for (int i = 0; i < c; i++) begin
                put(e, 0, ow(e, "C", s, rnd(16), 0, 1, 0));
                put(e, 1, mw(e, "X", s, 0, 0, 1, 0));
                n++;
            end
        end
        for (int s = e; s < 4; s += 2) if (had[s]) put(e, 1, mw(e, "Q", s, 0, 0, 1, 0));
        put(e, 2, lw(e, 8'h20, 16'd1, n));                  // the HLS writes the CLEAR-done record first,
        put(e, 0, ow(e, 0, 0, 0, 1, 0, 1));                   // then out_flush: the OE epoch beat,
        put(e, 1, mw(e, 0, 0, 1, 0, 0, 1));                   // then the MD epoch beat
    endtask
    task automatic snap(int e);
        put(e, 1, mw(e, "Q", e, 0, 1, 0, 0));
        put(e, 1, mw(e, "Q", e + 2, 1, 1, 0, 0));
    endtask
    initial begin
        for (int i = 0; i < NSCRIPT; i++) begin
            int kind = rnd(100);
            if (kind < 3) begin clear(0); clear(1); nclr++; end
            else if (kind < 6) begin snap(0); snap(1); nsnap++; end
            else order(rnd(2));
        end
    end

    // ---------------- stub engines: one writer each, DEPTH-deep output per stream ----------------
    wire [1:0] o_r, m_r, l_r;
    reg  [1:0] o_v, m_v, l_v;
    reg  [559:0] o_d;  reg [527:0] m_d;  reg [1023:0] l_d;
    wire eo_v, em_v, el_v;  wire [279:0] eo_d;  wire [263:0] em_d;  wire [511:0] el_d;
    reg  eo_r = 0, em_r = 0, el_r = 0;
    ex_earb #(.NENG(2)) dut (.clk(clk), .rst(rst),
        .o_v(o_v), .o_d(o_d), .o_r(o_r), .eo_v(eo_v), .eo_d(eo_d), .eo_r(eo_r),
        .m_v(m_v), .m_d(m_d), .m_r(m_r), .em_v(em_v), .em_d(em_d), .em_r(em_r),
        .l_v(l_v), .l_d(l_d), .l_r(l_r), .el_v(el_v), .el_d(el_d), .el_r(el_r));
    w_t buf_q [2][3][$];                                      // per engine, per stream: words written, not yet taken
    bit blocked [2];                                          // DEPTH 0: the writer waits until its word is taken
    int bp_o = 0, bp_m = 0, bp_l = 0;                         // back-pressure stretches
    longint cyc = 0, last_xfer = 0;
    initial begin o_v = 0; m_v = 0; l_v = 0; o_d = 0; m_d = 0; l_d = 0; end
    always @(posedge clk) if (!rst) begin
        cyc++;
        if ((eo_v && eo_r) || (em_v && em_r) || (el_v && el_r)) last_xfer = cyc;
        for (int e = 0; e < 2; e++) begin
            if (o_v[e] && o_r[e]) void'(buf_q[e][0].pop_front());
            if (m_v[e] && m_r[e]) void'(buf_q[e][1].pop_front());
            if (l_v[e] && l_r[e]) void'(buf_q[e][2].pop_front());
            if (blocked[e] && buf_q[e][0].size() == 0 && buf_q[e][1].size() == 0 && buf_q[e][2].size() == 0) blocked[e] = 0;
            // the writer: one item per cycle (sometimes a compute gap), if its stream has room
            if (!blocked[e] && scr[e].size() && rnd(10) < 8) begin
                automatic int s = scr[e][0].s;
                if (buf_q[e][s].size() < (DEPTH == 0 ? 1 : DEPTH)) begin
                    buf_q[e][s].push_back(scr[e][0].w);
                    void'(scr[e].pop_front());
                    if (DEPTH == 0) blocked[e] = 1;
                end
            end
        end
        // the offered words for the next cycle: the head of each buffer (nonblocking, after this edge's pops and pushes)
        for (int e = 0; e < 2; e++) begin
            o_v[e] <= buf_q[e][0].size() > 0;  o_d[280*e +: 280] <= buf_q[e][0].size() ? buf_q[e][0][0][279:0] : '0;
            m_v[e] <= buf_q[e][1].size() > 0;  m_d[264*e +: 264] <= buf_q[e][1].size() ? buf_q[e][1][0][263:0] : '0;
            l_v[e] <= buf_q[e][2].size() > 0;  l_d[512*e +: 512] <= buf_q[e][2].size() ? buf_q[e][2][0] : '0;
        end
        // back-pressure: mostly ready, sometimes a stretch of up to 40 cycles without ready
        if (bp_o) bp_o--; else if (rnd(100) < 3) bp_o = 1 + rnd(40);
        if (bp_m) bp_m--; else if (rnd(100) < 3) bp_m = 1 + rnd(40);
        if (bp_l) bp_l--; else if (rnd(100) < 3) bp_l = 1 + rnd(40);
        eo_r <= bp_o == 0 && rnd(10) < 9;  em_r <= bp_m == 0 && rnd(10) < 9;  el_r <= bp_l == 0 && rnd(10) < 9;
    end

    // ---------------- checks ----------------
    int err = 0, no = 0, nm = 0, nl = 0, nep_o = 0, nep_m = 0, nclr_l = 0, nsn = 0;
    task automatic fail(string s); begin if (err < 20) $display("FAIL %s (t %0t)", s, $time); err++; end endtask
    // hold (review-am): transfers of the other engine while an engine's offered non-epoch OE word waits; bound 1
    int ohold [2] = '{0, 0}, ohold_max = 0;
    always @(posedge clk) if (!rst) for (int e = 0; e < 2; e++) begin
        if (o_v[e] && !o_d[280*e + 261] && !o_r[e]) begin
            if (eo_v && eo_r) ohold[e]++;
            if (ohold[e] > ohold_max) ohold_max = ohold[e];
        end else ohold[e] = 0;
    end
    // OE
    always @(posedge clk) if (!rst) begin
        if (!eo_v && ((o_v[0] && !o_d[261]) || (o_v[1] && !o_d[541]))) fail("OE arbiter idle while an engine offers a word (B1)");
        if (eo_v && eo_r) begin
            w_t w = eo_d;
            no++;
            if (w[261]) begin
                if (!w[260]) fail("OE epoch beat without last");
                for (int e = 0; e < 2; e++)
                    if (oe_x[e].size() == 0 || !oe_x[e][0][261]) fail($sformatf("OE epoch beat out, engine %0d not at its epoch", e));
                    else void'(oe_x[e].pop_front());
                nep_o++;
            end else begin
                int e = w[71:64];
                w_t x;
                if (e > 1 || oe_x[e].size() == 0) fail($sformatf("OE word from engine %0d unexpected", e));
                else begin
                    x = oe_x[e].pop_front();             // CLEAR 'C' 'K' words pass like any OE word: engine order
                    if (w !== x) fail($sformatf("OE engine %0d word seq %0d out, want seq %0d", e, w[127:96], x[127:96]));
                end
            end
        end
    end
    // MD
    bit m_in_clr = 0;  int m_last_key = -1;  int m_ev = -1;  int snap_n = 0;
    always @(posedge clk) if (!rst) begin
        if (em_v && em_r) begin
            w_t w = em_d;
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
                w_t x;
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
                    if (x[257]) begin
                        if (snap_n == 0 && m_ev >= 0) fail("snapshot inside an MD event");
                        if (int'(w[47:32]) != snap_n) fail($sformatf("snapshot 'Q' sym %0d at position %0d", w[47:32], snap_n));
                        if (w[256] != (snap_n == 3)) fail($sformatf("snapshot 'Q' %0d last %0d", snap_n, w[256]));
                        x[256] = w[256];
                        snap_n = snap_n == 3 ? 0 : snap_n + 1;
                        if (snap_n == 0) nsn++;
                    end else begin
                        if (snap_n != 0) fail("an MD word inside the snapshot run");
                        if (!x[259]) begin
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
    always @(posedge clk) if (!rst) begin
        if (el_v && el_r) begin
            w_t w = el_d;
            nl++;
            if (w[79:72] == 8'h20 && w[111:96] == 16'd1) begin
                w_t a, b;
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
                w_t x;
                if (e > 1 || lg_x[e].size() == 0) fail("log record unexpected");
                else begin x = lg_x[e].pop_front(); if (w !== x) fail($sformatf("log engine %0d seq %0d, want %0d", e, w[319:288], x[319:288])); end
            end
        end
    end

    bit dl_clr = 0;
    initial begin
        int dl;
        repeat (5) @(posedge clk);  rst = 0;
        dl = 0;
        while (1) begin
            @(posedge clk);
            if (scr[0].size() == 0 && scr[1].size() == 0 && oe_x[0].size() == 0 && oe_x[1].size() == 0 &&
                md_x[0].size() == 0 && md_x[1].size() == 0 && lg_x[0].size() == 0 && lg_x[1].size() == 0) break;
            if (cyc - last_xfer > 3000) begin dl = 1; break; end
            if (cyc > TMAX) begin fail("time out"); break; end
        end
        if (dl) begin
            $display("deadlock: no transfer for 3000 cycles; engine 0 / 1 next script items: stream %0d / %0d (0 OE, 1 MD, 2 log), DEPTH %0d",
                     scr[0].size() ? scr[0][0].s : -1, scr[1].size() ? scr[1][0].s : -1, DEPTH);
            for (int e = 0; e < 2; e++) begin
                if (buf_q[e][2].size()) $display("  engine %0d: log word held: kind %h code %0d%s", e, buf_q[e][2][0][79:72], buf_q[e][2][0][111:96],
                                                 buf_q[e][2][0][79:72] == 8'h20 && buf_q[e][2][0][111:96] == 1 ? " (CLEAR-done)" : "");
                if (buf_q[e][0].size()) $display("  engine %0d: OE word held: '%s'%s", e, buf_q[e][0][0][7:0], buf_q[e][0][0][261] ? " (epoch beat)" : "");
                if (buf_q[e][1].size()) $display("  engine %0d: MD word held: '%s'%s", e, buf_q[e][1][0][7:0], buf_q[e][1][0][258] ? " (epoch beat)" : "");
                // the expected cause: an engine blocked on its CLEAR-done record, which ex_earb holds for the epoch beats
                if (buf_q[e][2].size() && buf_q[e][2][0][79:72] == 8'h20 && buf_q[e][2][0][111:96] == 1) dl_clr = 1;
            end
            // (review-am nit) the deadlock must be the CLEAR-done hold: some engine holds its CLEAR-done record unsent (the
            // other engine may be stuck behind it, e.g. on a held MD 'Q' that waits for the first engine's MD)
            if (EXPECT_DEADLOCK && !dl_clr) fail("deadlock, but no engine holds a CLEAR-done record");
            if (!EXPECT_DEADLOCK) fail("deadlock");
        end else if (EXPECT_DEADLOCK) fail($sformatf("no deadlock with DEPTH %0d (expected: the CLEAR-done hold needs the output slices)", DEPTH));
        if (!dl) begin
            if (nep_o != nclr || nep_m != nclr || nclr_l != nclr) fail($sformatf("%0d CLEARs: %0d OE / %0d MD epoch beats, %0d CLEAR-done", nclr, nep_o, nep_m, nclr_l));
            if (nsn != nsnap) fail($sformatf("%0d snapshots, %0d snapshot runs out", nsnap, nsn));
        end
        if (ohold_max > 1) fail($sformatf("hold %0d > 1 transfer (round-robin)", ohold_max));
        $display("seed %0d depth %0d: OE %0d, MD %0d, log %0d words out; %0d CLEARs, %0d snapshots; OE hold max %0d; errors %0d",
                 SEED, DEPTH, no, nm, nl, nclr, nsnap, ohold_max, err);
        if (err == 0) $display("PASS earb (TEST PASSED)"); else $display("FAIL earb (TEST FAILED)");
        $finish;
    end
endmodule
