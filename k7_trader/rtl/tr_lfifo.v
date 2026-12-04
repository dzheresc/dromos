// Small synchronous FIFO (LUTRAM, first word fall-through) for log records and messages.
// Pushing into a full FIFO is a caller bug (the entry is ignored).
`default_nettype none
module tr_lfifo #(
    parameter integer W  = 512,
    parameter integer AW = 4            // depth 2^AW
) (
    input  wire         clk, rst,
    input  wire         push,
    input  wire [W-1:0] d,
    output wire         room,
    output wire         room2,          // >= 2 free: for a caller whose push is registered (decided a cycle early)
    output wire         valid,
    output wire [W-1:0] q,
    input  wire         pop
);
    (* ram_style = "distributed" *) reg [W-1:0] mem [0:(1<<AW)-1];
    // (#17 N4) the write pointer drives the LUTRAM write address of every column (513-bit records in tr_log):
    // let Vivado replicate it
    (* max_fanout = 32 *) reg [AW:0] wp = 0;
    reg [AW:0] rp = 0;
    // the fill count at the pointers' own width: `wp - rp` against the 32-bit `1 << AW` would be a
    // 32-bit difference, wrong once wp has wrapped and rp not (room 1 while full, room2 0 while not)
    wire [AW:0] cnt = wp - rp;
    assign room  = cnt != (1 << AW);
    assign room2 = cnt < (1 << AW) - 1;
    assign valid = wp != rp;
    assign q     = mem[rp[AW-1:0]];
    always @(posedge clk) begin
        if (push & room) mem[wp[AW-1:0]] <= d;
        if (rst) begin
            wp <= 0;  rp <= 0;
        end else begin
            if (push & room) wp <= wp + 1'b1;
            if (pop & valid) rp <= rp + 1'b1;
        end
    end
endmodule
`default_nettype wire
