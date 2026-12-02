// Log loss accounting under backpressure (PR #59 review): an ex_rx gets back-to-back bad-version OE
// frames (one drop record each, now pushed unconditionally) into ex_log port 1, while ports 0 and 2 are
// pushed every cycle by the TB, so the arbiter (1 record per cycle) falls behind and source FIFOs fill.
// Checks: ex_rx pushes exactly one record per dropped frame; LOG_DROPS == every refused push (counted
// here, several per cycle possible); records written (log seq) + LOG_DROPS == all pushes.
`timescale 1ns/1ps
module tb_logdrop;
    `include "ex_defs.vh"
    reg clk = 0; always #3.2 clk = ~clk;
    reg uclk = 0; always #2 uclk = ~uclk;
    reg rst = 1;
    localparam [47:0] MAC2 = 48'h024B55000301;  localparam [31:0] IP2 = 32'h0A1E0001;
    reg sv = 0, sl = 0;  reg [63:0] sd = 0;  reg [7:0] sk = 0;
    wire rx_push;  wire [511:0] rx_rec;  wire ev_drop;
    ex_rx #(.LANE(2'd2)) rx (.clk(clk), .rst(rst), .local_mac(MAC2), .local_ip(IP2),
        .s_valid(sv), .s_data(sd), .s_keep(sk), .s_last(sl), .s_user(1'b0), .s_first(1'b0), .s_ts(64'd0),
        .e_valid(), .e_data(), .e_pop(1'b1), .lg_push(rx_push), .lg_rec(rx_rec), .lg_room(1'b0),
        .ev_frame(), .ev_dgram(), .ev_drop(ev_drop));
    reg  [1:0] tbp = 2'b00;
    wire [2:0] push = {tbp[1], rx_push, tbp[0]};
    wire [2:0] room, room2;
    wire [31:0] drops, seq;
    ex_log #(.NS(3)) lg (.clk(clk), .rst(rst), .now_ns(64'd0), .push(push),
        .rec({{K_STATE, 504'd0} >> 0, rx_rec, 512'd0 | {8'd0, 8'h20, 8'd1, 64'd0}}),
        .room(room), .room2(room2), .kind_en(9'h1FF), .clr_v(1'b0), .clr_rec(512'd0), .clr_busy(),
        .drops(drops), .seq_last(seq), .uclk(uclk), .urst(rst), .rd_count(1'b0), .rd_data(1'b0),
        .clear(1'b0), .rdata(), .pio_off(1'b0), .dm_valid(), .dm_data(), .dm_rec(), .dm_pop(1'b0));
    integer npush = 0, nref = 0, nrx = 0, ndrop = 0, i, j, k, err = 0;
    always @(posedge clk) if (!rst) begin
        for (k = 0; k < 3; k = k + 1) if (push[k]) begin npush = npush + 1; if (!room[k]) nref = nref + 1; end
        if (rx_push) nrx = nrx + 1;
        if (ev_drop) ndrop = ndrop + 1;
    end
    // a 90-byte OE datagram with version 1 (dropped: E_VERSION)
    reg [7:0] fb [0:95];
    task frame;
        integer b, q;  reg [63:0] w;  reg [7:0] kp;
        begin
            for (b = 0; b < 96; b = b + 1) fb[b] = 0;
            for (b = 0; b < 6; b = b + 1) fb[b] = MAC2[47-8*b -: 8];
            fb[12] = 8'h08; fb[14] = 8'h45; {fb[16], fb[17]} = 16'd76; fb[23] = 17;
            {fb[30], fb[31], fb[32], fb[33]} = IP2; {fb[36], fb[37]} = 16'd9000; {fb[38], fb[39]} = 16'd56;
            fb[42] = 8'h4F; fb[43] = 8'h45; fb[44] = 1; fb[45] = 1;
            for (b = 0; b < 90; b = b + 8) begin
                w = 0; kp = 0;
                for (q = 0; q < 8; q = q + 1) if (b + q < 90) begin w[8*q +: 8] = fb[b+q]; kp[q] = 1; end
                @(negedge clk); sv = 1; sd = w; sk = kp; sl = (b + 8 >= 90);
            end
            @(negedge clk); sv = 0; sl = 0;
        end
    endtask
    initial begin
        repeat (20) @(negedge clk); rst = 0; repeat (20) @(negedge clk);
        tbp = 2'b11;                                   // backpressure: two ports push every cycle
        for (i = 0; i < 60; i = i + 1) frame;
        tbp = 2'b00;
        repeat (200) @(negedge clk);                    // source FIFOs drain into the URAM FIFO
        if (nrx != ndrop || ndrop != 60) begin $display("FAIL ex_rx records %0d for %0d drops (want 60)", nrx, ndrop); err = err + 1; end
        if (nref == 0) begin $display("FAIL no push was refused: no backpressure"); err = err + 1; end
        if (drops !== nref) begin $display("FAIL LOG_DROPS %0d, refused pushes %0d", drops, nref); err = err + 1; end
        if (seq + drops !== npush) begin $display("FAIL written %0d + dropped %0d != pushed %0d", seq, drops, npush); err = err + 1; end
        if (!err) $display("PASS logdrop: %0d pushes, %0d written, %0d refused = LOG_DROPS %0d, %0d ex_rx drop records", npush, seq, nref, drops, nrx);
        $finish;
    end
endmodule
