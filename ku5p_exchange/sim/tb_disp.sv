// tb_disp: ex_disp (per-symbol engine dispatcher, doc/symeng.md) with random inputs and engine back-pressure.
// Checks:
//   - each engine receives exactly what the routing rule sends it, in input order:
//       'O' / 'X' (OE) and 'B' / 'H' (CTRL) with sym < 4 -> sym % 2;
//       CLEAR 'K' / snapshot 'S' (CTRL) -> both;
//       anything else -> engine 0;
//   - 0 added cycles: a single-engine word accepted while its engine has nothing pending and is ready reaches the
//     engine in the same cycle;
//   - nothing lost or duplicated; the FIFOs drain at the end.
`timescale 1ns/1ps
module tb_disp;
    parameter int SEED = 1, N = 20000;
    reg clk = 0; always #3.2 clk = ~clk;
    reg rst = 1;
    int unsigned seed = SEED;
    function automatic int unsigned rnd(int unsigned n); rnd = $urandom(seed) % n; seed = seed * 1103515245 + 12345; endfunction

    reg e_valid = 0;  reg [287:0] e_data = 0;  wire e_ready;
    wire [1:0] q_valid;  wire [575:0] q_data;  reg [1:0] q_ready = 0;
    ex_disp #(.NENG(2)) dut (.clk(clk), .rst(rst), .e_valid(e_valid), .e_data(e_data), .e_ready(e_ready),
        .q_valid(q_valid), .q_data(q_data), .q_ready(q_ready));

    typedef bit [287:0] w_t;
    w_t exp_q [2][$];
    int err = 0, nin = 0, nout [2] = '{0, 0}, nbyp = 0, nbc = 0;
    task automatic fail(string s); begin if (err < 20) $display("FAIL %s (t %0t)", s, $time); err++; end endtask
    function automatic w_t mk(int i);
        w_t w = 0;
        int x = rnd(100);
        bit ctrl = x >= 85;
        bit [7:0] t;
        bit [15:0] sym = rnd(10) < 8 ? rnd(4) : 4 + rnd(70000);
        if (ctrl) case (rnd(5)) 0: t = "K"; 1: t = "S"; 2: t = "B"; 3: t = "H"; default: t = "Z"; endcase
        else case (rnd(10)) 0: t = "Q"; 1: t = "T"; default: t = rnd(2) ? "O" : "X"; endcase
        w[7:0] = t;  w[47:32] = sym;  w[257:256] = ctrl;  w[127:96] = i;
        return w;
    endfunction
    function automatic int route(w_t w);   // -1 = both
        bit ctrl = w[257:256] == 1;
        bit [7:0] t = w[7:0];
        if (ctrl && (t == "K" || t == "S")) return -1;
        if ((ctrl ? (t == "B" || t == "H") : (t == "O" || t == "X")) && w[47:32] < 4) return w[32] ? 1 : 0;
        return 0;
    endfunction

    // inputs: e_valid at random (the tap may drop it), a new word after each acceptance
    int i = 0;
    always @(posedge clk) if (!rst) begin
        if (e_valid && e_ready) begin
            int r = route(e_data);
            nin++;
            // 0 cycles: a single-engine word with nothing pending for its engine, which is ready, must go now
            if (r >= 0 && exp_q[r].size() == 0 && q_ready[r]) begin
                if (!(q_valid[r] && q_data[288*r +: 288] == e_data)) fail($sformatf("word %0d not passed to engine %0d in its cycle", e_data[127:96], r));
                else nbyp++;
            end
            if (r < 0) nbc++;
            for (int e = 0; e < 2; e++) if (r < 0 || r == e) exp_q[e].push_back(e_data);
            i++;
            e_data <= mk(i);
        end
        e_valid <= i < N && rnd(10) < 7;
        q_ready <= {rnd(10) < (i < N / 2 ? 6 : 9), rnd(10) < (i < N / 2 ? 4 : 9)};
        // engines (same block: the input of this cycle is queued first, so a same-cycle word is expected)
        for (int e = 0; e < 2; e++) if (q_valid[e] && q_ready[e]) begin
        w_t x;
        if (exp_q[e].size() == 0) fail($sformatf("engine %0d got word %0d, expected nothing", e, q_data[288*e + 96 +: 32]));
        else begin
            x = exp_q[e].pop_front();
            if (q_data[288*e +: 288] != x) fail($sformatf("engine %0d got word %0d, want %0d", e, q_data[288*e + 96 +: 32], x[127:96]));
        end
        nout[e]++;
        end
    end

    initial begin
        e_data = mk(0);
        repeat (5) @(posedge clk);  rst = 0;
        wait (i >= N);
        repeat (2000) @(posedge clk);
        for (int e = 0; e < 2; e++) if (exp_q[e].size()) fail($sformatf("engine %0d: %0d words never delivered", e, exp_q[e].size()));
        $display("seed %0d: %0d words in (%0d broadcast), engine 0 / 1 got %0d / %0d, %0d checked as same-cycle; errors %0d",
                 SEED, nin, nbc, nout[0], nout[1], nbyp, err);
        if (err == 0) $display("PASS disp (TEST PASSED)"); else $display("FAIL disp (TEST FAILED)");
        $finish;
    end
endmodule
