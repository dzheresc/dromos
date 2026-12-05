`timescale 1ns / 1ps
// k7_trader RX crossing, MAC RX (rx_clk, the recovered and gated RX PCS clock) -> tx_clk (the trader core), cut-through:
// a low-latency LUTRAM async FIFO (after ku5p_exchange ex_rxcdc.v) in place of the axis_async_fifo 512 (RAM_PIPELINE 1)
// of 0x0011000C and before: the first beat is out 2 core cycles sooner (tb_macpath).
//
// The FIFO: 2^AW entries of {first, user, last, keep, data}, Gray pointers through 2-flop synchronizers both ways,
// asynchronous (LUTRAM) read. A beat written at an rx_clk edge is visible once its write pointer has passed the 2
// tx_clk sync stages. The two clocks are plesiochronous (the far end's TX clock vs our SFP refclk), both gated 1 in 33
// by the gearboxes, so this stays a real async FIFO. The pointers have no reset: they only move forward.
//
// Frames, because tr_rx (and the responder's frame FIFO) find a frame's start as the first beat after a last, and so
// must never see a frame without its last beat or a beat without its head:
//  write side: first = the first beat after a last (or after wr_rst, synchronized into wr_clk). The whole-frame gate decides once per frame, at
//    its first beat: a frame that starts while the FIFO is not writable (wr_rst, full) is not written at all; one that
//    meets such a state midway is not written from there on (it lacks its last beat).
//  read side (the output is a frame stream again):
//    - a beat without first while the output is not in a frame is dropped (headless: the tail of a frame cut by a
//      reset or the gate, or of one whose head went out during the trader reset hold below);
//    - a cut frame is closed with one extra beat, last = 1 and user = 1 (bad frame, as the axis_async_fifo's own
//      reset termination; its data / keep are don't-care): when a first beat comes while the output is in a frame
//      (the read waits that cycle), when wr_rst is seen (a level, through 2 tx_clk flops: it works with the RX
//      clock stopped in a GT reset), and when the FIFO stays empty for TMO core cycles inside a frame (the MAC
//      sends a frame's beats back to back; only the 1-in-33 clock gaps and the crossing phase leave the output empty
//      for 1-2 cycles). So a frame cut midway gets its (bad) verdict promptly, as before (FCS speculation waits on it);
//    - rd_rst, and HOLD cycles after it: no output, the output frame state is cleared, and beats read are dropped
//      (top.v releases tr_shell one cycle after trader_port: a first beat in that cycle would leave tr_shell a
//      headless frame). The axis_async_fifo was reset by rd_rst (and emptied).
`default_nettype none
module tr_rxcdc #(
    parameter integer AW     = 5,             // 32 entries
    parameter integer TMO    = 8,             // empty core cycles inside a frame before it is closed as cut
    parameter integer HOLD   = 2,             // core cycles after rd_rst without output
    parameter integer RD_REG = 0              // timing fallback: 1 registers the output (+1 core cycle, 6.2 ns)
) (
    input  wire         wr_clk, wr_rst,       // MAC RX clock and reset (a register: rst_sync, asynchronous assert)
    input  wire         s_valid, s_last, s_user,
    input  wire [63:0]  s_data,
    input  wire [7:0]   s_keep,
    input  wire         rd_clk, rd_rst,       // core clock and reset
    output wire         m_valid,
    output wire [63:0]  m_data,
    output wire [7:0]   m_keep,
    output wire         m_last, m_user
);
    localparam integer W = 75;
    function [AW:0] b2g(input [AW:0] b); b2g = b ^ (b >> 1); endfunction
    (* ram_style = "distributed" *) reg [W-1:0] mem [0:(1 << AW) - 1];

    reg  [AW:0] wp = 0, wpg = 0;            // write pointer (rx_clk)
    reg  [AW:0] rp = 0, rpg = 0;            // read pointer (tx_clk)

    // ---------------- write side (rx_clk) ----------------
    (* ASYNC_REG = "TRUE" *) reg [AW:0] rxq_rpg_s1 = 0, rxq_rpg_s2 = 0;
`ifdef MUT_RXQ_NOFULL
    wire        wfull = 1'b0;                                       // mutant: a full FIFO does not block
`else
    wire        wfull = wpg == {~rxq_rpg_s2[AW:AW-1], rxq_rpg_s2[AW-2:0]};
`endif
    // wr_rst into the write clock: 2 synchronous flops (review-am, #23). wr_rst is asserted asynchronously (eth10g
    // rst_sync), so it must not reach the reset-less write pointer's next state (blocked -> wen -> wp) directly.
    // While the synchronized reset is high (it lasts >= 1 edge after the RX clock restarts: rst_sync holds wr_rst for
    // its stages) and no beat comes, the frame state clears; beats in that window belong to the MAC's new session
    // (the MAC itself is reset by wr_rst) and are tracked as frames but not written (blocked).
    (* ASYNC_REG = "TRUE" *) reg rxq_wrstw_s1 = 1'b1, rxq_wrstw_s2 = 1'b1;
    wire        wrst = rxq_wrstw_s2;
    reg         inw = 1'b0;                   // the MAC output is inside a frame
    wire        wfirst = ~inw;
    reg         skip = 1'b0;                  // the current frame is not written (from here on)
    wire        blocked = wrst | wfull;
`ifdef MUT_RXQ_NOGATE
    wire        skip_now = blocked;                                 // mutant: per-beat only, no whole-frame decision
