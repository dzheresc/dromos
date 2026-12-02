// Lane RX reset vs the cut-through RX crossing (ex_rxcdc, review of rtl-2's tb_gtll finding): frame A
// is cut off by a lane RX reset; frame B starts D lane cycles after the reset is released, so its first
// beats may fall into the FIFO's write-reset-busy window; then frame C. D sweeps 0..30. A committed
// datagram must be exactly one sent datagram: every message of it with that datagram's tag and index,
// as many as its count (A + B's tail glued into one datagram is the bug). C must always be committed.
// Phase 2 (core reset, review of 4dba632): ex_rx (FIRST_SYNC = 1, as in ex_core) is held in reset while
// frame E arrives, and released D2 = 0..25 core cycles after E's first beat came out of the FIFO, so the
// first beat it takes may be any beat of E. E is UDP to port 7 (not for ex_rx) whose payload carries,
// from byte 48 (a beat boundary), a complete OE frame (tag E0): taken as a frame start, that would commit.
// It must never commit; F (tag C0) after it always does.
`timescale 1ns/1ps
module tb_rxrst;
    `include "ex_defs.vh"
    reg cclk = 0;  always #3.2 cclk = ~cclk;
    reg lclk = 0;  initial begin #1.1; forever #3.2 lclk = ~lclk; end
    reg crst = 1, lrst = 1;
    localparam [47:0] MAC1 = 48'h024B55000201, PM = 48'h248A076E19B0;
    localparam [31:0] IP1  = 32'h0A140002,     PIP = 32'h0A140009;
    reg rb = 0, rl = 0, ru = 0, rf = 0;  reg [63:0] rd = 0;  reg [7:0] rk = 0;
    wire sv, sl, su, sf;  wire [63:0] sd, sts;  wire [7:0] sk;
    ex_rxcdc cdc (.wr_clk(lclk), .wr_rst(lrst), .r_beat(rb), .r_tlast(rl), .r_tuser(ru), .r_tfirst(rf),
        .r_tdata(rd), .r_tkeep(rk), .r_ts(64'd0), .rd_clk(cclk),
        .s_valid(sv), .s_data(sd), .s_keep(sk), .s_last(sl), .s_user(su), .s_first(sf), .s_ts(sts));
    wire ev;  wire [288:0] ed;  wire lgp;  wire [511:0] lgr;
    ex_rx #(.LANE(2'd1), .FIRST_SYNC(1)) rx (.clk(cclk), .rst(crst), .local_mac(MAC1), .local_ip(IP1),
        .s_valid(sv), .s_data(sd), .s_keep(sk), .s_last(sl), .s_user(su), .s_first(sf), .s_ts(sts),
        .e_valid(ev), .e_data(ed), .e_pop(ev), .lg_push(lgp), .lg_rec(lgr), .lg_room(1'b1),
        .ev_frame(), .ev_dgram(), .ev_drop());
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

    // beats 0..n-1 of the built frame (n < 0: all, with the last beat)
    task sendn(input integer n);
        integer i, j, nb, m;  reg [63:0] w;  reg [7:0] kp;
        begin
            nb = (flen + 7) / 8;  m = (n < 0) ? nb : n;
            for (i = 0; i < m; i = i + 1) begin
                w = 0;  kp = 0;
                for (j = 0; j < 8; j = j + 1) if (8*i + j < flen) begin w[8*j +: 8] = fb[8*i+j]; kp[j] = 1; end
                @(negedge lclk);  rb = 1;  rd = w;  rk = kp;  rf = (i == 0);  rl = (n < 0) && (i == nb - 1);  ru = 0;
            end
            @(negedge lclk);  rb = 0;  rl = 0;  rf = 0;
        end
    endtask

    // committed datagrams: header (count), then its messages, all of one tag
    integer err = 0, ndg = 0, nC = 0, left = 0, cnt = 0, mi = 0;  reg [7:0] t0;
    always @(posedge cclk) if (ev) begin
        if (ed[288]) begin
            if (left != 0) begin err = err + 1; $display("FAIL datagram cut short (%0d messages missing)", left); end
            cnt = ed[21:16];  left = cnt;  mi = 0;  ndg = ndg + 1;
        end else begin
            if (mi == 0) t0 = ed[15:8] ^ 8'd1;       // byte 1 of message 0 = tag ^ 0 ^ 1
            if (ed[255:0] !== mpat(t0, mi)) begin err = err + 1; $display("FAIL committed message %0d is not message %0d of tag %h (mixed frames)", mi, mi, t0); end
            if (mi == 0 && t0 == 8'hC0) nC = nC + 1;
            if (mi == 0 && t0 == 8'hE0) begin err = err + 1; $display("FAIL the OE frame inside E's payload was committed (core reset)"); end
            mi = mi + 1;  left = left - 1;
        end
    end

    integer d;
    initial begin
        repeat (10) @(posedge lclk);  lrst = 0;  crst = 0;  repeat (40) @(posedge lclk);
        for (d = 0; d <= 30; d = d + 1) begin
            build(MAC1, PM, IP1, PIP, 16'd5000, 16'd9000, 16'h454F, 2, 3, 3, 0, 8'h45, 0, 0, 8'hA0);
            sendn(10);                                  // A: cut off
            @(negedge lclk);  lrst = 1;  repeat (4) @(negedge lclk);  lrst = 0;
            repeat (d) @(negedge lclk);
            build(MAC1, PM, IP1, PIP, 16'd5000, 16'd9000, 16'h454F, 2, 3, 3, 0, 8'h45, 0, 0, 8'hB0);
            sendn(-1);                                  // B, maybe into the busy window
            repeat (4) @(negedge lclk);
            build(MAC1, PM, IP1, PIP, 16'd5000, 16'd9000, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 8'hC0);
            sendn(-1);                                  // C
            repeat (60) @(negedge lclk);
        end
        // phase 2: core reset across frame E
        for (d = 0; d <= 25; d = d + 1) begin : p2
            integer i;  reg [7:0] emb [0:89];  integer elen;
            build(MAC1, PM, IP1, PIP, 16'd5000, 16'd9000, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 8'hE0);
            for (i = 0; i < 90; i = i + 1) emb[i] = fb[i];
            build(MAC1, PM, IP1, PIP, 16'd5000, 16'd7, 16'h454F, 2, 3, 3, 0, 8'h45, 0, 0, 8'h11);
            for (i = 0; i < 90; i = i + 1) fb[48 + i] = emb[i];
            flen = 138;
            @(negedge cclk);  crst = 1;
            fork
                sendn(-1);
                begin wait (sv && sf);  repeat (d) @(negedge cclk);  crst = 0; end
            join
            repeat (20) @(negedge lclk);
            build(MAC1, PM, IP1, PIP, 16'd5000, 16'd9000, 16'h454F, 2, 1, 1, 0, 8'h45, 0, 0, 8'hC0);
            sendn(-1);
            repeat (60) @(negedge lclk);
        end
        repeat (200) @(posedge cclk);
        if (nC != 31 + 26) begin err = err + 1; $display("FAIL C committed %0d times of 57", nC); end
        if (err == 0) $display("PASS rxrst: %0d datagrams committed, none mixed, C every time", ndg);
        else $display("FAIL rxrst: %0d errors", err);
        $finish;
    end
endmodule
