`timescale 1ns / 1ps
// ku5p_exchange lane TX crossing for the 2-beat/cycle ex_tx (ku5p-symtx, doc/symeng.md "ex_tx: 2 beats per core
// cycle"): core clock -> lane TX clock, 128 bits (two 64-bit beats, keep 16) in, 64 bits out to ex_txgate.
// An axis_async_fifo of 128-bit words (not a frame FIFO; a core reset cuts a frame with tlast + tuser, as before),
// then a combinational 2:1 half-select: the lower beat, then the upper one if its keep is not 0; the FIFO word is
// popped with its last half; tlast / tuser go out on the last half only. No output register: the stock
// axis_async_fifo_adapter's registered downsizer cost a lane cycle on every frame (+6.4 ns, micro-bench).
// Writer rules (ex_tx): a word's upper keep is 0 only on a frame's last word (an odd beat count); a word with
// tlast has lower keep != 0.
`default_nettype none
module ex_txw #(
    parameter integer DEPTH = 2048
) (
    input  wire         s_clk, s_rst,
    input  wire [127:0] s_tdata,
    input  wire [15:0]  s_tkeep,
    input  wire         s_tvalid,
    output wire         s_tready,
    input  wire         s_tlast,
    input  wire         m_clk, m_rst,
    output wire [63:0]  m_tdata,
    output wire [7:0]   m_tkeep,
    output wire         m_tvalid,
    input  wire         m_tready,
    output wire         m_tlast,
    output wire         m_tuser
);
    wire [127:0] qd;  wire [15:0] qk;  wire qv, ql, qu, qr;
    axis_async_fifo #(.DEPTH(DEPTH * 16), .DATA_WIDTH(128), .KEEP_ENABLE(1), .KEEP_WIDTH(16), .LAST_ENABLE(1),
                      .ID_ENABLE(0), .DEST_ENABLE(0), .USER_ENABLE(1), .USER_WIDTH(1), .FRAME_FIFO(0), .DROP_WHEN_FULL(0))
    f (.s_clk(s_clk), .s_rst(s_rst),
       .s_axis_tdata(s_tdata), .s_axis_tkeep(s_tkeep), .s_axis_tvalid(s_tvalid), .s_axis_tready(s_tready),
       .s_axis_tlast(s_tlast), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(1'b0),
       .m_clk(m_clk), .m_rst(m_rst),
       .m_axis_tdata(qd), .m_axis_tkeep(qk), .m_axis_tvalid(qv), .m_axis_tready(qr), .m_axis_tlast(ql),
       .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(qu),
       .s_status_overflow(), .s_status_bad_frame(), .s_status_good_frame(),
       .m_status_overflow(), .m_status_bad_frame(), .m_status_good_frame());
    reg  hi = 1'b0;                            // the lower beat of the head word has gone out
`ifdef MUT_TXW_NOKEEP
    wire lastseg = hi;                         // mutant: the upper half always sent (an odd frame gets a 0-keep beat)
`else
    wire lastseg = hi | (qk[15:8] == 8'd0);    // this half is the word's last
`endif
    assign m_tdata  = hi ? qd[127:64] : qd[63:0];
    assign m_tkeep  = hi ? qk[15:8] : qk[7:0];
    assign m_tvalid = qv;
    assign m_tlast  = ql & lastseg;
`ifdef MUT_TXW_NOUSER
    assign m_tuser  = 1'b0;                    // mutant: a frame cut by a core reset goes out as a short good frame
`else
    assign m_tuser  = qu & lastseg;
`endif
    assign qr       = m_tready & lastseg;
    always @(posedge m_clk)
        if (m_rst) hi <= 1'b0;
        else if (qv & m_tready) hi <= ~lastseg;
endmodule
`default_nettype wire
