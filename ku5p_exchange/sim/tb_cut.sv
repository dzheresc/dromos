// Cut-through RX unit test (tx-ex-cutthrough): two ex_rx + ex_merge fed like the cut-through tap
// (straight from the MAC: bad frames arrive, s_first marks a frame start, valid gaps mid-frame).
// verif A1/A2/A8 shapes and gaps (A3, unit level):
//   T0 a good count-1 datagram (reference)
//   T1 bad FCS (s_user on the last beat), count 1 and count 40 (lane 2): nothing reaches the merge,
//      no session, no record
//   T2 truncated frames with no last beat (RX reset / link loss), cut 1 beat after the UDP header
//      and inside message 0, 1 and count-1, each abandoned by the next frame's s_first; /E/ mid-frame
//      (s_last + s_user at message 1); then a good count-2 datagram from the same peer: exactly its
//      2 messages, one session
//   T3 a frame that ends early against UDP length (good FCS): one E_LENGTH record, as before
//   T4 count-40 datagrams on both lanes at once with random 1-cycle valid gaps at every beat: every
//      message exact, each datagram's messages contiguous and in order
//   T5 a truncated frame left hanging at the end: nothing committed
// End: messages = exactly the good datagrams', sessions = 3, records = 1, ex_rx buffers empty.
`timescale 1ns/1ps
module tb_cut;
    `include "ex_defs.vh"
    reg clk = 0; always #3.2 clk = ~clk;
    reg rst = 1;
    reg [63:0] now = 0; always @(posedge clk) now <= now + 1;

    localparam [47:0] MAC1 = 48'h024B55000201, MAC2 = 48'h024B55000301, PM = 48'h248A076E19B0;
    localparam [31:0] IP1  = 32'h0A140002,     IP2  = 32'h0A1E0001,     PIP = 32'h0A140009;

    // ---- DUT ----
    reg  [1:0]  sv = 0;  reg [63:0] sd [0:1];  reg [7:0] sk [0:1];  reg [1:0] sl = 0, su = 0, sf = 0;
    reg  [63:0] sts [0:1];
    wire [1:0]  ev;  wire [577:0] ed;  wire [1:0] epop;
    wire [1:0]  lgp_r;  wire [1023:0] lgr_r;
    ex_rx #(.LANE(2'd1)) rx1 (.clk(clk), .rst(rst), .local_mac(MAC1), .local_ip(IP1),
        .s_valid(sv[0]), .s_data(sd[0]), .s_keep(sk[0]), .s_last(sl[0]), .s_user(su[0]), .s_first(sf[0]), .s_ts(sts[0]),
        .e_valid(ev[0]), .e_data(ed[288:0]), .e_pop(epop[0]),
        .lg_push(lgp_r[0]), .lg_rec(lgr_r[511:0]), .lg_room(1'b1), .ev_frame(), .ev_dgram(), .ev_drop());
    ex_rx #(.LANE(2'd2)) rx2 (.clk(clk), .rst(rst), .local_mac(MAC2), .local_ip(IP2),
        .s_valid(sv[1]), .s_data(sd[1]), .s_keep(sk[1]), .s_last(sl[1]), .s_user(su[1]), .s_first(sf[1]), .s_ts(sts[1]),
        .e_valid(ev[1]), .e_data(ed[577:289]), .e_pop(epop[1]),
        .lg_push(lgp_r[1]), .lg_rec(lgr_r[1023:512]), .lg_room(1'b1), .ev_frame(), .ev_dgram(), .ev_drop());
    reg         cv = 0;  reg [255:0] cmsg = 0;  wire crdy;
    wire        mv;  wire [287:0] md;  wire [63:0] mts;  reg mrdy = 1;
    wire        hv;  wire [255:0] hd;
    wire        lgp_m;  wire [511:0] lgr_m;
    // header side FIFO: popped like the tap does (a heartbeat at the head, or a first message)
    wire hpop = hv & (hd[255] | (mv & mrdy & md[282]));
    integer nhb = 0;
    always @(posedge clk) if (hpop && hd[255]) nhb = nhb + 1;
    reg [3:0] bidx = 0;  wire [97:0] baddr;  reg clr_done = 0;  wire clr_busy;
    wire [4:0]  nsess;
    ex_merge mg (.clk(clk), .rst(rst), .l_valid(ev), .l_data(ed), .l_pop(epop),
        .c_valid(cv), .c_msg(cmsg), .c_ready(crdy),
        .m_valid(mv), .m_data(md), .m_ts(mts), .m_ready(mrdy),
        .h_valid(hv), .h_data(hd), .h_pop(hpop),
        .lg_push(lgp_m), .lg_rec(lgr_m), .lg_room(1'b1),
        .b_idx(bidx), .b_addr(baddr), .b2_idx(4'd0), .b2_addr(), .clr_done(clr_done), .clr_busy(clr_busy),
        .sessions(nsess),
        .ev_in_drop(), .ev_sess_drop(), .ev_lane_drop(), .ev_msg());

    // ---- frame builder ----
    reg [7:0] fb [0:2047];  integer flen;
    task put16be(input integer o, input [15:0] v); begin fb[o] = v[15:8]; fb[o+1] = v[7:0]; end endtask
    task put32be(input integer o, input [31:0] v); begin put16be(o, v[31:16]); put16be(o+2, v[15:0]); end endtask
    // msg i of a datagram: byte 0 = 'O', bytes 1..31 a pattern from (tag, i)
    function [255:0] mpat(input [7:0] tag, input integer i);
        integer j; begin mpat = 0; mpat[7:0] = 8'h4F; for (j = 1; j < 32; j = j + 1) mpat[8*j +: 8] = tag ^ (i * 7) ^ j; end
    endfunction
    // opts: magic, version, count field, actual msgs, UDP length override (0 = right), IHL byte,
    // frag bits, total length override (0 = right), dst port, dst mac, dst ip
    task build(input [47:0] dmac, input [47:0] smac, input [31:0] dip, input [31:0] sip, input [15:0] sport,
               input [15:0] dport, input [15:0] magic, input [7:0] ver, input [7:0] cnt, input integer nm,
               input [15:0] ulen_o, input [7:0] ihl, input [15:0] frag, input [15:0] tlen_o, input [7:0] tag);
        integer i, j; reg [15:0] ul, tl; reg [255:0] m;
        begin
            for (i = 0; i < 2048; i = i + 1) fb[i] = 0;
            for (i = 0; i < 6; i = i + 1) begin fb[i] = dmac[47-8*i -: 8]; fb[6+i] = smac[47-8*i -: 8]; end
            put16be(12, 16'h0800);
            ul = (ulen_o != 0) ? ulen_o : 16'd24 + 16'd32 * nm;
            tl = (tlen_o != 0) ? tlen_o : 16'd20 + ul;
            fb[14] = ihl; fb[15] = 0; put16be(16, tl); put16be(18, 16'h1234); put16be(20, frag);
            fb[22] = 64; fb[23] = 17; put16be(24, 0); put32be(26, sip); put32be(30, dip);
            put16be(34, sport); put16be(36, dport); put16be(38, ul); put16be(40, 0);
            fb[42] = magic[7:0]; fb[43] = magic[15:8]; fb[44] = cnt; fb[45] = ver;
            fb[46] = 8'hA1; fb[47] = 8'hA2; fb[48] = 8'hA3; fb[49] = 8'hA4;   // seq
            for (i = 50; i < 58; i = i + 1) fb[i] = i;                          // epoch, flags, ts
            for (i = 0; i < nm; i = i + 1) begin
                m = mpat(tag, i);
                for (j = 0; j < 32; j = j + 1) fb[58 + 32*i + j] = m[8*j +: 8];
            end
            flen = 58 + 32 * nm;
            if (flen < 60) flen = 60;
        end
    endtask
    integer gaps = 0;              // random 1-cycle valid gaps mid-frame
    // send lane: beats 0..cut-1 (cut < 0: the whole frame); bad = s_user on the last beat sent;
    // endb >= 0: s_last (+ s_user = bad) at that beat
    task sendx(input integer lane, input integer cut, input integer bad, input integer endb);
        integer i, j, n, nb; reg [63:0] w; reg [7:0] kp;
        begin
            nb = (flen + 7) / 8;
            n = (cut >= 0) ? cut : (endb >= 0 ? endb + 1 : nb);
            for (i = 0; i < n; i = i + 1) begin
                w = 0; kp = 0;
                for (j = 0; j < 8; j = j + 1) if (8*i + j < flen) begin w[8*j +: 8] = fb[8*i+j]; kp[j] = 1; end
                if (gaps && i > 0 && ($random & 1)) begin @(negedge clk); sv[lane] = 0; sf[lane] = 0; end
                @(negedge clk); sv[lane] = 1; sd[lane] = w; sk[lane] = kp; sf[lane] = (i == 0);
                sl[lane] = (cut < 0) && (i == n - 1);  su[lane] = sl[lane] && bad;
                sts[lane] = (i == 0) ? now : 64'hDEAD;
            end
            @(negedge clk); sv[lane] = 0; sl[lane] = 0; sf[lane] = 0; su[lane] = 0;
            repeat (2) @(negedge clk);
        end
    endtask

    reg [287:0] got [0:4095];  integer ng = 0;
    always @(posedge clk) if (mv && mrdy) begin got[ng] = md; ng = ng + 1; end
    integer nl = 0;
    always @(posedge clk) nl = nl + lgp_r[0] + lgp_r[1] + lgp_m;

    integer err = 0, i, q, k, n0, nexp;
    task fail(input [8*60-1:0] w); begin $display("FAIL %0s", w); err = err + 1; end endtask
    // the next n messages from index from carry tag's pattern 0..n-1
    task chk_msgs(input integer from, input integer n, input [7:0] tag);
        for (q = 0; q < n; q = q + 1)
            if (got[from+q][255:0] !== mpat(tag, q)) begin
                $display("FAIL msg %0d: want tag %0h #%0d", from + q, tag, q); err = err + 1; q = n; end
    endtask
    task settle; repeat (60) @(negedge clk); endtask

    initial begin
        for (i = 0; i < 2; i = i + 1) begin sd[i] = 0; sk[i] = 0; sts[i] = 0; end
        repeat (5) @(negedge clk); rst = 0; repeat (5) @(negedge clk);
        // T0
        build(MAC1, PM, IP1, PIP, 16'd5000, 16'd9000, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 8'h10);
        sendx(0, -1, 0, -1); settle;
        if (ng != 1) fail("T0: good count-1 not delivered"); else chk_msgs(0, 1, 8'h10);
        // T1
        build(MAC1, PM, IP1, PIP, 16'd5001, 16'd9000, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 8'h11);
        sendx(0, -1, 1, -1);
        build(MAC2, PM, IP2, PIP, 16'd5001, 16'd9000, 16'h454F, 2, 40, 40, 0, 8'h45, 0, 0, 8'h12);
        sendx(1, -1, 1, -1); settle;
        if (ng != 1) fail("T1: bad-FCS datagram reached the merge");
        if (nsess != 1) fail("T1: bad-FCS datagram created a session");
        if (nl != 0) fail("T1: record for a bad-FCS frame");
        // T2: count 3, cut at beat 6 (after the UDP header), 7 (message 0), 12 (message 1), 17 (message 2)
        build(MAC1, PM, IP1, PIP, 16'd5002, 16'd9000, 16'h454F, 2, 3, 3, 0, 8'h45, 0, 0, 8'h13);
        sendx(0, 6, 0, -1);  sendx(0, 8, 0, -1);  sendx(0, 12, 0, -1);  sendx(0, 17, 0, -1);
        // a good frame right after an abandoned one (its first beat is the abandon)
        build(MAC1, PM, IP1, PIP, 16'd5002, 16'd9000, 16'h454F, 2, 2, 2, 0, 8'h45, 0, 0, 8'h14);
        sendx(0, -1, 0, -1);
        build(MAC1, PM, IP1, PIP, 16'd5002, 16'd9000, 16'h454F, 2, 3, 3, 0, 8'h45, 0, 0, 8'h13);
        sendx(0, 9, 0, -1);
        sendx(0, -1, 1, 11);                           // /E/ (s_last + s_user) inside message 1, after an abandon
        build(MAC1, PM, IP1, PIP, 16'd5002, 16'd9000, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 8'h16);
        sendx(0, -1, 0, -1); settle;
        if (ng != 4) begin $display("  T2: %0d messages", ng - 1); fail("T2: truncated frames leaked or good one lost"); end
        else begin chk_msgs(1, 2, 8'h14); chk_msgs(3, 1, 8'h16); end
        if (nsess != 2) fail("T2: sessions != 2");
        if (nl != 0) fail("T2: records for truncated frames");
        // T3: UDP length claims 3 messages, the frame carries 2 (good FCS)
        build(MAC1, PM, IP1, PIP, 16'd5003, 16'd9000, 16'h454F, 2, 3, 2, 16'd24 + 16'd96, 8'h45, 0, 16'd20 + 16'd24 + 16'd96, 8'h15);
        sendx(0, -1, 0, -1); settle;
        if (ng != 4) fail("T3: short datagram reached the merge");
        if (nl != 1) fail("T3: expected exactly one E_LENGTH record");
        // T4: both lanes, count 40, gaps
        gaps = 1;  n0 = ng;
        for (k = 0; k < 6; k = k + 1) begin
            build2(k);    // lane 2's frame into fb2 first: build() writes the shared fb
            build(MAC1, PM, IP1, PIP, 16'd5004, 16'd9000, 16'h454F, 2, 40, 40, 0, 8'h45, 0, 0, 8'h20 + k);
            fork
                sendx(0, -1, 0, -1);
                begin repeat (k) @(negedge clk); sendx2(1); end
            join
        end
        gaps = 0;  settle; settle;
        if (ng - n0 != 480) begin $display("  T4: %0d messages", ng - n0); fail("T4: messages lost"); end
        // contiguity: walk datagram by datagram (40 each), lane from the tag
        for (k = n0; k + 39 < ng; k = k + 40) begin : walk
            reg [7:0] t;  t = got[k][15:8] ^ 8'd1 ^ 8'd0;   // byte 1 of msg 0 = tag ^ 0 ^ 1
            chk_msgs(k, 40, t);
            for (q = 1; q < 40; q = q + 1) if (got[k+q][281:266] !== got[k][281:266]) begin fail("T4: datagram interleaved"); q = 40; end
        end
        // T5
        build(MAC2, PM, IP2, PIP, 16'd5005, 16'd9000, 16'h454F, 2, 2, 2, 0, 8'h45, 0, 0, 8'h30);
        sendx(1, 9, 0, -1); settle;
        if (ng - n0 != 480) fail("T5: hanging truncated frame committed");
        if (nsess != 4) begin $display("  sessions %0d", nsess); fail("sessions != 4 (T0, T2, T4 x2)"); end
        if (nl != 1) fail("records != 1");
        if (rx1.cp != rx1.rp || rx2.cp != rx2.rp) fail("ex_rx committed entries left");
        if (err == 0) $display("PASS cut: %0d messages, %0d sessions, %0d record", ng, nsess, nl);
        else $display("FAIL cut: %0d errors", err);
        $finish;
    end

    // lane 2's own frame buffer for T4 (the builder's fb is shared; lane 2 sends from fb2)
    reg [7:0] fb2 [0:2047];  integer flen2;
    task build2(input integer k);
        integer i; begin
            // same layout as build(), to lane 2, tag 0x40 + k
            build(MAC2, PM, IP2, PIP, 16'd5006, 16'd9000, 16'h454F, 2, 40, 40, 0, 8'h45, 0, 0, 8'h40 + k);
            for (i = 0; i < 2048; i = i + 1) fb2[i] = fb[i];  flen2 = flen;
        end
    endtask
    task sendx2(input integer lane);
        integer i, j, nb; reg [63:0] w; reg [7:0] kp;
        begin
            nb = (flen2 + 7) / 8;
            for (i = 0; i < nb; i = i + 1) begin
                w = 0; kp = 0;
                for (j = 0; j < 8; j = j + 1) if (8*i + j < flen2) begin w[8*j +: 8] = fb2[8*i+j]; kp[j] = 1; end
                if (gaps && i > 0 && ($random & 1)) begin @(negedge clk); sv[lane] = 0; sf[lane] = 0; end
                @(negedge clk); sv[lane] = 1; sd[lane] = w; sk[lane] = kp; sf[lane] = (i == 0);
                sl[lane] = (i == nb - 1);  su[lane] = 0;  sts[lane] = (i == 0) ? now : 64'hDEAD;
            end
            @(negedge clk); sv[lane] = 0; sl[lane] = 0; sf[lane] = 0;
            repeat (2) @(negedge clk);
        end
    endtask
endmodule
