`timescale 1ns / 1ps
// NOT the verilog-ethernet ptp_clock_cdc: a ku5p_exchange replacement with the same ports, so that
// eth_mac_10g_fifo's PTP path can stamp frames with the exchange's core cycle counter.
// input_ts carries the core cycle counter (core_clk, binary, +1 per cycle). It is Gray coded and
// crossed into output_clk with xpm_cdc_gray (one crossing; input_clk is ignored), so the MAC's
// rx_ptp_ts is the core cycle count as seen in the lane RX clock, a few cycles late at most.
// input_ts_step, sample_clk, output_pps and locked are unused / constant.
`default_nettype none
module ptp_clock_cdc #(
    parameter TS_WIDTH = 64,
    parameter NS_WIDTH = 6,
    parameter LOG_RATE = 3,
    parameter PIPELINE_OUTPUT = 0
) (
    input  wire                 input_clk,
    input  wire                 input_rst,
    input  wire                 output_clk,
    input  wire                 output_rst,
    input  wire                 sample_clk,
    input  wire [TS_WIDTH-1:0]  input_ts,
    input  wire                 input_ts_step,
    output wire [TS_WIDTH-1:0]  output_ts,
    output wire                 output_ts_step,
    output wire                 output_pps,
    output wire                 locked
);
    // input_ts is already registered in the core clock by the caller (ex_core: now_cyc), which
    // xpm_cdc_gray's src_clk must be: it is passed in as input_clk.
    // xpm_cdc_gray takes at most 32 bits: the low 32 bits of the cycle count cross (the RX time
    // is only used for 32-bit cycle differences, the latency aux); the upper bits read 0.
    wire [31:0] lo;
    xpm_cdc_gray #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(0), .REG_OUTPUT(1), .SIM_ASSERT_CHK(0),
                   .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(32))
        u_gray (.src_clk(input_clk), .src_in_bin(input_ts[31:0]), .dest_clk(output_clk), .dest_out_bin(lo));
    assign output_ts = {{(TS_WIDTH-32){1'b0}}, lo};
    assign output_ts_step = 1'b0;
    assign output_pps = 1'b0;
    assign locked = 1'b1;
endmodule
`default_nettype wire
