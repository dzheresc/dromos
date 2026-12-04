// review-am: tr_rx base (f3efb3c) vs k7-fcsrel (4e0d71f) side by side on one random stream (generator from tb_rxrand,
// plus back-to-back frames (0-cycle gap), frames ending on the header beats, bad FCS on 1-message frames, rst mid-frame).
// MODE 0: both readers always ready: entry sequences equal, every entry new <= base cycle, and every non-speculative
//         entry visible only after its frame's last beat (good FCS). MODE 1: one shared random reader: sequences equal.
`timescale 1ns/1ps
module tb_exsbs;
    parameter int SEED = 1, NF = 4000, MODE = 0, SPEC = 0;
    reg clk = 0; always #2 clk = ~clk;
    reg rst = 1;
    reg [63:0] cyc = 0; always @(posedge clk) cyc <= cyc + 1;
    reg s_valid = 0, s_last = 0, s_user = 0, s_first = 0; reg [63:0] s_data = 0; reg [7:0] s_keep = 0;
    integer err = 0;
    task automatic fail(input string m); begin if (err < 15) $display("FAIL %s (cyc %0d)", m, cyc); err = err + 1; end endtask
    reg pen = 1;
    int slowm = 0;  bit hold_rd = 0;
    always @(posedge clk) begin
        if ($urandom_range(0, 1999) == 0) slowm = $urandom_range(0, 3);
        pen <= hold_rd ? 1'b0 : (MODE == 0) ? 1'b1 : (MODE == 1) ? ($urandom_range(0, 2) != 0)
             : (slowm == 0) ? ($urandom_range(0, 2) != 0) : (slowm == 1) ? ($urandom_range(0, 3) == 0) : ($urandom_range(0, 15) == 0);   // MODE 2: slow, bursty reader (buffer full)
    end
    int maxusedb = 0, maxusedn = 0, n_hwr_ovf = 0, n_full_b4 = 0;
    always @(posedge clk) begin if (un.h_wr && un.ovf) n_hwr_ovf++; if (un.cand && un.ovf && un.h_ready) n_full_b4++; end
    always @(posedge clk) begin
        if (8'(ub.wp - ub.rp) > maxusedb) maxusedb = 8'(ub.wp - ub.rp);
        if (8'(un.wp - un.rp) > maxusedn) maxusedn = 8'(un.wp - un.rp);
    end
    wire bv, nv; wire [288:0] bd, nd;
    wire bpop = bv & pen, npop = nv & pen;
    ex_rx_base #(.LANE(2'd1), .FIRST_SYNC(1)) ub (.clk(clk), .rst(rst), .local_mac(48'h02_4B_37_00_00_6E), .local_ip({8'd10, 8'd20, 8'd0, 8'd1}),
        .s_valid(s_valid), .s_data(s_data), .s_keep(s_keep), .s_last(s_last), .s_user(s_user), .s_first(s_first), .s_ts(cyc),
        .e_valid(bv), .e_data(bd), .e_pop(bpop), .lg_push(), .lg_rec(), .lg_room(1'b1), .ev_frame(), .ev_dgram(), .ev_drop());
    ex_rx #(.LANE(2'd1), .FIRST_SYNC(1)) un (.clk(clk), .rst(rst), .local_mac(48'h02_4B_37_00_00_6E), .local_ip({8'd10, 8'd20, 8'd0, 8'd1}),
        .s_valid(s_valid), .s_data(s_data), .s_keep(s_keep), .s_last(s_last), .s_user(s_user), .s_first(s_first), .s_ts(cyc),
        .e_valid(nv), .e_data(nd), .e_pop(npop), .lg_push(), .lg_rec(), .lg_room(1'b1), .ev_frame(), .ev_dgram(), .ev_drop());
    always @(posedge clk) if (un.h_wr && un.first) $display("note: early header write in a first beat, cyc %0d abandon %0d", cyc, un.abandon);
    // release cycles: the cycle in which each entry first counts as committed (cp moved past it), per design
    longint relb[$], reln[$];
    bit [7:0] pcb = 0, pcn = 0;
    always @(posedge clk) begin
        if (rst) begin pcb = 0; pcn = 0; end
        else begin
            bit [7:0] cb = ub.cp, cn = un.cp;
            while (pcb != cb) begin relb.push_back(cyc); pcb = pcb + 1; end
            while (pcn != cn) begin reln.push_back(cyc); pcn = pcn + 1; end
        end
    end
    // captured entries with their cycle
    bit [288:0] be[$], ne[$]; longint bt[$], nt[$];
    longint lastq[$];  bit cur_good = 0;          // cycles of every good-FCS last beat
    int minrn = 99, ncmp = 0, nheld = 0, nhdr_early = 0, nrst = 0, minlead = 99, maxlead = -99;
    bit spec_dg = 0;            // the datagram being compared is speculative (base view)
    always @(posedge clk) if (!rst) begin
        if (bpop) begin be.push_back(bd); bt.push_back(cyc); end
        if (npop) begin ne.push_back(nd); nt.push_back(cyc); end
        if (ub.cm) lastq.push_back(cyc - 1);   // ex_rx base: cm the cycle after the good last beat   // the base's commit pulse comes the cycle after the frame's (good) last beat
        while (be.size() && ne.size()) begin
            bit [288:0] x = be.pop_front(), y = ne.pop_front(); longint tb_ = bt.pop_front(), tn = nt.pop_front();
            ncmp++;
            if (x !== y) fail($sformatf("entry %0d differs: base %h new %h", ncmp, x[288:240], y[288:240]));
            spec_dg = 0;        // speculative datagram or marker: released before the FCS by design
            if (MODE == 0) begin
                if (tn > tb_) fail($sformatf("entry %0d: new at %0d later than base %0d", ncmp, tn, tb_));
                begin
                    longint rb_ = relb.pop_front(), rn = reln.pop_front(), lb = -1;
                    foreach (lastq[i]) if (lastq[i] < rb_) lb = lastq[i];
                    if (rn > rb_) fail($sformatf("entry %0d: committed by new at %0d, later than base %0d", ncmp, rn, rb_));
                    if (!spec_dg) begin
                        nheld++;
                        if (lb < 0 || rn <= lb) fail($sformatf("entry %0d (held) committed at %0d, its frame's good last beat at %0d", ncmp, rn, lb));
                        if (rb_ - lb < minlead) minlead = rb_ - lb;  if (rb_ - lb > maxlead) maxlead = rb_ - lb;
                        if (rn - lb < minrn) minrn = rn - lb;
                    end
                end
            end
        end
        while (lastq.size() > 1000) void'(lastq.pop_front());
    end
    // ---------------- frames (tb_rxrand's generator) ----------------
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
    int rst_at = -1;            // reset after this many beats of the current frame (MODE 0)
    task automatic send(input bit bad, input int cut, input int bubble);
        int nb = (fr.size() + 7) / 8;
        if (cut > 0 && cut < nb) nb = cut;
        for (int w = 0; w < nb; w++) begin
            if (bubble && $urandom_range(0, bubble) == 0) begin s_valid <= 0; @(posedge clk); end
            if (w == rst_at && un.cp == un.rp && ub.cp == ub.rp && !nv && !bv) begin rst <= 1; nrst++; end   // both drained (else no reset this frame)
            s_valid <= 1; s_first <= w == 0; s_last <= w == nb - 1; s_user <= (w == nb - 1) & bad; s_keep <= 8'hFF;
            for (int j = 0; j < 8; j++) s_data[8*j +: 8] <= (8*w + j < fr.size()) ? fr[8*w + j] : 8'h00;
            if (w == nb - 1 && cut <= 0 && fr.size() % 8 != 0) s_keep <= (1 << (fr.size() % 8)) - 1;
            @(posedge clk);
            if (w == rst_at + 2) rst <= 0;
        end
        s_valid <= 0; s_last <= 0; s_user <= 0; s_first <= 0;
        rst <= 0;
    endtask
    int nb2b = 0, nhdrend = 0, nbad1 = 0;
    initial begin
        begin process p = process::self(); p.srandom(SEED); end
        repeat (5) @(posedge clk); rst <= 0; @(posedge clk);
        for (int f = 0; f < NF; f++) begin
            int r = $urandom_range(0, 99), n, port, cut = 0, adj = 0, cf, gap; bit oe, bad = 0;
            oe = $urandom_range(0, 2) == 0;
            port = oe ? 9000 : ($urandom_range(0, 1) ? 7 : 9100);  oe = 1;
            n = r < 30 ? 1 : r < 50 ? 2 : r < 60 ? 4 : r < 70 ? 0 : r < 90 ? 40 : $urandom_range(1, 40);
            cf = n;
            r = $urandom_range(0, 99);
            if (r < 12) bad = 1;
            else if (r < 20) begin cut = $urandom_range(1, 6 + 4 * n + 2); bad = $urandom_range(0, 1); end
            else if (r < 23) adj = $urandom_range(0, 1) ? 8 : -8;
            else if (r < 25) cf = n + 1;
            else if (r < 27) port = 9200;
            if (n == 1 && bad) nbad1++;
            if ($urandom_range(0, 30) == 0) ep++;
            if (oe) mk(port, 1, oeseq + ($urandom_range(0, 40) == 0 ? 2 : 0), n, cf, adj);
            else    mk(port, 0, mdseq + ($urandom_range(0, 40) == 0 ? 3 : 0), n, cf, adj);
            // count 0 ending on the header beat (beat 7: 58 bytes, no padding) or with padding to 60 / 64
            if (n == 0 && $urandom_range(0, 1)) begin nhdrend++; end
            else if ($urandom_range(0, 20) == 0) repeat ($urandom_range(1, 24)) fr.push_back(8'h00);
            rst_at = (MODE == 0 && (fr.size() + 7) / 8 > 6 && $urandom_range(0, 20) == 0) ? $urandom_range(5, (fr.size() + 7) / 8 - 1) : -1;   // OE frames only (held: nothing of it released yet), >= 5 beats after the previous frame
            cur_good = 0;
            send(bad, cut, $urandom_range(0, 9) == 0 ? 6 : 0);
            if (!bad && cut == 0 && adj == 0 && cf == n && port == 9000) begin if (oe) oeseq += n; else mdseq += n; end
            gap = $urandom_range(0, 3) == 0 ? 0 : $urandom_range(0, 30) == 0 ? $urandom_range(20, 400) : $urandom_range(1, 5);
            if (gap == 0) nb2b++;
            repeat (gap) @(posedge clk);
        end
        // directed (review of #22): a frame cut without a last beat after NB beats (as a lane reset / full gate cuts it),
        // the next frame's first beat right after it (gap 0 / 1), then a good frame; both must match the base
        repeat (3000) @(posedge clk);
        for (int nbc = 5; nbc <= 14; nbc++) for (int g = 0; g <= 1; g++) begin
            mk(9000, 1, oeseq, 2, 2, 0);
            for (int w = 0; w < nbc; w++) begin
                s_valid <= 1; s_first <= w == 0; s_last <= 0; s_user <= 0; s_keep <= 8'hFF;
                for (int j = 0; j < 8; j++) s_data[8*j +: 8] <= fr[8*w + j];
                @(posedge clk);
            end
            s_valid <= 0; s_first <= 0;
            repeat (g) @(posedge clk);
            mk(9000, 1, oeseq, 1 + nbc % 3, 1 + nbc % 3, 0); send(0, 0, 0); repeat (3) @(posedge clk);
            mk(9000, 1, oeseq, 1, 1, 0); send(0, 0, 0); repeat (30) @(posedge clk);
        end
        // directed: the reader stops, 128 count-0 datagrams fill the buffer exactly, then a count-1 datagram arrives
        // (its header slot cannot be reserved: dropped as E_FIFO_FULL by both); then the reader resumes
        repeat (3000) @(posedge clk);
        hold_rd = 1;  repeat (3) @(posedge clk);
        for (int i = 0; i < 129; i++) begin mk(9000, 1, oeseq, 0, 0, 0); send(0, 0, 0); repeat (2) @(posedge clk); end
        mk(9000, 1, oeseq, 1, 1, 0); send(0, 0, 0); repeat (20) @(posedge clk);
        hold_rd = 0;
        repeat (3000) @(posedge clk);
        if (be.size() || ne.size()) fail($sformatf("left over: base %0d new %0d entries", be.size(), ne.size()));
        $display("max used base %0d new %0d, early header writes with ovf %0d", maxusedb, maxusedn, n_hwr_ovf);
        $display("seed %0d mode %0d spec %0d: frames %0d, entries compared %0d (held %0d), back-to-back %0d, count-0 ending at the header %0d, bad 1-msg %0d, rst mid-frame %0d, base commit - last beat %0d..%0d, new commit - last beat >= %0d, errors %0d",
                 SEED, MODE, SPEC, NF, ncmp, nheld, nb2b, nhdrend, nbad1, nrst, minlead, maxlead, minrn, err);
        if (err == 0) $display("PASS exsbs (TEST PASSED)"); else $display("FAIL exsbs (TEST FAILED)");
        $finish;
    end
endmodule
