// tb_logrst: ex_log across a core reset (rtl-hls, 2026-12-04; the k7_trader tr_log bug of the same shape, verif-am
// on HW). Records are pushed from every source in the cycles right after the reset is released (as the engine tap,
// ex_rx and ex_regs would after a core reset with traffic in flight). The URAM FIFO's write side is busy for a while
// after a reset (xpm wr_rst_busy); no record may be lost then: LOG_DROPS stays 0 and the records come out with
// log_seq 1, 2, ... without a gap. Also prints how long the write side was busy. MUT_LOG_NOHOLD must FAIL.
`timescale 1ns/1ps
module tb_logrst;
    localparam integer NS = 6;
    reg clk = 0, uclk = 0;
    always #3.2 clk = ~clk;
    always #2.0 uclk = ~uclk;
    reg rst = 1, urst = 1;
    reg  [NS-1:0] push = 0;  reg [NS*512-1:0] rec = 0;  wire [NS-1:0] room, room2;
    wire [31:0] drops, seq_last;  wire dm_valid, dm_rec;  wire [511:0] dm_data;
    reg [63:0] now_ns = 0;
    always @(posedge clk) now_ns <= now_ns + 6;
    ex_log #(.NS(NS)) dut (.clk(clk), .rst(rst), .now_ns(now_ns), .push(push), .rec(rec), .room(room), .room2(room2),
        .kind_en(9'h1FF), .clr_v(1'b0), .clr_rec(512'd0), .clr_busy(), .drops(drops), .seq_last(seq_last),
        .uclk(uclk), .urst(urst), .rd_count(1'b0), .rd_data(1'b0), .clear(1'b0), .rdata(), .pio_off(1'b1),
        .dm_valid(dm_valid), .dm_data(dm_data), .dm_rec(dm_rec), .dm_pop(dm_valid));
    // every record leaving through the DMA port
    int got = 0, errors = 0;  bit [31:0] want = 1;
    always @(posedge uclk) if (dm_valid && dm_rec) begin
        if (dm_data[159:128] != want) begin
            if (errors < 5) $display("FAIL record %0d: log_seq %0d, want %0d (a gap: records lost)", got, dm_data[159:128], want);
            errors++;
        end
        want = dm_data[159:128] + 1;  got++;
    end
    int busy = 0;  bit counting = 0;
    always @(posedge clk) if (counting && dut.wr_busy) busy++;
    int pushed = 0;
    task automatic burst(input int n);   // n cycles, a record from every source with room in each
        for (int c = 0; c < n; c++) begin
            @(negedge clk);
            for (int s = 0; s < NS; s++) begin
                push[s] = room[s];
                rec[512*s +: 512] = {256'd0, 32'd0, 16'd0, 16'(s), 32'd0, 32'd0, 16'd0, 16'd1, 16'd0, 8'h20, 72'd0};
                if (room[s]) pushed++;
            end
        end
        @(negedge clk); push = 0;
    endtask
    initial begin
        repeat (20) @(posedge clk); urst = 0;
        repeat (5) @(posedge clk); rst = 0; counting = 1;
        burst(40);                          // right after the first reset
        repeat (2000) @(posedge clk);
        $display("after the first reset: write side busy %0d cycles; %0d records pushed, %0d out, LOG_DROPS %0d", busy, pushed, got, drops);
        if (drops != 0 || got != pushed) errors++;
        // a core reset mid-run, records pushed in the cycles after its release (seq restarts at 1 with the reset)
        @(posedge clk); rst = 1; repeat (10) @(posedge clk); rst = 0; busy = 0; want = 1; pushed = 0; got = 0;
        burst(40);
        repeat (2000) @(posedge clk);
        $display("after a core reset: write side busy %0d cycles; %0d records pushed, %0d out, LOG_DROPS %0d", busy, pushed, got, drops);
        if (drops != 0 || got != pushed) errors++;
        if (errors == 0) $display("PASS logrst: no record lost across a reset");
        else $display("FAIL logrst: %0d errors", errors);
        $finish;
    end
endmodule
