// Front-end unit test: two ex_rx (lanes 1, 2) + ex_merge, driven with Ethernet frames at the
// MAC RX tap (64-bit beats), the engine side read back from the merge's input FIFO.
// Checks every accepted message and its tag, every drop code and its record, sessions
// (creation by a count-0 heartbeat, reuse, table full), the whole-datagram drop on a full FIFO,
// CTRL injection, and CLEAR: sessions kept until the epoch beat (clr_done), new datagrams held
// while the CLEAR is outstanding, then renumbered from 0. The RX timestamp (s_ts) must reach m_ts.
`timescale 1ns/1ps
module tb_front;
    `include "ex_defs.vh"
    reg clk = 0; always #3.2 clk = ~clk;
    reg rst = 1;
    reg [63:0] now = 0; always @(posedge clk) now <= now + 1;

    localparam [47:0] MAC1 = 48'h024B55000201, MAC2 = 48'h024B55000301;
    localparam [31:0] IP1  = 32'h0A140002,     IP2  = 32'h0A1E0001;

    // ---- DUT ----
    reg  [1:0]  sv = 0;  reg [63:0] sd [0:1];  reg [7:0] sk [0:1];  reg [1:0] sl = 0, su = 0;
    reg  [63:0] sts [0:1];
    wire [1:0]  ev;  wire [577:0] ed;  wire [1:0] epop;
    wire [1:0]  lgp_r;  wire [1023:0] lgr_r;
    ex_rx #(.LANE(2'd1)) rx1 (.clk(clk), .rst(rst), .local_mac(MAC1), .local_ip(IP1),
        .s_valid(sv[0]), .s_data(sd[0]), .s_keep(sk[0]), .s_last(sl[0]), .s_user(su[0]), .s_first(1'b0), .s_ts(sts[0]),
        .e_valid(ev[0]), .e_data(ed[288:0]), .e_pop(epop[0]),
        .lg_push(lgp_r[0]), .lg_rec(lgr_r[511:0]), .lg_room(1'b1), .ev_frame(), .ev_dgram(), .ev_drop());
    ex_rx #(.LANE(2'd2)) rx2 (.clk(clk), .rst(rst), .local_mac(MAC2), .local_ip(IP2),
        .s_valid(sv[1]), .s_data(sd[1]), .s_keep(sk[1]), .s_last(sl[1]), .s_user(su[1]), .s_first(1'b0), .s_ts(sts[1]),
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
    task send(input integer lane);   // lane index 0 = lane 1, 1 = lane 2
        integer i, j; reg [63:0] w; reg [7:0] kp;
        begin
            for (i = 0; i < flen; i = i + 8) begin
                w = 0; kp = 0;
                for (j = 0; j < 8; j = j + 1) if (i + j < flen) begin w[8*j +: 8] = fb[i+j]; kp[j] = 1; end
                @(negedge clk); sv[lane] = 1; sd[lane] = w; sk[lane] = kp; sl[lane] = (i + 8 >= flen); su[lane] = 0;
                if (i == 0) sts[lane] = now + 64'h1000_0000 * (lane + 1); else sts[lane] = 64'hDEAD;
            end
            @(negedge clk); sv[lane] = 0; sl[lane] = 0;
            repeat (3) @(negedge clk);
        end
    endtask

    // ---- engine side: collect ----
    reg [287:0] got [0:4095];  reg [63:0] gts [0:4095];  integer ng = 0;
    always @(posedge clk) if (mv && mrdy) begin got[ng] = md; gts[ng] = mts; ng = ng + 1; end
    // drop records
    reg [511:0] lrecs [0:255];  integer nl = 0;
    always @(posedge clk) begin
        if (lgp_r[0]) begin lrecs[nl] = lgr_r[511:0]; nl = nl + 1; end
        if (lgp_r[1]) begin lrecs[nl] = lgr_r[1023:512]; nl = nl + 1; end
        if (lgp_m)    begin lrecs[nl] = lgr_m; nl = nl + 1; end
    end

    integer err = 0, i, base;
    task expect_eq(input [8*40-1:0] what, input [63:0] g, input [63:0] w);
        if (g !== w) begin $display("FAIL %0s: got %0h want %0h", what, g, w); err = err + 1; end
    endtask
    task expect_msgs(input integer from, input integer n, input [7:0] tag, input [3:0] sess, input [1:0] lane,
                     input [15:0] id);
        integer q;
        begin
            for (q = 0; q < n; q = q + 1) begin
                if (got[from+q][255:0] !== mpat(tag, q)) begin
                    $display("FAIL msg %0d (tag %0h #%0d): %h", from+q, tag, q, got[from+q][255:0]); err = err + 1; end
                expect_eq("src", got[from+q][257:256], 0);
                expect_eq("session", got[from+q][261:258], sess);
                expect_eq("lane", got[from+q][265:262], lane);
                expect_eq("dgram id", got[from+q][281:266], id);
                expect_eq("first", {63'd0, got[from+q][282]}, (q == 0) ? 64'd1 : 64'd0);
            end
        end
    endtask
    task expect_drop(input [15:0] code, input [31:0] aux);
        begin
            repeat (6) @(negedge clk);
            if (nl == 0) begin $display("FAIL no drop record (want %h)", code); err = err + 1; end
            else begin
                expect_eq("drop kind", lrecs[nl-1][79:72], K_ERROR);
                expect_eq("drop code", lrecs[nl-1][111:96], code);
                expect_eq("drop aux", lrecs[nl-1][255:224], aux);
                expect_eq("drop component", lrecs[nl-1][71:64], 1);
            end
        end
    endtask

    integer n0, l0;
    localparam [47:0] CMAC = 48'h248A076E19B0;  localparam [31:0] CIP = 32'h0A1E0002;
    initial begin
        repeat (5) @(negedge clk); rst = 0; repeat (5) @(negedge clk);

        // 1. one message, lane 2 -> session 0, dgram 1
        build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 8'h11); send(1);
        repeat (20) @(negedge clk);
        expect_eq("n after 1", ng, 1); expect_msgs(0, 1, 8'h11, 0, 2, 1);
        bidx = 0; #1 expect_eq("addr s0", baddr, {2'd2, CIP, 16'd9001, CMAC});
        if (gts[0][63:28] !== 36'd2) begin $display("FAIL rx ts %h", gts[0]); err = err + 1; end
        // 2. 3 messages same key -> same session, dgram 2
        build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 3, 3, 0, 8'h45, 0, 0, 8'h22); send(1);
        repeat (20) @(negedge clk);
        expect_eq("n after 2", ng, 4); expect_msgs(1, 3, 8'h22, 0, 2, 2);
        // 3. heartbeat from a new key on lane 1 -> session 1, no messages, header record
        l0 = nl;
        build(MAC1, 48'h024B3700006E, IP1, 32'h0A140001, 16'd9200, OE_PORT, 16'h454F, 2, 0, 0, 0, 8'h45, 0, 0, 0); send(0);
        repeat (20) @(negedge clk);
        expect_eq("n after hb", ng, 4); expect_eq("sessions", nsess, 2);
        expect_eq("hb: no record from the merge", nl - l0, 0); expect_eq("hb header entry", nhb, 1);
        // 4. 40 messages lane 1 (max)
        build(MAC1, 48'h024B3700006E, IP1, 32'h0A140001, 16'd9200, OE_PORT, 16'h454F, 2, 40, 40, 0, 8'h45, 0, 0, 8'h33); send(0);
        repeat (120) @(negedge clk);
        expect_eq("n after 40", ng, 44); expect_msgs(4, 40, 8'h33, 1, 1, 4);

        // 5. drops
        n0 = ng;
        build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h4D44, 2, 1, 1, 0, 8'h45, 0, 0, 1); send(1); expect_drop(E_MAGIC, 32'h4D44);
        build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 1, 1, 1, 0, 8'h45, 0, 0, 1); send(1); expect_drop(E_VERSION, 1);
        build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 41, 41, 0, 8'h45, 0, 0, 1); send(1); expect_drop(E_COUNT, 41);
        build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 2, 1, 0, 8'h45, 0, 0, 1); send(1); expect_drop(E_LENGTH, 56);  // count 2, 1 msg sent
        build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 1, 1, 16'd60, 8'h45, 0, 0, 1); send(1); expect_drop(E_LENGTH, 60);
        build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 1, 1, 0, 8'h46, 0, 0, 1); send(1); expect_drop(E_LENGTH, 56);  // IHL 6
        build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 1, 1, 0, 8'h45, 16'h2000, 0, 1); send(1); expect_drop(E_LENGTH, 56); // MF
        build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 16'd99, 1); send(1); expect_drop(E_LENGTH, 56); // total length
        build(MAC2, CMAC, IP2, CIP, 16'd9001, 16'd1234, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 1); send(1); expect_drop(E_PORT, 1234);
        l0 = nl;
        build(MAC2, CMAC, IP2, CIP, 16'd9001, ECHO_PORT, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 1); send(1);
        build(48'h02AAAAAAAAAA, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 1); send(1);
        build(MAC2, CMAC, 32'h0A1E0009, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 1); send(1);
        repeat (20) @(negedge clk);
        expect_eq("ignored frames: no records", nl - l0, 0);
        expect_eq("no messages from drops", ng, n0);

        // 6. sessions 2..15 then the 17th key is dropped
        for (i = 2; i < 16; i = i + 1) begin
            build(MAC2, CMAC, IP2, CIP, 16'd9000 + i, OE_PORT, 16'h454F, 2, 0, 0, 0, 8'h45, 0, 0, 0); send(1);
        end
        repeat (10) @(negedge clk);
        expect_eq("16 sessions", nsess, 16);
        build(MAC2, CMAC, IP2, CIP, 16'd9500, OE_PORT, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 8'h44); send(1);
        expect_drop(E_SESS_FULL, 16);
        // an existing session still gets through
        n0 = ng;
        build(MAC2, CMAC, IP2, CIP, 16'd9007, OE_PORT, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 8'h55); send(1);
        repeat (20) @(negedge clk);
        expect_eq("n after s7", ng, n0 + 1);
        expect_eq("s7 session", got[n0][261:258], 7);

        // 7. FIFO full: stop the engine side, fill 512 - with 40-message datagrams, the 13th must drop
        mrdy = 0;  n0 = ng;
        for (i = 0; i < 13; i = i + 1) begin
            build(MAC2, CMAC, IP2, CIP, 16'd9001, OE_PORT, 16'h454F, 2, 40, 40, 0, 8'h45, 0, 0, 8'h60 + i); send(1);
            repeat (90) @(negedge clk);
        end
        expect_drop(E_FIFO_FULL, 0);
        mrdy = 1; repeat (600) @(negedge clk);
        expect_eq("n after fill", ng, n0 + 12 * 40);
        expect_msgs(n0 + 11 * 40, 40, 8'h6B, 0, 2, mg.dgram_id);   // the 12th went through whole

        // 8. CTRL + CLEAR: a band CTRL, then 'K'. Sessions stay until the epoch beat (clr_done);
        //    a datagram arriving meanwhile is held, then gets session 0 of the new table.
        n0 = ng;
        @(negedge clk); cmsg = 256'h0; cmsg[7:0] = 8'h42; cv = 1; wait (crdy); @(negedge clk); cv = 0;
        @(negedge clk); cmsg = 256'h0; cmsg[7:0] = 8'h4B; cv = 1; wait (crdy); @(negedge clk); cv = 0;
        repeat (10) @(negedge clk);
        expect_eq("ctrl n", ng, n0 + 2);
        expect_eq("ctrl src", got[n0][257:256], 1); expect_eq("ctrl type", got[n0+1][7:0], 8'h4B);
        expect_eq("sessions kept until the epoch beat", nsess, 16); expect_eq("clr busy", clr_busy, 1);
        bidx = 7; #1 expect_eq("s7 addr kept", baddr[63:48], 16'd9007);
        // a second 'K' is held until clr_done
        @(negedge clk); cmsg[7:0] = 8'h4B; cv = 1; repeat (10) @(negedge clk);
        expect_eq("2nd K held", ng, n0 + 2);
        cv = 0;
        // an OE datagram during the CLEAR is held, not lost
        build(MAC1, 48'h024B3700006E, IP1, 32'h0A140001, 16'd9200, OE_PORT, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 8'h77); send(0);
        repeat (30) @(negedge clk);
        expect_eq("held during CLEAR", ng, n0 + 2);
        @(negedge clk); clr_done = 1; @(negedge clk); clr_done = 0;
        repeat (30) @(negedge clk);
        expect_eq("sessions after epoch beat", nsess, 1);
        expect_eq("held datagram in", ng, n0 + 3);
        expect_eq("after K session", got[ng-1][261:258], 0);
        bidx = 0; #1 expect_eq("new s0", baddr, {2'd1, 32'h0A140001, 16'd9200, 48'h024B3700006E});

        if (err == 0) $display("PASS front: %0d messages, %0d records", ng, nl);
        else $display("FAIL front: %0d errors", err);
        $finish;
    end
    initial begin #2000000; $display("FAIL timeout"); $finish; end
endmodule
