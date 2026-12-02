// verif A6: the 1-cycle ex_merge against the c29443f merge (ex_merge_base.v) on one random stream.
// Five pairs (base, new) run side by side. Each merge gets its own, independently popped copy of
// the same lane entry streams (2 lanes, random datagrams of count 0..40 from 18 peers, so the 16-entry
// session table fills: E_SESS_FULL) and of the same CTRL queue (with CLEARs; clr_done 20 cycles after
// the 'K' leaves that merge). Pair 0: the engine is always ready. Pairs 1-4: the engine stops for good
// after its Nth word (N = 300, 377, 451, 523), so the input FIFO and the header FIFO fill and the rest
// of the stream is dropped (E_FIFO_FULL / E_SESS_FULL) at a different boundary in each pair. Every
// admission decision then sees the same queue heads and the same FIFO fill in both designs; only the
// timing differs (a stall that is released is not compared: the drain timing decides drops there).
// Compared in order: every engine word with its RX cycle, every header-FIFO entry, every record,
// the session count, and that both consumed the whole stream. Reports the cycles each design took.
// Plus the review's directed case: the header FIFO full with a header write in flight (70 count-0
// datagrams, nothing popped: holds at 64).
`timescale 1ns/1ps
module tb_mergeq;
    reg clk = 0; always #3.2 clk = ~clk;
    reg rst = 1;
    localparam integer NQ = 16384, P = 5;

    // ---------------- the stream ----------------
    reg [288:0] lq [0:1][0:NQ-1];  integer ln [0:1];
    reg [255:0] cq [0:63];         integer cn = 0;
    function [255:0] rmsg(input integer a, input integer b);
        integer j; begin rmsg = 0; for (j = 0; j < 8; j = j + 1) rmsg[32*j +: 32] = $random ^ a ^ (b << 8); end
    endfunction
    integer l, d, m, cnt, peer, seed = 7;
    initial begin
        ln[0] = 0; ln[1] = 0;
        for (l = 0; l < 2; l = l + 1)
            for (d = 0; d < 400; d = d + 1) begin
                cnt = ($random(seed) & 3) == 0 ? 0 : (($random(seed) & 7) == 0 ? 40 : ($random(seed) & 15));
                peer = ($random(seed) & 32'h7FFF) % 18;
                lq[l][ln[l]] = {1'b1, 48'h02AA00000000 + peer, 16'd6000 + peer[15:0], 32'h0A000000 + peer,
                                64'h1000 * l + d, 104'd0, 2'd0, cnt[5:0], 16'h454F};
                ln[l] = ln[l] + 1;
                for (m = 0; m < cnt; m = m + 1) begin lq[l][ln[l]] = {1'b0, 32'd0, rmsg(l * 1000 + d, m)}; ln[l] = ln[l] + 1; end
            end
        for (d = 0; d < 40; d = d + 1) begin
            cq[d] = rmsg(9999, d);
            cq[d][7:0] = (d == 2 || d == 5 || d == 9) ? 8'h4B : 8'h48;   // three early CLEARs ('K'), else other CTRL
        end
        cn = 40;
    end

    // ---------------- 2 x P merges ----------------
    genvar u;
    generate for (u = 0; u < 2 * P; u = u + 1) begin : dut
        localparam integer STOP = (u / 2 == 0) ? -1 : (u / 2 == 1) ? 300 : (u / 2 == 2) ? 377 : (u / 2 == 3) ? 451 : 523;
        integer q0 = 0, q1 = 0, ch = 0, no = 0;
        reg mrdy = 1'b1;
        wire mv, hv, lgp, crdy;  wire [287:0] md;  wire [63:0] mts;  wire [255:0] hd;  wire [511:0] lgr;
        wire [4:0] ns;  reg clrd = 1'b0;
        wire [1:0] lv = rst ? 2'b00 : {q1 < ln[1], q0 < ln[0]};
        wire [577:0] ldat = {lq[1][q1], lq[0][q0]};
        wire [1:0] lpop;
        wire cv = ~rst & (ch < cn);
        wire hpop = hv & (hd[255] | (mv & mrdy & md[282]));
        if (u % 2 == 0) begin : b
            ex_merge_base m (.clk(clk), .rst(rst), .l_valid(lv), .l_data(ldat), .l_pop(lpop),
                .c_valid(cv), .c_msg(cq[ch]), .c_ready(crdy),
                .m_valid(mv), .m_data(md), .m_ts(mts), .m_ready(mrdy),
                .h_valid(hv), .h_data(hd), .h_pop(hpop), .lg_push(lgp), .lg_rec(lgr), .lg_room(1'b1),
                .b_idx(4'd0), .b_addr(), .b2_idx(4'd0), .b2_addr(), .clr_done(clrd), .clr_busy(),
                .sessions(ns), .ev_in_drop(), .ev_sess_drop(), .ev_lane_drop(), .ev_msg());
        end else begin : n
            ex_merge m (.clk(clk), .rst(rst), .l_valid(lv), .l_data(ldat), .l_pop(lpop),
                .c_valid(cv), .c_msg(cq[ch]), .c_ready(crdy),
                .m_valid(mv), .m_data(md), .m_ts(mts), .m_ready(mrdy),
                .h_valid(hv), .h_data(hd), .h_pop(hpop), .lg_push(lgp), .lg_rec(lgr), .lg_room(1'b1),
                .b_idx(4'd0), .b_addr(), .b2_idx(4'd0), .b2_addr(), .clr_done(clrd), .clr_busy(),
                .sessions(ns), .ev_in_drop(), .ev_sess_drop(), .ev_lane_drop(), .ev_msg());
        end
        reg [351:0] ow [0:NQ-1];
        reg [255:0] hw [0:4095];  integer nh = 0;
        reg [511:0] lw [0:4095];  integer nlg = 0;
        integer kd = -1, last = 0;
        always @(posedge clk) begin
            if (lpop[0]) q0 <= q0 + 1;          // queues: FWFT, popped at the edge (as ex_rx's output)
            if (lpop[1]) q1 <= q1 + 1;
            if (crdy) ch <= ch + 1;
            clrd <= 1'b0;                        // clr_done 20 cycles after the 'K' leaves the merge
            if (mv && mrdy && md[257:256] == 2'd1 && md[7:0] == 8'h4B) kd = 20;
            else if (kd > 0) kd = kd - 1;
            else if (kd == 0) begin clrd <= 1'b1; kd = -1; end
            if (mv && mrdy) begin
                ow[no] = {mts, md};  no = no + 1;
                if (no == STOP) mrdy <= 1'b0;   // the engine stops for good
            end
            if (hpop) begin hw[nh] = hd; nh = nh + 1; end
            if (lgp) begin lw[nlg] = lgr; nlg = nlg + 1; end
            if (|lpop || crdy || (mv && mrdy)) last = $time;
        end
    end endgenerate

    // review case: header FIFO full with a write in flight. 70 back-to-back count-0 datagrams (one
    // peer), nothing popped from the header FIFO: it must hold at 64 entries, 6 E_FIFO_FULL records
    integer hq = 0, hrec = 0, hmax = 0;
    wire [288:0] he = {1'b1, 48'h02AA00000001, 16'd6001, 32'h0A000001, 64'd0 + hq, 104'd0, 2'd0, 6'd0, 16'h454F};
    wire [1:0] hlpop;  wire hlgp;  wire [511:0] hlgr;
    ex_merge mhf (.clk(clk), .rst(rst), .l_valid({1'b0, ~rst & (hq < 70)}), .l_data({289'd0, he}), .l_pop(hlpop),
        .c_valid(1'b0), .c_msg(256'd0), .c_ready(), .m_valid(), .m_data(), .m_ts(), .m_ready(1'b0),
        .h_valid(), .h_data(), .h_pop(1'b0), .lg_push(hlgp), .lg_rec(hlgr), .lg_room(1'b1),
        .b_idx(4'd0), .b_addr(), .b2_idx(4'd0), .b2_addr(), .clr_done(1'b0), .clr_busy(),
        .sessions(), .ev_in_drop(), .ev_sess_drop(), .ev_lane_drop(), .ev_msg());
    wire [7:0] hused_tb = {1'b0, mhf.hwp} - {1'b0, mhf.hrp};
    always @(posedge clk) begin
        if (hlpop[0]) hq <= hq + 1;
        if (hlgp && hlgr[111:96] == 16'h0116) hrec <= hrec + 1;
        if (hused_tb > hmax) hmax = hused_tb;
    end

    event go;
    integer perr [0:P-1];
    genvar pp;
    generate for (pp = 0; pp < P; pp = pp + 1) begin : cmpb
        integer i, nf, nss, e;
        always @(go) begin
            e = 0;
                if (dut[2*pp].q0 != ln[0] || dut[2*pp].q1 != ln[1] || dut[2*pp+1].q0 != ln[0] || dut[2*pp+1].q1 != ln[1] ||
                    dut[2*pp].ch != cn || dut[2*pp+1].ch != cn) begin $display("FAIL pair %0d: stream not consumed", pp); e = e + 1; end
                if (dut[2*pp].no != dut[2*pp+1].no) begin $display("FAIL pair %0d engine words: base %0d new %0d", pp, dut[2*pp].no, dut[2*pp+1].no); e = e + 1; end
                for (i = 0; i < dut[2*pp].no && i < dut[2*pp+1].no; i = i + 1)
                    if (dut[2*pp].ow[i] !== dut[2*pp+1].ow[i]) begin $display("FAIL pair %0d engine word %0d differs", pp, i); e = e + 1; i = NQ; end
                if (dut[2*pp].nh != dut[2*pp+1].nh) begin $display("FAIL pair %0d header entries: base %0d new %0d", pp, dut[2*pp].nh, dut[2*pp+1].nh); e = e + 1; end
                for (i = 0; i < dut[2*pp].nh && i < dut[2*pp+1].nh; i = i + 1)
                    if (dut[2*pp].hw[i] !== dut[2*pp+1].hw[i]) begin $display("FAIL pair %0d header entry %0d differs", pp, i); e = e + 1; i = NQ; end
                if (dut[2*pp].nlg != dut[2*pp+1].nlg) begin $display("FAIL pair %0d records: base %0d new %0d", pp, dut[2*pp].nlg, dut[2*pp+1].nlg); e = e + 1; end
                for (i = 0; i < dut[2*pp].nlg && i < dut[2*pp+1].nlg; i = i + 1)
                    if (dut[2*pp].lw[i] !== dut[2*pp+1].lw[i]) begin $display("FAIL pair %0d record %0d differs", pp, i); e = e + 1; i = NQ; end
                if (dut[2*pp].ns != dut[2*pp+1].ns) begin $display("FAIL pair %0d sessions: base %0d new %0d", pp, dut[2*pp].ns, dut[2*pp+1].ns); e = e + 1; end
                nf = 0; nss = 0;
                for (i = 0; i < dut[2*pp+1].nlg; i = i + 1) begin
                    if (dut[2*pp+1].lw[i][111:96] == 16'h0116) nf = nf + 1;
                    if (dut[2*pp+1].lw[i][111:96] == 16'h0115) nss = nss + 1;
                end
                $display("pair %0d: %0d engine words, %0d headers, records E_FIFO_FULL %0d E_SESS_FULL %0d; last activity base %0d ns, new %0d ns",
                         pp, dut[2*pp+1].no, dut[2*pp+1].nh, nf, nss, dut[2*pp].last, dut[2*pp+1].last);
                if (pp > 0 && nf == 0) begin $display("FAIL pair %0d: no E_FIFO_FULL", pp); e = e + 1; end
                if (nss == 0) begin $display("FAIL pair %0d: no E_SESS_FULL", pp); e = e + 1; end

            perr[pp] = e;
        end
    end endgenerate
    integer err = 0, p;
    initial begin
        repeat (5) @(posedge clk); rst = 0;
        repeat (40000) @(posedge clk);
        -> go;  #1;
        for (p = 0; p < P; p = p + 1) err = err + perr[p];
        $display("header-FIFO case: %0d of 70 taken, max %0d entries (depth 64), %0d E_FIFO_FULL", hq, hmax, hrec);
        if (hq != 70 || hmax != 64 || hrec != 6) begin $display("FAIL header FIFO full with a write in flight"); err = err + 1; end
        if (err == 0) $display("PASS mergeq: %0d pairs identical", P);
        else $display("FAIL mergeq: %0d errors", err);
        $finish;
    end
endmodule
