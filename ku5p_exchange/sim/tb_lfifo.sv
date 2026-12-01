// ex_lfifo past a pointer wrap (review of #54): with AW = 4 the pointers are 5 bits. After 20
// pushes / pops, fill it to full (wp wraps to 4 while rp is 20): room must go low exactly at 16
// entries (room2 at 15), a 17th push must be refused, and the 16 entries must come out unchanged.
`timescale 1ns/1ps
module tb_lfifo;
    reg clk = 0; always #2 clk = ~clk;
    reg rst = 1, push = 0, pop = 0;  reg [31:0] d = 0;
    wire room, room2, valid;  wire [31:0] q;
    ex_lfifo #(.W(32), .AW(4)) f (.clk(clk), .rst(rst), .push(push), .d(d), .room(room), .room2(room2),
                                  .valid(valid), .q(q), .pop(pop));
    integer i, err = 0;
    initial begin
        repeat (3) @(negedge clk); rst = 0;
        for (i = 0; i < 20; i = i + 1) begin
            @(negedge clk); push = 1; d = 32'hA000 + i;  @(negedge clk); push = 0; pop = 1; @(negedge clk); pop = 0;
        end
        for (i = 0; i < 16; i = i + 1) begin
            @(negedge clk);
            if (!room) begin $display("FAIL no room at %0d entries", i); err = err + 1; end
            if (room2 !== (i <= 14)) begin $display("FAIL room2 at %0d entries: %b", i, room2); err = err + 1; end
            push = 1; d = 32'hB000 + i;
        end
        @(negedge clk); push = 0;
        if (room) begin $display("FAIL room with 16 entries after the wrap (wp %0d rp %0d)", f.wp, f.rp); err = err + 1; end
        push = 1; d = 32'hDEAD; @(negedge clk); push = 0;       // refused
        for (i = 0; i < 16; i = i + 1) begin
            if (!valid || q !== 32'hB000 + i) begin $display("FAIL entry %0d: %h (valid %b)", i, q, valid); err = err + 1; end
            pop = 1; @(negedge clk); pop = 0;
        end
        if (valid) begin $display("FAIL extra entry %h", q); err = err + 1; end
        if (!err) $display("PASS lfifo: full past the wrap, 17th push refused, 16 entries intact");
        $finish;
    end
endmodule
