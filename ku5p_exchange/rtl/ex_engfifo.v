`timescale 1ns / 1ps
// ku5p_exchange: one match_engine ap_fifo output (oe_out / md_out, ME_FIFO) into ex_tap's valid / ready port, with no
// register on the way (the AXIS register slice it replaces cost a cycle per word, and a stall per back-to-back word).
// The engine writes (din / write) only while full_n; full_n is a register (the skid is empty), so it never depends
// combinationally on the tap or on the engine's other port (the engine writes oe_out and md_out in the same state,
// each blocked by both full_n's). A word the tap does not grant in its write cycle goes into the one-word skid and is
// offered first from the next cycle; the engine waits (full_n low) until the tap has taken it.
`default_nettype none
module ex_engfifo #(
    parameter integer W = 280
) (
    input  wire         clk, rst,
    // engine side (ap_fifo)
    input  wire [W-1:0] e_din,
    input  wire         e_write,
    output wire         e_full_n,
    // tap side
    output wire         t_valid,
    output wire [W-1:0] t_data,
    input  wire         t_ready,
    output wire         t_held          // the word offered now is the skid's (registered): ex_tap's input arbitration
);
    reg         sv = 1'b0;
    reg [W-1:0] sd = {W{1'b0}};
`ifdef MUT_SKID_LAST
    assign e_full_n = 1'b1;                    // mutant: the engine writes while the skid holds a word
`else
    assign e_full_n = ~sv;
`endif
    assign t_valid  = sv | e_write;
    assign t_data   = sv ? sd : e_din;
    assign t_held   = sv;
    always @(posedge clk) begin
`ifdef MUT_SKID_NOCAPTURE
        if (sv & t_ready) sv <= 1'b0;                                       // mutant: an ungranted word is lost
`elsif MUT_SKID_LAST
        if (sv & t_ready & ~e_write) sv <= 1'b0;
        else if (e_write & ~(t_ready & ~sv)) begin sv <= 1'b1;  sd <= e_din; end   // overwrites a held word
`else
        if (sv) begin
            if (t_ready) sv <= 1'b0;
        end else if (e_write & ~t_ready) begin
            sv <= 1'b1;  sd <= e_din;
        end
`endif
        if (rst) sv <= 1'b0;
    end
endmodule
`default_nettype wire
