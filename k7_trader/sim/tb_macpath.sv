// MAC-side latency of the k7_trader port (trader_port.v): eth_mac_10g TX (AXIS first beat accepted -> XGMII
// start word), eth_mac_10g RX (XGMII start word -> AXIS first beat) and the rx_clk -> tx_clk axis_async_fifo
// (MAC RX AXIS first beat -> rb_valid first beat), as trader_port instantiates them (both crossings: the
// axis_async_fifo 512 of 0x0011000C and before, and tr_rxcdc). The RX clock runs
// PPM off the TX clock so the CDC sees all phases. No gated clocks (the PCS's 1-in-33 skip is ignored here).
// Every stamp is the edge that samples the stage's output.
//   defines: NFR (frames, default 200), PPM (default 37)
`timescale 1ps / 1ps
`default_nettype none
`ifndef NFR
`define NFR 200
`endif
`ifndef PPM
`define PPM 37
`endif
module tb_macpath;
    localparam real PT = 6400.0, PR = 6400.0 * (1.0 + `PPM * 1e-6);
    reg tclk = 0, rclk = 0, trst = 1, rrst = 1;
    always #(PT/2) tclk = ~tclk;
    initial begin #1234; forever #(PR/2) rclk = ~rclk; end

    reg  [63:0] td = 0;  reg [7:0] tk = 0;  reg tv = 0, tl = 0;
    wire        tr;
    wire [63:0] xtd;  wire [7:0] xtc;
    reg  [63:0] xrd = 64'h0707070707070707;  reg [7:0] xrc = 8'hFF;
    wire [63:0] mrd;  wire [7:0] mrk;  wire mrv, mrl, mru;
    eth_mac_10g #(.ENABLE_PADDING(1), .ENABLE_DIC(1), .MIN_FRAME_LENGTH(64)) u_mac (
        .rx_clk(rclk), .rx_rst(rrst), .tx_clk(tclk), .tx_rst(trst),
        .tx_axis_tdata(td), .tx_axis_tkeep(tk), .tx_axis_tvalid(tv), .tx_axis_tready(tr),
        .tx_axis_tlast(tl), .tx_axis_tuser(1'b0),
        .rx_axis_tdata(mrd), .rx_axis_tkeep(mrk), .rx_axis_tvalid(mrv), .rx_axis_tlast(mrl), .rx_axis_tuser(mru),
        .xgmii_rxd(xrd), .xgmii_rxc(xrc), .xgmii_txd(xtd), .xgmii_txc(xtc),
        .tx_ptp_ts(96'd0), .rx_ptp_ts(96'd0), .tx_axis_ptp_ts(), .tx_axis_ptp_ts_tag(), .tx_axis_ptp_ts_valid(),
        .tx_error_underflow(), .rx_error_bad_frame(), .rx_error_bad_fcs(),
        .cfg_ifg(8'd12), .cfg_tx_enable(1'b1), .cfg_rx_enable(1'b1));
    wire rbv, rbl;
    axis_async_fifo #(.DEPTH(512), .DATA_WIDTH(64), .KEEP_ENABLE(1), .KEEP_WIDTH(8), .LAST_ENABLE(1),
        .USER_ENABLE(1), .USER_WIDTH(1), .FRAME_FIFO(0)) u_rxcdc (
        .s_clk(rclk), .s_rst(rrst), .s_axis_tdata(mrd), .s_axis_tkeep(mrk), .s_axis_tvalid(mrv), .s_axis_tready(),
        .s_axis_tlast(mrl), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(mru),
        .m_clk(tclk), .m_rst(trst), .m_axis_tdata(), .m_axis_tkeep(), .m_axis_tvalid(rbv), .m_axis_tready(1'b1),
        .m_axis_tlast(rbl), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(), .s_status_bad_frame(),
        .s_status_good_frame(), .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame());
    // tr_rxcdc, trader_port's crossing since 0x0011000D (RXCDC = 1), on the same MAC RX stream
    wire nbv, nbl;
    tr_rxcdc u_rxq (.wr_clk(rclk), .wr_rst(rrst), .s_valid(mrv), .s_last(mrl), .s_user(mru), .s_data(mrd), .s_keep(mrk),
        .rd_clk(tclk), .rd_rst(trst), .m_valid(nbv), .m_data(), .m_keep(), .m_last(nbl), .m_user());

    // ---- TX: 8-beat frames, a random idle gap between them ----
    real q0 [$], q1 [$];
    integer nt = 0, b = 0, gap = 0, lane4 = 0;
    always @(posedge tclk) if (!trst) begin
        if (tv && tr) begin
            if (b == 0) q0.push_back($realtime);
            b = (b == 7) ? 0 : b + 1;
            if (b == 0) begin tv <= 1'b0; tl <= 1'b0; nt = nt + 1; gap = 3 + $urandom % 20; end
            else begin td <= {8{b[7:0]}}; tl <= (b == 7); end
        end else if (!tv && nt < `NFR) begin
            if (gap > 0) gap = gap - 1;
            else begin tv <= 1'b1; td <= 64'h0011223344556677; tk <= 8'hFF; tl <= 1'b0; end
        end
        // the PHY encoder samples the start word at this edge
        if (xtc[0] && xtd[7:0] == 8'hFB) q1.push_back($realtime);
        if (xtc[4] && xtd[39:32] == 8'hFB) begin q1.push_back($realtime); lane4 = lane4 + 1; end
    end

    // ---- RX: start words driven in rx_clk, as eth_phy_10g's decoder register would present them ----
    real q2 [$], q3 [$], q4 [$];
    integer nr = 0, w = 0, rg = 0;
    always @(posedge rclk) if (!rrst) begin
        if (w == 0) begin
            if (rg > 0) begin rg = rg - 1; xrd <= 64'h0707070707070707; xrc <= 8'hFF; end
            else if (nr < `NFR) begin xrd <= 64'hD5555555555555FB; xrc <= 8'h01; w = 1; end
        end else begin
            if (w == 1) q2.push_back($realtime);            // the MAC samples the start word at this edge
            if (w <= 8) begin xrd <= {8{w[7:0]}} ^ 64'h5A5A_1234_8765_A5A5; xrc <= 8'h00; w = w + 1; end
            else begin xrd <= 64'h07070707070707FD; xrc <= 8'hFF; w = 0; nr = nr + 1; rg = 3 + $urandom % 20; end
        end
    end
    // first beat of a frame = the first valid beat after a tlast (the CDC output can have gaps inside a frame)
    reg mfirst = 1, rfirst = 1;
    always @(posedge rclk) if (mrv) begin if (mfirst) q3.push_back($realtime); mfirst <= mrl; end
    always @(posedge tclk) if (rbv) begin if (rfirst) q4.push_back($realtime); rfirst <= rbl; end
    real q5 [$];  reg nfirst = 1;
    always @(posedge tclk) if (nbv) begin if (nfirst) q5.push_back($realtime); nfirst <= nbl; end

    task automatic rep(input string what, ref real a [$], ref real c [$]);
        real d, mn = 1e12, mx = -1e12, sm = 0; int n = (a.size() < c.size()) ? a.size() : c.size();
        for (int i = 0; i < n; i++) begin d = c[i] - a[i]; if (d < mn) mn = d; if (d > mx) mx = d; sm += d; end
        $display("MAC %s %0d frames: mean %7.3f min %7.3f max %7.3f ns (%0.2f cycles mean)", what, n, sm/n/1e3, mn/1e3, mx/1e3, sm/n/PT);
    endtask
    initial begin
        #100_000; trst = 0; rrst = 0;
        wait (nt >= `NFR && nr >= `NFR);
        #2_000_000;
        rep("TX  AXIS first beat -> XGMII start  ", q0, q1);
        rep("RX  XGMII start -> AXIS first beat  ", q2, q3);
        rep("CDC MAC RX beat -> rb_valid (tx_clk)", q3, q4);
        rep("CDC tr_rxcdc MAC RX beat -> rb_valid", q3, q5);
        $display("MAC TX starts in lane 4: %0d of %0d", lane4, q1.size());
        $display("DONE tb_macpath");
        $finish;
    end
endmodule
`default_nettype wire
