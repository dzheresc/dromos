// From the PR #83 review-2 bench (tb_dif.sv), with a PASS / FAIL verdict. Two copies of the same tr_rx. X gets a random datagram stream with cut frames of 1..5 beats inserted
// between the datagrams; Y gets the same stream with idle cycles in their place. Entries and commit-side events
// must match every cycle; X may only add: a drop event and one frame-end record (zero header) per 5-beat cut frame
// that is addressed to us.
`timescale 1ns/1ps
module tb_rxdif;
    // one explicit random stream from SEED ($urandom / srandom in xsim gave the same cut pattern for every seed)
    integer rs = 1;
    function automatic int rr(input int n); rr = $unsigned($random(rs)) % (n + 1); endfunction
    reg clk = 0; always #2 clk = ~clk;
    reg rst = 1;
    reg [63:0] cyc = 0; always @(posedge clk) cyc <= cyc + 1;
    reg xv = 0, xl = 0, xu = 0, yv = 0, yl = 0, yu = 0; reg [63:0] xd = 0, yd = 0; reg [7:0] xk = 0, yk = 0;
    wire ev0, ev1; wire [272:0] ed0, ed1; wire iq0, iq1; reg [15:0] id0 = 1, id1 = 1;
    wire lp0, lp1; wire [511:0] lr0, lr1; wire [4:0] e0, e1; wire [5:0] n0, n1;
    always @(posedge clk) begin if (iq0) id0 <= id0 + 1; if (iq1) id1 <= id1 + 1; end
    tr_rx x (.clk(clk), .rst(rst), .now_cyc(cyc), .now_ns(cyc * 4), .s_valid(xv), .s_data(xd), .s_keep(xk), .s_last(xl), .s_user(xu),
        .e_valid(ev0), .e_data(ed0), .e_pop(ev0), .id_req(iq0), .id_in(id0), .lg_push(lp0), .lg_rec(lr0), .lg_room(1'b1),
        .ev_md(e0[0]), .ev_oe(e0[1]), .ev_drop(e0[2]), .ev_gap(e0[3]), .ev_epoch(e0[4]), .ev_nmsg(n0));
    tr_rx y (.clk(clk), .rst(rst), .now_cyc(cyc), .now_ns(cyc * 4), .s_valid(yv), .s_data(yd), .s_keep(yk), .s_last(yl), .s_user(yu),
        .e_valid(ev1), .e_data(ed1), .e_pop(ev1), .id_req(iq1), .id_in(id1), .lg_push(lp1), .lg_rec(lr1), .lg_room(1'b1),
        .ev_md(e1[0]), .ev_oe(e1[1]), .ev_drop(e1[2]), .ev_gap(e1[3]), .ev_epoch(e1[4]), .ev_nmsg(n1));
    int bad_ent = 0, bad_ev = 0, bad_rec = 0, nent = 0, nrecx = 0, nrecy = 0, xdrop = 0, xrec_extra = 0, bad_extra = 0;
    int ncut [1:5]; int ncut5_us = 0;
    bit pend5 = 0, pend5_d = 0;                // a 5-beat cut frame to us ended: X may drop now and log next
    bit [511:0] q[$];
    bit [511:0] h0, h1, me;
    always @(posedge clk) if (!rst) begin : chk
        if (ev0 !== ev1 || (ev0 && ed0 !== ed1)) begin bad_ent++; if (bad_ent < 4) $display("DIFF entry cyc %0d: X %b %h  Y %b %h", cyc, ev0, ed0[95:0], ev1, ed1[95:0]); end
        if ({e0[4:3], e0[1:0]} !== {e1[4:3], e1[1:0]} || n0 !== n1 || iq0 !== iq1) begin bad_ev++; if (bad_ev < 4) $display("DIFF event cyc %0d", cyc); end
        if (e0[2] !== e1[2]) begin
            if (e0[2] && !e1[2]) xdrop++; else begin bad_ev++; if (bad_ev < 4) $display("DIFF drop only in Y cyc %0d", cyc); end
        end
        if (ev0) nent++;
        if (lp1) begin nrecy++; q.push_back(lr1); end
        if (lp0) begin
            nrecx++;
            h0 = q.size() ? q[0] : '1;  h1 = q.size() ? q[q.size() - 1] : '1;  me = lr0;
            if (q.size() && h0[511:64] == me[511:64]) void'(q.pop_front());
            else if (q.size() && h1[511:64] == me[511:64]) void'(q.pop_back());
            else begin
                // an extra record in X: must be a frame-end record with a zero header
                xrec_extra++;
                if (xrec_extra < 3 && q.size()) $display("DBG cyc %0d qsize %0d lp1 %b xor %h", cyc, q.size(), lp1, q[0] ^ lr0);
                if (!(lr0[79:72] == 8'h30 && (lr0[111:96] == 16'h011B || lr0[111:96] == 16'h0112) && lr0[383:256] == 128'd0)) begin
                    bad_extra++; if (bad_extra < 4) $display("DIFF cyc %0d: extra X record kind %02x code %04x hdr %h", cyc, lr0[79:72], lr0[111:96], lr0[383:256]); end
            end
        end
    end
    byte unsigned fr[$];
    task automatic mk(input int dport, input int seq, input int ep, input int n, input int ts, input bit snap, input int magic);
        int ulen = 24 + 32 * n, tot = ulen + 20;
        fr = {8'h02,8'h4B,8'h37,8'h00,8'h00,8'h6E, 8'h02,8'h00,8'h00,8'h00,8'h00,8'h01, 8'h08,8'h00,
              8'h45,8'h00, tot[15:8], tot[7:0], 8'h00,8'h00, 8'h00,8'h00, 8'h40,8'd17, 8'h00,8'h00,
              8'd10,8'd20,8'd0,8'd2, 8'd10,8'd20,8'd0,8'd1,
              8'h23,8'h8C, dport[15:8], dport[7:0], ulen[15:8], ulen[7:0], 8'h00,8'h00,
              magic[7:0], magic[15:8], n[7:0], 8'h02, seq[7:0], seq[15:8], seq[23:16], seq[31:24], ep[7:0], {7'd0, snap},
              ts[7:0], ts[15:8], 8'h00,8'h00,8'h00,8'h00};
        for (int i = 0; i < n; i++) begin
            automatic int t = $random(rs);
            fr = {fr, 8'h51, 8'h00,8'h00,8'h00, 8'h00,8'h00,8'h00,8'h00, t[7:0], t[15:8], t[23:16], t[31:24]};
            for (int j = 12; j < 32; j++) fr.push_back($random(rs));
        end
        while (fr.size() < 60) fr.push_back(8'h00);
    endtask
    // nb beats of fr to X (and to Y unless only_x); bad: s_user on the last beat; then `gap` idle cycles (0 = the next beat follows at once)
    task automatic send(input int nb, input bit bad, input bit only_x, input int gap);
        for (int i = 0; i < nb; i++) begin
            @(negedge clk);
            xv = 1; xk = 0; xd = 0;
            for (int j = 0; j < 8; j++) if (8 * i + j < fr.size()) begin xd[8*j +: 8] = fr[8 * i + j]; xk[j] = 1; end
            xl = (i == nb - 1); xu = xl && bad;
            if (only_x) begin yv = 0; yl = 0; yu = 0; end else begin yv = 1; yk = xk; yd = xd; yl = xl; yu = xu; end
        end
        repeat (gap) begin @(negedge clk); xv = 0; xl = 0; xu = 0; yv = 0; yl = 0; yu = 0; end
    endtask
    int mseq = 1, mep = 1, oseq = 1, oep = 1, ots = 7;
    initial begin
        rs = `SEED;
        for (int i = 1; i <= 5; i++) ncut[i] = 0;
        repeat (5) @(negedge clk); rst = 0; repeat (3) @(negedge clk);
        for (int it = 0; it < `N; it++) begin
            automatic int r = rr(99), n = rr(3), g = rr(9) < 4 ? 0 : rr(12);
            automatic bit md = rr(9) < 6;
            automatic int magic = md ? 16'h444D : 16'h454F, seq, ep, ts;
            automatic bit bad = 0, snap = 0; automatic int dport = md ? 9100 : 9200;
            if (md) begin
                if (r < 4) mep = mep + 1;
                if (r >= 4 && r < 12) mseq = mseq + 1 + rr(5);
                if (r >= 18 && r < 22) snap = 1;
                seq = mseq; ep = mep; ts = 0;
            end else begin
                if (r < 5) oep = oep + 1;
                if (r >= 5 && r < 12) oseq = oseq + 1 + rr(4);
                if (r >= 12 && r < 20) oseq = oseq > 2 ? oseq - 1 : oseq;
                if (r >= 26 && r < 30) begin oseq = 1; ots = ots + rr(1); end
                seq = oseq; ep = oep; ts = ots;
            end
            if (r >= 90 && r < 94) bad = 1;
            if (r >= 94 && r < 96) magic = 16'h1234;
            if (r >= 98) dport = 9300;
            mk(dport, seq, ep, n, ts, snap, magic);
            send((fr.size() + 7) / 8, bad, 0, g);
            if (md) mseq = mseq + (snap ? 0 : n); else oseq = oseq + n;
            // a cut frame of 1..5 beats to X only, in about a third of the gaps (also right after the datagram: g == 0)
            if (rr(2) == 0) begin
                automatic int nb, us, g2;
                nb = 1 + rr(4);  us = rr(3) != 0;  g2 = rr(3) == 0 ? 0 : rr(8);
                mk(us ? (rr(1) ? 9100 : 9200) : 9300, $random(rs), rr(5), 1, 0, 0, 16'h444D);
                ncut[nb]++;  if (nb == 5 && us) ncut5_us++;
                send(nb, rr(3) != 0, 1, g2);
            end
        end
        @(negedge clk); xv = 0; yv = 0; xl = 0; yl = 0; repeat (40) @(negedge clk);
        $display("DIF seed %0d: %0d datagrams, %0d entries; cut frames of 1..5 beats: %0d %0d %0d %0d %0d (%0d five-beat ones to us)", `SEED, `N, nent, ncut[1], ncut[2], ncut[3], ncut[4], ncut[5], ncut5_us);
        $display("DIF    entry diffs %0d, event diffs %0d; records X %0d, Y %0d, Y records without a match in X %0d; extra X drops %0d, extra X records %0d (not a zero-header frame-end record: %0d)", bad_ent, bad_ev, nrecx, nrecy, q.size(), xdrop, xrec_extra, bad_extra);
        // ncut5_us > 0: a run with no 5-beat cut frame to us (too few datagrams) does not pass vacuously
        if (bad_ent == 0 && bad_ev == 0 && q.size() == 0 && bad_extra == 0 && xdrop == ncut5_us && xrec_extra == ncut5_us &&
            ncut5_us > 0 && ncut[1] > 0)
            $display("PASS");
        else if (ncut5_us == 0 || ncut[1] == 0) $display("FAIL: no 5-beat cut frame to us or no 1-beat cut frame (run more datagrams)");
        else $display("FAIL: differences between X (cut frames) and Y (idle)");
        $finish;
    end
endmodule
