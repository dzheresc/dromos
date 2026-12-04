// ex_rx with its buffer full (review-am B1 on ku5p-fcsrel): the reader is stopped, 129 count-0 datagrams fill all
// 129 places (128 entries + the read-side output register), then a count-1 datagram finds the buffer full at its
// header reservation (beat 4): it must be dropped (E_FIFO_FULL) and must not touch any committed entry. With the early
// header write ignoring ovf, its header was written into the slot of the oldest unread entry. Then the reader drains
// everything: 129 header entries with seq 0..128 in order, intact. MUT_HWR_OVF (the early write without ~ovf) FAILs.
`timescale 1ns/1ps
module tb_rxfull;
    `include "ex_defs.vh"
    reg clk = 0; always #3.2 clk = ~clk;
    reg rst = 1;
    reg [63:0] now = 0; always @(posedge clk) now <= now + 1;
    localparam [47:0] MAC1 = 48'h024B55000201, PM = 48'h248A076E19B0;
    localparam [31:0] IP1 = 32'h0A140002, PIP = 32'h0A140001;
    reg sv = 0, sl = 0, su = 0, sf = 0;  reg [63:0] sd = 0, sts = 0;  reg [7:0] sk = 0;
    reg pop_en = 0;  wire ev, lgp;  wire [288:0] ed;  wire [511:0] lgr;
    ex_rx #(.LANE(2'd1)) dut (.clk(clk), .rst(rst), .local_mac(MAC1), .local_ip(IP1),
        .s_valid(sv), .s_data(sd), .s_keep(sk), .s_last(sl), .s_user(su), .s_first(sf), .s_ts(sts),
        .e_valid(ev), .e_data(ed), .e_pop(pop_en & ev),
        .lg_push(lgp), .lg_rec(lgr), .lg_room(1'b1), .ev_frame(), .ev_dgram(), .ev_drop());
    reg [7:0] fb [0:2047];  integer flen;
    task put16be(input integer o, input [15:0] v); begin fb[o] = v[15:8]; fb[o+1] = v[7:0]; end endtask
    task put32be(input integer o, input [31:0] v); begin put16be(o, v[31:16]); put16be(o+2, v[15:0]); end endtask
    task build(input [31:0] seq, input integer nm);
        integer i; reg [15:0] ul;
        begin
            for (i = 0; i < 2048; i = i + 1) fb[i] = 0;
            for (i = 0; i < 6; i = i + 1) begin fb[i] = MAC1[47-8*i -: 8]; fb[6+i] = PM[47-8*i -: 8]; end
            put16be(12, 16'h0800);
            ul = 16'd24 + 16'd32 * nm;
            fb[14] = 8'h45; put16be(16, 16'd20 + ul); fb[22] = 64; fb[23] = 17;
            put32be(26, PIP); put32be(30, IP1); put16be(34, 16'd9001); put16be(36, 16'd9000); put16be(38, ul);
            fb[42] = 8'h4F; fb[43] = 8'h45; fb[44] = nm; fb[45] = 2;
            fb[46] = seq[7:0]; fb[47] = seq[15:8]; fb[48] = seq[23:16]; fb[49] = seq[31:24];
            for (i = 0; i < 32 * nm; i = i + 1) fb[58 + i] = 8'hC0 + (i & 15);
            flen = 58 + 32 * nm;  if (flen < 60) flen = 60;
        end
    endtask
    task send;
        integer i, j, nb; reg [63:0] w; reg [7:0] kp;
        begin
            nb = (flen + 7) / 8;
            for (i = 0; i < nb; i = i + 1) begin
                w = 0; kp = 0;
                for (j = 0; j < 8; j = j + 1) if (8*i + j < flen) begin w[8*j +: 8] = fb[8*i+j]; kp[j] = 1; end
                @(negedge clk); sv = 1; sd = w; sk = kp; sf = (i == 0); sl = (i == nb - 1); su = 0; sts = now;
            end
            @(negedge clk); sv = 0; sl = 0; sf = 0;
            repeat (3) @(negedge clk);
        end
    endtask
    reg [288:0] got [0:1023];  integer ng = 0, nl = 0;  reg [15:0] code = 0;
    always @(posedge clk) begin
        if (pop_en && ev) begin got[ng] = ed; ng = ng + 1; end
        if (lgp) begin nl = nl + 1; code = lgr[111:96]; end
    end
    integer i, err = 0;
    initial begin
        repeat (5) @(negedge clk); rst = 0; repeat (5) @(negedge clk);
        for (i = 0; i < 129; i = i + 1) begin build(i, 0); send; end
        build(32'h1000, 1); send;                       // finds the buffer full at its header reservation
        repeat (20) @(negedge clk);
        pop_en = 1;  repeat (400) @(negedge clk);
        if (ng != 129) begin $display("FAIL %0d entries read, want 129", ng); err++; end
        for (i = 0; i < ng && i < 129; i = i + 1)
            if (got[i][288] !== 1'b1 || got[i][63:32] !== i) begin
                if (err < 5) $display("FAIL entry %0d: header %b seq %0d, want a header with seq %0d", i, got[i][288], got[i][63:32], i);
                err++;
            end
        if (nl != 1 || code != E_FIFO_FULL) begin $display("FAIL %0d drop records, code %h, want 1 E_FIFO_FULL", nl, code); err++; end
        if (err == 0) $display("PASS rxfull: 129 committed headers intact, the overflowing datagram dropped (E_FIFO_FULL)");
        else $display("FAIL rxfull: %0d errors", err);
        $finish;
    end
endmodule
