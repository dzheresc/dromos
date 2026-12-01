// Tick-to-trade statistics (tx_clk): min, max, count, 64-bit sum, and a 32-bin histogram of
// 4 cycles per bin (bin 31: >= 124 cycles). The histogram is a dual-clock RAM read from uclk
// (hist_q = bin raddr, one cycle after raddr). `clear` zeroes everything (32 cycles).
`default_nettype none
module tr_t2t (
    input  wire        clk, rst,
    input  wire        v,
    input  wire [31:0] lat,
    input  wire        clear,
    output reg  [31:0] mn = 32'hFFFFFFFF, mx = 32'd0, cnt = 32'd0,
    output reg  [63:0] sum = 64'd0,
    input  wire        uclk,
    input  wire [4:0]  raddr,
    output reg  [31:0] hist_q = 32'd0
);
    reg [31:0] hist [0:31];
    integer i;
    initial for (i = 0; i < 32; i = i + 1) hist[i] = 32'd0;

    reg        clr = 1'b1;               // sweep at reset
    reg [4:0]  ca = 5'd0;
    reg        s1 = 1'b0;
    reg [4:0]  b1 = 5'd0;
    reg [31:0] h1 = 32'd0;
    wire [4:0] bin = (lat[31:7] != 25'd0) ? 5'd31 : lat[6:2];
    // one port: read the bin when v, write it back +1 the next cycle (orders are >= 12 cycles apart)
    wire [4:0] pa = clr ? ca : s1 ? b1 : bin;
    always @(posedge clk) begin
        s1 <= 1'b0;
        if (clr) begin
            hist[pa] <= 32'd0;
            ca <= ca + 1'b1;
            if (&ca) clr <= 1'b0;
        end else if (s1) begin
            hist[pa] <= h1 + 1'b1;
        end
        if (v) h1 <= hist[pa];
        if (v & ~clr) begin
            s1 <= 1'b1;  b1 <= bin;
            if (lat < mn) mn <= lat;
            if (lat > mx) mx <= lat;
            cnt <= cnt + 1'b1;  sum <= sum + lat;
        end
        if (clear | rst) begin
            clr <= 1'b1;  ca <= 5'd0;  mn <= 32'hFFFFFFFF;  mx <= 32'd0;  cnt <= 32'd0;  sum <= 64'd0;
        end
    end
    always @(posedge uclk) hist_q <= hist[raddr];
endmodule
`default_nettype wire
