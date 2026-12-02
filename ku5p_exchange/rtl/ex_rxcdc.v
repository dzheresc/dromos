`timescale 1ns / 1ps
// ku5p_exchange lane RX -> core crossing for the cut-through RX tap (one per OE lane): the xpm async FIFO
// ex_core used inline, plus a whole-frame write gate.
//
// The FIFO ignores writes while it is in reset (lane_rxrst, then wr_rst_busy for some cycles after it). A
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
module ex_rxcdc (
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
    wire wbusy, wfull, e, rb;  wire [138:0] q;
    reg  skip = 1'b0;                          // the current frame is not written
    wire blocked = wr_rst | wbusy | wfull;   // full: a mid-frame beat would be lost (the core clock stalled)
    wire skip_now = r_tfirst ? blocked : (skip | blocked);
    always @(posedge wr_clk)
        if (r_beat) skip <= r_tlast ? 1'b0 : skip_now;
        else if (blocked) skip <= 1'b1;        // (a frame in progress across a reset: the rest is not written)
    wire wen = r_beat & ~skip_now;
    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("distributed"), .FIFO_WRITE_DEPTH(64), .WRITE_DATA_WIDTH(139), .READ_DATA_WIDTH(139),
        .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .USE_ADV_FEATURES("0000"), .CDC_SYNC_STAGES(2),
        .ECC_MODE("no_ecc"), .RELATED_CLOCKS(0), .DOUT_RESET_VALUE("0"), .FULL_RESET_VALUE(0),
        .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(10), .RD_DATA_COUNT_WIDTH(7), .WR_DATA_COUNT_WIDTH(7),
        .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0)
    ) f (
        .wr_clk(wr_clk), .rst(wr_rst), .wr_en(wen),
        .din({r_tfirst, r_ts, r_tuser, r_tlast, r_tkeep, r_tdata}),
        .full(wfull), .wr_rst_busy(wbusy),
        .rd_clk(rd_clk), .rd_en(~e & ~rb), .dout(q), .empty(e), .rd_rst_busy(rb),
        .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
        .overflow(), .prog_full(), .wr_data_count(), .almost_full(), .wr_ack(), .underflow(), .prog_empty(),
        .almost_empty(), .data_valid(), .sbiterr(), .dbiterr(), .rd_data_count()
    );
    assign s_valid = ~e & ~rb;
    assign s_data = q[63:0];  assign s_keep = q[71:64];
    assign s_last = q[72];  assign s_user = q[73];  assign s_ts = q[137:74];  assign s_first = q[138];
endmodule
`default_nettype wire
