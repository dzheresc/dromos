// GT + PCS latency bench for the K7 cages (tx-k7-gtlat): two production eth10g instances (gtx10g wizard, QPLL,
// USRCLK MMCMs, fabric gearboxes, BUFGCE-gated PCS clocks, eth_phy_10g, rx_lock_wd) with their SFP A cross-wired
// serially (and SFP B too, so both channels run as on the card). Each side sends frames into xgmii_txd_a on its
// tx_pcs_clk_o; the bench times the XGMII TX start (/S/ on the gated TX PCS edge that presents it) to the XGMII RX
// start on the far end's rx_pcs_clk_a, and checks every frame (no loss, duplicate or corruption).
//   defines: PPM (B's refclk offset, default 0), NFR (frames per direction, default 200)
// status_vio is stubbed (all controls 0); the 10 ms power-on reset is shortened by forcing its counter.
`timescale 1ps / 1ps
`default_nettype none
`ifndef PPM
`define PPM 0
`endif
`ifndef NFR
`define NFR 200
`endif
module status_vio (input wire clk, input wire [31:0] probe_in0, probe_in1, probe_in2, probe_in3, probe_in4, probe_in5,
    probe_in6, probe_in7, probe_in8, probe_in9, probe_in10,
    output wire probe_out0, output wire probe_out1, output wire [1:0] probe_out2, output wire [1:0] probe_out3);
    assign probe_out0 = 1'b0; assign probe_out1 = 1'b0; assign probe_out2 = 2'b00; assign probe_out3 = 2'b00;
endmodule