`else
    wire        skip_now = wfirst ? blocked : (skip | blocked);
`endif
    wire        wen = s_valid & ~skip_now;
    always @(posedge wr_clk) begin
        rxq_rpg_s1 <= rpg;  rxq_rpg_s2 <= rxq_rpg_s1;
        rxq_wrstw_s1 <= wr_rst;  rxq_wrstw_s2 <= rxq_wrstw_s1;
        if (s_valid) begin inw <= ~s_last;  skip <= s_last ? 1'b0 : skip_now; end
        else begin
            if (blocked) skip <= 1'b1;
            if (wrst) inw <= 1'b0;
        end
        if (wen) begin
            mem[wp[AW-1:0]] <= {wfirst, s_user, s_last, s_keep, s_data};
            wp <= wp + 1'b1;  wpg <= b2g(wp + 1'b1);
        end
    end

    // ---------------- read side (tx_clk) ----------------
    (* ASYNC_REG = "TRUE" *) reg [AW:0] rxq_wpg_s1 = 0, rxq_wpg_s2 = 0;
    // wr_rst into the core clock: a plain synchronous 2-flop sync (review-am B1, #23: an asynchronous preset here drove
    // term / take -> rp combinationally, and a wr_rst edge inside rp's setup window could corrupt the reset-less read
    // pointer for good). wr_rst is a register output (rst_sync) and stays high while the RX clock is stopped.
    (* ASYNC_REG = "TRUE" *) reg rxq_wrst_s1 = 1'b1, rxq_wrst_s2 = 1'b1;
    always @(posedge rd_clk) begin rxq_wrst_s1 <= wr_rst;  rxq_wrst_s2 <= rxq_wrst_s1; end
    // not empty: the read pointer against the write pointer after its 2 sync flops (no logic between the stages)
    wire        ne = rpg != rxq_wpg_s2;
    wire [W-1:0] qa = mem[rp[AW-1:0]];
    wire        qfirst = qa[74];
    reg         inf = 1'b0;                   // the output is inside a frame
    reg  [3:0]  idle = 4'd0;                  // empty cycles inside a frame
    reg  [HOLD:0] hold_sr = {HOLD+1{1'b1}};
    wire        hold = rd_rst | (|hold_sr);
`ifdef MUT_RXQ_NOTERM
    wire        t_first = 1'b0;                                     // mutant: a new first beat does not close the frame
`else
    wire        t_first = ne & qfirst;
`endif
`ifdef MUT_RXQ_NORSTTERM
    wire        t_rst = 1'b0;                                       // mutant: wr_rst does not close the frame
`else
    wire        t_rst = rxq_wrst_s2;
`endif
`ifdef MUT_RXQ_NOTMO
    wire        t_tmo = 1'b0;                                       // mutant: no empty timeout
`else
    wire        t_tmo = ~ne & (idle == TMO - 1);
`endif
    wire        term = inf & ~hold & (t_first | t_rst | t_tmo);
    wire        take = ne & ~term;
`ifdef MUT_RXQ_NOHEADLESS
    wire        pass = take & ~hold;                                // mutant: headless beats go out
`elsif MUT_RXQ_NOHOLD
    wire        pass = take & (qfirst | inf);                       // mutant: no output hold after rd_rst
`else
    wire        pass = take & ~hold & (qfirst | inf);
`endif
    wire [AW:0] rp_n = take ? rp + 1'b1 : rp;
    always @(posedge rd_clk) begin
        rxq_wpg_s1 <= wpg;  rxq_wpg_s2 <= rxq_wpg_s1;
        rp <= rp_n;  rpg <= b2g(rp_n);
        hold_sr <= {hold_sr[HOLD-1:0], rd_rst};
        if (term) inf <= 1'b0; else if (pass) inf <= ~qa[72];
        idle <= (inf & ~ne & ~term) ? idle + 1'b1 : 4'd0;
`ifndef MUT_RXQ_NOHOLD
        if (hold) inf <= 1'b0;
`else
        if (rd_rst) inf <= 1'b0;
`endif
    end

    wire        v_c = pass | term;
    wire [W-1:0] o_c = {qa[74], qa[73] | term, qa[72] | term, qa[71:0]};
    reg  [W-1:0] o_r = 0;
    reg          v_r = 1'b0;
    always @(posedge rd_clk) begin o_r <= o_c;  v_r <= v_c; end
    wire [W-1:0] o = (RD_REG != 0) ? o_r : o_c;
    assign m_valid = (RD_REG != 0) ? v_r : v_c;
    assign m_data = o[63:0];  assign m_keep = o[71:64];  assign m_last = o[72];  assign m_user = o[73];
endmodule
`default_nettype wire
