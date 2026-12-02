// tr_rx (SPEC = 1) with random traffic and a slow, bursty reader (from the tx-k7-specfcs review bench): MD / OE,
// 0..40 messages, bad FCS, cut frames, bad lengths / counts, other ports, trailing bytes, bubbles, seq jumps,
// epoch changes. Invariants on the entry stream: the buffer never holds more than 128 entries; a datagram is
// complete, or (speculative, failed) followed by its rollback marker (header flags bit 6, one all-zero message);
// no marker without a failed speculative datagram; no header before the previous speculative datagram's verdict;
// flags bit 7 = dep[8]; one marker per failed speculative datagram. Run with sim/run_rxrand.sh [seeds].
// Mutants it kills: no room check for the marker at the speculative start; full = (used == D) for speculative
// frames; a message lost on the frame's last beat committed as good.
`timescale 1ns/1ps
module tb_rxrand;
    parameter int SEED = 1, NF = 4000, SLOW = 16;
    reg clk = 0; always #2 clk = ~clk;
    reg rst = 1;
    reg [63:0] cyc = 0; always @(posedge clk) cyc <= cyc + 1;
    reg s_valid = 0, s_last = 0, s_user = 0; reg [63:0] s_data = 0; reg [7:0] s_keep = 0;
    integer err = 0;
    task automatic fail(input string m); begin if (err < 12) $display("FAIL %s (cyc %0d)", m, cyc); err = err + 1; end endtask
    // new, SPEC = 1, slow reader
    wire sv; wire [281:0] sd; wire sid; reg [15:0] sidc = 1; reg spop_en = 0;
    wire sp_open, sp_close, sp_bad; wire [7:0] sp_sq;
    wire spop = sv & spop_en;
    always @(posedge clk) if (sid) sidc <= sidc + 1;
    tr_rx #(.SPEC(1)) un1 (.clk(clk), .rst(rst), .now_cyc(cyc), .now_ns(cyc*4), .s_valid(s_valid), .s_data(s_data), .s_keep(s_keep),
        .s_last(s_last), .s_user(s_user), .e_valid(sv), .e_data(sd), .e_pop(spop), .id_req(sid), .id_in(sidc),
        .lg_push(), .lg_rec(), .lg_room(1'b1), .ev_md(), .ev_oe(), .ev_drop(), .ev_gap(), .ev_epoch(), .ev_nmsg(),
        .sp_open(sp_open), .sp_close(sp_close), .sp_bad(sp_bad), .sp_sq(sp_sq), .sp_cur_v(), .sp_cur_sq(), .sp_left());
    int slowmode = 0;
    always @(posedge clk) begin
        if ($urandom_range(0, 1999) == 0) slowmode = $urandom_range(0, 3);
        spop_en <= (slowmode == 0 || SLOW == 1) ? ($urandom_range(0, 2) != 0) : slowmode == 1 ? ($urandom_range(0, 3) == 0) : ($urandom_range(0, SLOW-1) == 0);
    end
    // invariants on the SPEC = 1 stream
    bit [1:0] verdict [256];     // 0 none, 1 good, 2 bad
    int maxused = 0, nmk = 0, nbadspec = 0, nspec = 0;
    bit in_dg = 0, d_spec = 0, d_mk = 0; int d_cnt = 0, d_got = 0; bit [7:0] d_sq;
    wire [7:0] used = un1.wp - un1.rp;
    always @(posedge clk) if (!rst) begin
        if (used > 128) fail($sformatf("SPEC=1: buffer used %0d > 128", used));
        if (used > maxused) maxused = used;
        if (sp_open) begin verdict[sp_sq] = 0; nspec++; end
        if (sp_close) begin verdict[sp_sq] = sp_bad ? 2 : 1; if (sp_bad) nbadspec++; end
        if (spop) begin
            if (sd[272]) begin
                // previous datagram must be complete, or (failed speculative) followed by the marker
                if (in_dg) begin
                    if (d_mk && d_got != 1) fail("marker without its message");
                    if (d_spec && verdict[d_sq] == 2) begin if (!sd[262]) fail("failed speculative datagram not followed by the marker"); end
                    else if (d_got != d_cnt) fail($sformatf("datagram with %0d of %0d messages, next header not a marker (spec %0d verdict %0d)", d_got, d_cnt, d_spec, verdict[d_sq]));
                    if (d_spec && verdict[d_sq] == 0) fail("next header before the verdict");
                end
                if (sd[262]) begin nmk++; if (!(in_dg && d_spec && verdict[d_sq] == 2)) fail("marker without a failed speculative datagram"); end
                in_dg = 1; d_spec = sd[281]; d_sq = sd[280:273]; d_cnt = sd[21:16]; d_got = 0; d_mk = sd[262];
                if (sd[263] != sd[281]) fail("flags[7] != dep[8]");
            end else begin
                d_got++;
                if (!in_dg || d_got > d_cnt) fail("message beyond the count");
                if (d_mk && sd[255:0] != 0) fail("marker message not zero");
                if (!d_mk && sd[255:0] == 0) fail("zero message in a real datagram");
            end
        end
    end
    // ---------------- frames ----------------
    byte unsigned fr[$];
    int mdseq = 1, oeseq = 1, ep = 3;
    task automatic mk(input int port, input bit oe, input int seq, input int n, input int cntfield, input int ulen_adj);
        int ulen = 24 + 32 * n + ulen_adj, tot = ulen + 20;
        fr = {8'h02,8'h4B,8'h37,8'h00,8'h00,8'h6E, 8'h02,8'h00,8'h00,8'h00,8'h00,8'h01, 8'h08,8'h00,
              8'h45,8'h00, tot[15:8], tot[7:0], 8'h00,8'h00, 8'h40,8'h00, 8'h40, 8'd17, 8'h00,8'h00,
              8'd10,8'd20,8'd0,8'd2, 8'd10,8'd20,8'd0,8'd1,
              8'h23,8'h8C, port[15:8], port[7:0], ulen[15:8], ulen[7:0], 8'h00,8'h00,
              oe ? 8'h4F : 8'h4D, oe ? 8'h45 : 8'h44, cntfield[7:0], 8'h02, seq[7:0], seq[15:8], seq[23:16], seq[31:24],
              ep[7:0], 8'h00, 8'h11,8'h22,8'h33,8'h44,8'h55,8'h66};
        for (int i = 0; i < n; i++) for (int j = 0; j < 32; j++) fr.push_back(j == 0 ? "A" : j == 8 ? i + 1 : $urandom_range(1, 255));
    endtask
    task automatic send(input bit bad, input int cut, input int bubble);
        int nb = (fr.size() + 7) / 8;
        if (cut > 0 && cut < nb) nb = cut;
        for (int w = 0; w < nb; w++) begin
            if (bubble && $urandom_range(0, bubble) == 0) begin s_valid <= 0; @(posedge clk); end
            s_valid <= 1; s_last <= w == nb - 1; s_user <= (w == nb - 1) & bad; s_keep <= 8'hFF;
            for (int j = 0; j < 8; j++) s_data[8*j +: 8] <= (8*w + j < fr.size()) ? fr[8*w + j] : 8'h00;
            if (w == nb - 1 && cut <= 0 && fr.size() % 8 != 0) s_keep <= (1 << (fr.size() % 8)) - 1;
            @(posedge clk);
        end
        s_valid <= 0; s_last <= 0; s_user <= 0;
    endtask
    initial begin
        begin process p = process::self(); p.srandom(SEED); end
        repeat (5) @(posedge clk); rst <= 0; @(posedge clk);
        for (int f = 0; f < NF; f++) begin
            int r = $urandom_range(0, 99), n, port, cut = 0, adj = 0, cf; bit oe, bad = 0;
            oe = $urandom_range(0, 4) == 0;
            port = oe ? 9200 : 9100;
            n = r < 30 ? 1 : r < 50 ? 2 : r < 60 ? 4 : r < 65 ? 0 : r < 90 ? 40 : $urandom_range(1, 40);
            cf = n;
            r = $urandom_range(0, 99);
            if (r < 12) bad = 1;
            else if (r < 20) begin cut = $urandom_range(1, 6 + 4 * n + 2); bad = $urandom_range(0, 1); end
            else if (r < 23) adj = $urandom_range(0, 1) ? 8 : -8;
            else if (r < 25) cf = n + 1;
            else if (r < 27) port = 9000;
            else if (r < 29) begin for (int z = 0; z < 0; z++); end
            if ($urandom_range(0, 30) == 0) ep++;
            if (oe) begin mk(port, 1, oeseq + ($urandom_range(0, 40) == 0 ? 2 : 0), n, cf, adj); end
            else       begin mk(port, 0, mdseq + ($urandom_range(0, 40) == 0 ? 3 : 0), n, cf, adj); end
            if ($urandom_range(0, 20) == 0) repeat ($urandom_range(1, 24)) fr.push_back(8'h00);   // trailing padding
            send(bad, cut, $urandom_range(0, 9) == 0 ? 6 : 0);
            if (!bad && cut == 0 && adj == 0 && cf == n && port != 9000) begin if (oe) oeseq += n; else mdseq += n; end
            repeat ($urandom_range(0, 30) == 0 ? $urandom_range(20, 400) : $urandom_range(1, 5)) @(posedge clk);
        end
        slowmode = 0; repeat (3000) @(posedge clk);
        if (sv) fail("SPEC=1: entries left");
        $display("seed %0d: frames %0d, spec %0d, failed spec %0d, markers %0d, max used %0d, errors %0d", SEED, NF, nspec, nbadspec, nmk, maxused, err);
        if (nmk != nbadspec) begin $display("FAIL markers %0d != failed speculative %0d", nmk, nbadspec); err++; end
        if (err == 0) $display("TEST PASSED"); else $display("TEST FAILED");
        $finish;
    end
endmodule
