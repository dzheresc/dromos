`timescale 1ns / 1ps
// Small synchronous FIFO (LUTRAM, first word fall-through) for log records and messages
// (from k7_trader's tr_lfifo). Pushing into a full FIFO drops the entry; `room` says when not to.
`default_nettype none
module ex_lfifo #(
    parameter integer W  = 512,
    parameter integer AW = 4            // depth 2^AW
) (
    input  wire         clk, rst,
    input  wire         push,
    input  wire [W-1:0] d,
    output wire         room,
    output wire         room2,          // at least two free entries
    output wire         valid,
    output wire [W-1:0] q,
    input  wire         pop
);
    (* ram_style = "distributed" *) reg [W-1:0] mem [0:(1<<AW)-1];
    reg [AW:0] wp = 0, rp = 0;
    // the fill count at the pointers' width: unsized, (wp - rp) is evaluated at 32 bits against
    // (1 << AW) and goes negative once wp has wrapped below rp (review of #54: a full FIFO then
    // reported room and a push overwrote the oldest entry)
    wire [AW:0] cnt = wp - rp;
    assign room  = cnt != (1 << AW);
    assign room2 = cnt <= (1 << AW) - 2;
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