module tb_gtlat;
    localparam real PR0 = 6400.0;                       // 156.25 MHz SFP refclk, ps
    localparam real PR1 = 6400.0 * (1.0 + `PPM * 1e-6);
    reg r0 = 0, r1 = 0, sys0 = 0, sys1 = 0;
    always #(PR0/2) r0 = ~r0;
    always #(PR1/2) r1 = ~r1;
    always #5000 sys0 = ~sys0;
    always #5000 sys1 = ~sys1;

    wire a0p, a0n, a1p, a1n, b0p, b0n, b1p, b1n;
    wire        txclk [0:1], rxclk [0:1], txrst [0:1], rxrst [0:1];
    reg  [63:0] xtxd [0:1];
    reg  [7:0]  xtxc [0:1];
    wire [63:0] xrxd [0:1];
    wire [7:0]  xrxc [0:1];
    wire [1:0]  link [0:1];
    wire [31:0] stat [0:1];
    initial begin xtxd[0] = 64'h0707070707070707; xtxd[1] = 64'h0707070707070707; xtxc[0] = 8'hFF; xtxc[1] = 8'hFF; end

    eth10g u0 (.clk(sys0), .led(), .stat(stat[0]), .rates(), .rates_tgl(),
        .sfp_refclk_p(r0), .sfp_refclk_n(~r0),
        .sfp_a_rx_p(a1p), .sfp_a_rx_n(a1n), .sfp_a_tx_p(a0p), .sfp_a_tx_n(a0n), .sfp_a_tx_disable(),
        .sfp_b_rx_p(b1p), .sfp_b_rx_n(b1n), .sfp_b_tx_p(b0p), .sfp_b_tx_n(b0n), .sfp_b_tx_disable(),
        .tx_pcs_clk_o(txclk[0]), .tx_pcs_rst_o(txrst[0]), .xgmii_txd_a(xtxd[0]), .xgmii_txc_a(xtxc[0]),
        .rx_pcs_clk_a(rxclk[0]), .rx_pcs_rst_a(rxrst[0]), .xgmii_rxd_a(xrxd[0]), .xgmii_rxc_a(xrxc[0]),
        .xgmii_txd_b(64'h0707070707070707), .xgmii_txc_b(8'hFF),
        .rx_pcs_clk_b(), .rx_pcs_rst_b(), .xgmii_rxd_b(), .xgmii_rxc_b(), .link(link[0]), .rxwd());
    eth10g u1 (.clk(sys1), .led(), .stat(stat[1]), .rates(), .rates_tgl(),
        .sfp_refclk_p(r1), .sfp_refclk_n(~r1),
        .sfp_a_rx_p(a0p), .sfp_a_rx_n(a0n), .sfp_a_tx_p(a1p), .sfp_a_tx_n(a1n), .sfp_a_tx_disable(),
        .sfp_b_rx_p(b0p), .sfp_b_rx_n(b0n), .sfp_b_tx_p(b1p), .sfp_b_tx_n(b1n), .sfp_b_tx_disable(),
        .tx_pcs_clk_o(txclk[1]), .tx_pcs_rst_o(txrst[1]), .xgmii_txd_a(xtxd[1]), .xgmii_txc_a(xtxc[1]),
        .rx_pcs_clk_a(rxclk[1]), .rx_pcs_rst_a(rxrst[1]), .xgmii_rxd_a(xrxd[1]), .xgmii_rxc_a(xrxc[1]),
        .xgmii_txd_b(64'h0707070707070707), .xgmii_txc_b(8'hFF),
        .rx_pcs_clk_b(), .rx_pcs_rst_b(), .xgmii_rxd_b(), .xgmii_rxc_b(), .link(link[1]), .rxwd());

    // shorten the 10 ms power-on reset to ~20 us
    initial begin
        force u0.por_cnt = 20'hFF800; force u1.por_cnt = 20'hFF800;
        #1000; release u0.por_cnt; release u1.por_cnt;
    end

    wire lock0 = u0.block_lock[0], lock1 = u1.block_lock[0];

    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : ln
        localparam [63:0] IDLE = 64'h0707070707070707;
        integer   sent = 0, gap = 0, w = 0;
        real      t_tx [$];
        reg       go = 1'b0;
        always @(posedge txclk[g]) begin
            if (txrst[g] || !go) begin
                xtxd[g] <= IDLE; xtxc[g] <= 8'hFF; w <= 0; gap <= 0;
            end else if (w == 0) begin
                if (gap < 40 || sent >= `NFR) begin
                    xtxd[g] <= IDLE; xtxc[g] <= 8'hFF; gap <= gap + 1;
                end else begin
                    xtxd[g] <= 64'hD5555555555555FB; xtxc[g] <= 8'h01; w <= 1;
                    t_tx.push_back($realtime);
                end
            end else if (w <= 8) begin
                xtxd[g] <= {g[7:0], sent[15:0], w[7:0], 32'hA5A5_0000 | sent[15:0]}; xtxc[g] <= 8'h00; w <= w + 1;
            end else begin
                xtxd[g] <= 64'h07070707070707FD; xtxc[g] <= 8'hFF; w <= 0; gap <= 0; sent <= sent + 1;
            end
        end
    end endgenerate

    integer rcv [0:1], bad [0:1];
    real    lmin [0:1], lmax [0:1], lsum [0:1];
    generate for (g = 0; g < 2; g = g + 1) begin : ck
        integer w = 0, want = 0;
        initial begin rcv[g] = 0; bad[g] = 0; lmin[g] = 1e12; lmax[g] = 0; lsum[g] = 0; end
        always @(posedge rxclk[g]) begin
            // the PCS decodes some junk around block lock: ignore RX until the far end starts sending
            if (!ln[1-g].go) w = 0;
            else if (xrxc[g] == 8'h01 && xrxd[g][7:0] == 8'hFB) begin
                real l;
                if (ln[1-g].t_tx.size() == 0) begin bad[g] = bad[g] + 1; $display("ERR %0d: start with no frame sent", g); end
                else begin
                    l = $realtime - ln[1-g].t_tx.pop_front();
                    if (l < lmin[g]) lmin[g] = l;
                    if (l > lmax[g]) lmax[g] = l;
                    lsum[g] = lsum[g] + l;
                end
                w = 1;
            end else if (w >= 1 && w <= 8) begin
                if (xrxc[g] != 8'h00 || xrxd[g] != {8'(1-g), want[15:0], w[7:0], 32'hA5A5_0000 | want[15:0]}) begin
                    bad[g] = bad[g] + 1;
                    $display("ERR %0d: frame %0d word %0d = %h/%h", g, want, w, xrxd[g], xrxc[g]);
                end
                w = w + 1;
            end else if (w == 9) begin
                if (!(xrxc[g] == 8'hFF && xrxd[g][7:0] == 8'hFD)) begin bad[g] = bad[g] + 1; $display("ERR %0d: frame %0d end %h/%h", g, want, xrxd[g], xrxc[g]); end
                rcv[g] = rcv[g] + 1; want = want + 1; w = 0;
            end
        end
    end endgenerate

    initial begin : main
        wait (lock0 && lock1);
        $display("block lock 0 and 1 at %0.3f us", $realtime / 1e6);
        #(2_000_000);
        ln[0].go = 1'b1; ln[1].go = 1'b1;
        wait (rcv[0] >= `NFR && rcv[1] >= `NFR);
        #(1_000_000);
        $display("0->1: %0d frames, min %0.3f max %0.3f mean %0.3f ns, errors %0d", rcv[1], lmin[1]/1e3, lmax[1]/1e3, lsum[1]/rcv[1]/1e3, bad[1]);
        $display("1->0: %0d frames, min %0.3f max %0.3f mean %0.3f ns, errors %0d", rcv[0], lmin[0]/1e3, lmax[0]/1e3, lsum[0]/rcv[0]/1e3, bad[0]);
        if (bad[0] == 0 && bad[1] == 0 && rcv[0] == `NFR && rcv[1] == `NFR) $display("PASS tb_gtlat");
        else $display("FAIL tb_gtlat");
        $finish;
    end
    initial begin #(64'd3_000_000_000); $display("FAIL tb_gtlat: timeout (lock %b%b, rcv %0d %0d)", lock1, lock0, rcv[1], rcv[0]); $finish; end
endmodule
`default_nettype wire
