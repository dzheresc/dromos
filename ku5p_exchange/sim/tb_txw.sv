`timescale 1ps/1ps
// ex_txw (128-bit lane TX crossing + combinational half-select): frames of 1..170 beats written 2 beats per core cycle
// (with ex_tx's word-0 hole), random writer gaps, lane clock at +-PPM, random reader stalls: every 64-bit beat, keep,
// tlast exact and in order, no extra or missing beat. +PPM= (default 200), +N= frames (default 3000), +SEED=.
module tb_txw;
    int PPM = 200, N = 3000, SEED = 1;
    real hl = 3200.0;
    reg cclk = 0, lclk = 0, crst = 1, lrst = 1;
    initial begin void'($value$plusargs("PPM=%d", PPM)); void'($value$plusargs("N=%d", N)); void'($value$plusargs("SEED=%d", SEED));
                  hl = 3200.0 / (1.0 + PPM * 1.0e-6); end
    always #3200 cclk = ~cclk;
    initial begin #1370; forever #(hl) lclk = ~lclk; end
    reg [127:0] sd = 0; reg [15:0] sk = 0; reg sv = 0, sl = 0; wire sr;
    wire [63:0] md; wire [7:0] mk; wire mv, ml, mu; reg mr = 0;
    ex_txw #(.DEPTH(2048)) dut (.s_clk(cclk), .s_rst(crst), .s_tdata(sd), .s_tkeep(sk), .s_tvalid(sv), .s_tready(sr), .s_tlast(sl),
        .m_clk(lclk), .m_rst(lrst), .m_tdata(md), .m_tkeep(mk), .m_tvalid(mv), .m_tready(mr), .m_tlast(ml), .m_tuser(mu));
    // expected beats
    bit [63:0] ed[$]; bit [7:0] ek[$]; bit el[$];
    int nerr = 0, nbeats = 0, nfr = 0;
    always @(posedge lclk) begin
        mr <= ($urandom_range(0, 9) != 0);
        if (mv && mr) begin
            if (ed.size() == 0) begin nerr++; if (nerr < 6) $display("FAIL extra beat %h", md); end
            else begin
                bit [63:0] d; bit [7:0] k; bit l;  d = ed.pop_front(); k = ek.pop_front(); l = el.pop_front();
                if (md !== d || mk !== k || ml !== l || mu !== 1'b0) begin nerr++; if (nerr < 6) $display("FAIL beat %0d: got %h/%h/%b/%b want %h/%h/%b", nbeats, md, mk, ml, mu, d, k, l); end
                nbeats++;  if (ml) nfr++;
            end
        end
    end
    task automatic frame(input int nb, input int fno);
        bit [63:0] b[$]; bit [7:0] lk;
        lk = 8'hFF >> $urandom_range(0, 7);
        for (int i = 0; i < nb; i++) begin b.push_back({16'(fno), 16'(nb), 32'(i)}); ed.push_back(b[i]); ek.push_back(i == nb - 1 ? lk : 8'hFF); el.push_back(i == nb - 1); end
        for (int w = 0; 2 * w < nb; w++) begin
            sv <= 1;  sd <= {(2 * w + 1 < nb) ? b[2 * w + 1] : 64'd0, b[2 * w]};
            sk <= {(2 * w + 1 < nb) ? ((2 * w + 1 == nb - 1) ? lk : 8'hFF) : 8'h00, (2 * w == nb - 1) ? lk : 8'hFF};
            sl <= (2 * w + 2 >= nb);
            @(posedge cclk); while (!sr) @(posedge cclk);
            sv <= 0;
            if (w == 0) @(posedge cclk);                       // ex_tx's word-0 hole
            else if ($urandom_range(0, 19) == 0) repeat ($urandom_range(1, 5)) @(posedge cclk);
        end
    endtask
    initial begin
        #1; begin process p = process::self(); p.srandom(SEED); end
        repeat (20) @(posedge cclk); crst = 0; lrst = 0; repeat (40) @(posedge cclk);
        for (int f = 0; f < N; f++) begin
            frame($urandom_range(0, 3) == 0 ? $urandom_range(1, 13) : $urandom_range(8, 170), f);
            repeat ($urandom_range(0, 6)) @(posedge cclk);
        end
        repeat (5000) @(posedge cclk);
        if (ed.size() != 0) begin nerr++; $display("FAIL %0d beats never came out", ed.size()); end
        $display("%s txw: ppm %0d seed %0d: %0d frames, %0d beats exact, errors %0d", nerr == 0 ? "PASS" : "FAIL", PPM, SEED, nfr, nbeats, nerr);
        $finish;
    end
endmodule
