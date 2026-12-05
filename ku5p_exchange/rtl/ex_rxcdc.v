`timescale 1ns / 1ps
// ku5p_exchange lane RX -> core crossing for the cut-through RX tap (one per OE lane): an async FIFO (a
// low-latency LUTRAM one since 0x0010000F, below; an xpm_fifo_async before), plus a whole-frame write gate.
//
// The FIFO takes no writes while the lane is in reset (lane_rxrst; with the xpm FIFO also wr_rst_busy after it) or
// full. A
// frame whose first beats fall into that window would lose its head, r_tfirst included, and its tail
// would reach ex_rx as the continuation of whatever frame ex_rx was in, e.g. one cut off by the same
// reset: ex_rx could then commit that frame's header with messages from the new frame's bytes (it checks
// only that enough bytes arrived; the FCS on the last beat is the new frame's own). So the gate decides
// once per frame, at its first beat: a frame that starts while the FIFO is (or was, in this frame) not
// writable (in reset, reset-busy or full) is not written at all, not one beat of it; one that meets such a
// state midway is not written from there on (it lacks its last beat, and ex_rx rolls it back at the next
// s_first). A frame cut by a reset is always followed by a
// frame whose first beat is written (with s_first), and ex_rx rolls the cut one back then.
`default_nettype none
module ex_rxcdc #(
    parameter integer RD_REG = 0              // 0: async read into ex_rx (0x00100012; the route gate RXCDC DATA bounds it); 1: registered (+6.4 ns)
) (
    input  wire         wr_clk, wr_rst,       // lane RX clock and reset
    input  wire         r_beat, r_tlast, r_tuser, r_tfirst,
    input  wire [63:0]  r_tdata,
    input  wire [7:0]   r_tkeep,
    input  wire [63:0]  r_ts,
    input  wire         rd_clk,               // core clock
    output wire         s_valid,
    output wire [63:0]  s_data,
    output wire [7:0]   s_keep,
    output wire         s_last, s_user, s_first,
    output wire [63:0]  s_ts
);
    // ---------------- the crossing (0x0010000F; was an xpm_fifo_async FWFT: 7.6 core cycles first beat in -> out) ----
    // A 64-entry LUTRAM FIFO, Gray pointers through 2-flop synchronizers both ways, asynchronous read: a beat written
    // at a lane edge is visible to ex_rx once its write pointer has passed the 2 core-clock sync stages. The lane RX
    // clock is recovered from the link partner and the core clock comes from the system oscillator (plesiochronous),
    // so this stays a real async FIFO. It has no reset at all: the pointers only move forward. The FIFO never needed
    // one for frame integrity: the whole-frame gate below decides what enters, and a frame cut by a lane reset just
    // lacks its last beat (ex_rx rolls it back at the next s_first), whether its buffered beats come out or not
    // (tb_rr / tb_rrfull: 0 headless / glued with and without a flush on reset). The lane reset only blocks writes.
    localparam integer AW = 6;
    function [AW:0] b2g(input [AW:0] b); b2g = b ^ (b >> 1); endfunction
    (* ram_style = "distributed" *) reg [138:0] mem [0:(1 << AW) - 1];
    // write side (lane RX clock)
    reg  [AW:0] wp = 0, wpg = 0;
    (* ASYNC_REG = "TRUE" *) reg [AW:0] rxq_rpg_s1 = 0, rxq_rpg_s2 = 0;
`ifdef MUT_RXQ_NOFULL
    wire        wfull = 1'b0;                                       // mutant: a full FIFO does not block
`else
    wire        wfull = wpg == {~rxq_rpg_s2[AW:AW-1], rxq_rpg_s2[AW-2:0]};
`endif
    // read side (core clock)
    reg  [AW:0] rp = 0, rpg = 0;
    (* ASYNC_REG = "TRUE" *) reg [AW:0] rxq_wpg_s1 = 0, rxq_wpg_s2 = 0;

    // wr_rst (lane_rxrst) is asserted asynchronously (qsfp10g rst_sync's preset): it must not reach the reset-less
    // pointers' next state combinationally, or an edge inside wp's setup window could leave wp / wpg inconsistent
    // for good (review-am B1 on #22, as tr_rxcdc f6333e5). A plain 2-flop synchronizer in wr_clk; it holds while the
    // lane clock is stopped (wr_rst stays high then). The 2 cycles it adds are harmless: the MAC, reset by the same
    // signal, sends nothing, and a frame already running is cut 2 beats later instead (tb_rr / tb_rrraw).
    (* ASYNC_REG = "TRUE" *) reg [1:0] rxq_wrst_s = 2'b11;
    always @(posedge wr_clk) rxq_wrst_s <= {rxq_wrst_s[0], wr_rst};
    reg  skip = 1'b0;                          // the current frame is not written
    wire blocked = rxq_wrst_s[1] | wfull;      // full: a mid-frame beat would be lost (the core clock stalled)
`ifdef MUT_RXQ_NOGATE
    wire skip_now = blocked;                                        // mutant: per-beat only, no whole-frame decision
`else
    wire skip_now = r_tfirst ? blocked : (skip | blocked);
`endif
    always @(posedge wr_clk)
        if (r_beat) skip <= r_tlast ? 1'b0 : skip_now;
        else if (blocked) skip <= 1'b1;        // (a frame in progress across a reset: the rest is not written)
    wire wen = r_beat & ~skip_now;

    always @(posedge wr_clk) begin
        rxq_rpg_s1 <= rpg;  rxq_rpg_s2 <= rxq_rpg_s1;
        if (wen & ~wfull) begin
            mem[wp[AW-1:0]] <= {r_tfirst, r_ts, r_tuser, r_tlast, r_tkeep, r_tdata};
            wp <= wp + 1'b1;  wpg <= b2g(wp + 1'b1);
        end
    end
    wire        e = rpg == rxq_wpg_s2;
    always @(posedge rd_clk) begin
        rxq_wpg_s1 <= wpg;  rxq_wpg_s2 <= rxq_wpg_s1;
        if (!e) begin rp <= rp + 1'b1;  rpg <= b2g(rp + 1'b1); end
    end
    wire [138:0] qa = mem[rp[AW-1:0]];
    reg  [138:0] q_r = 139'd0;
    reg          v_r = 1'b0;
    always @(posedge rd_clk) begin q_r <= qa;  v_r <= ~e; end
    wire [138:0] q = (RD_REG != 0) ? q_r : qa;
    assign s_valid = (RD_REG != 0) ? v_r : ~e;
    assign s_data = q[63:0];  assign s_keep = q[71:64];
    assign s_last = q[72];  assign s_user = q[73];  assign s_ts = q[137:74];  assign s_first = q[138];
endmodule
`default_nettype wire
