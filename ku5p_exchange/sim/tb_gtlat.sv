// GT + PCS latency bench for the KU5P lanes (tx-ex-gtlat).
// Two lanes, A and B, each a GTY wizard (`GT_MOD`, default gty10g_full, the production lane-0 IP) with its own
// 100 MHz refclk (B's offset by PPM) and the production eth_phy_10g settings (qsfp10g.v), cross-wired serially:
// A TX -> B RX and B TX -> A RX. Each side sends frames at XGMII; the bench times the XGMII TX start
// (/S/ on the TX PCS clock edge that presents it) to the XGMII RX start at the far end and checks every frame's
// payload (no loss, no duplicate, no corruption). Prints min / max / mean in ns per direction.
//   defines: GT_MOD (wizard module), PPM (B's refclk offset, default 0), NFR (frames per direction, default 200),
//            GBX (sync-gearbox wizard: TXSEQUENCE and gated PCS clocks),
//            PCS_ONLY (no GT: serdes_tx -> serdes_rx wired directly, same clock: the PCS share of the latency),
//            SERDES_PIPE (eth_phy_10g TX / RX_SERDES_PIPELINE, default 0 as qsfp10g.v since 0x0010000B; 1 = before)
`timescale 1ps / 1ps
`default_nettype none
`ifndef GT_MOD
`define GT_MOD gty10g_full
`endif
`ifndef PPM
`define PPM 0
`endif
`ifndef NFR
`define NFR 200
`endif
`ifndef SERDES_PIPE
`define SERDES_PIPE 0
`endif
module tb_gtlat;
    localparam real PA = 10000.0;                       // A refclk period, ps
    localparam real PB = 10000.0 * (1.0 + `PPM * 1e-6); // B refclk period, ps

    reg refa = 0, refb = 0;
    always #(PA/2) refa = ~refa;
    always #(PB/2) refb = ~refb;
    reg reset_all = 1'b1;
    initial #(2_000_000) reset_all = 1'b0;    // 2 us

    wire        txclk [0:1], rxclk [0:1];
    wire        tx_done [0:1], rx_done [0:1];
    wire        txp [0:1], txn [0:1];
    wire        block_lock [0:1];
    reg  [63:0] xtxd [0:1];
    reg  [7:0]  xtxc [0:1];
    wire [63:0] xrxd [0:1];
    wire [7:0]  xrxc [0:1];
    initial begin xtxd[0] = 64'h0707070707070707; xtxd[1] = 64'h0707070707070707; xtxc[0] = 8'hFF; xtxc[1] = 8'hFF; end

    genvar g;
    generate for (g = 0; g < 2; g = g + 1) begin : ln
        wire ref_i = g ? refb : refa;
        wire [63:0] txdata, rxdata;
        wire [5:0]  rxheader;
        wire [1:0]  rxdatavalid, rxheadervalid, phy_tx_hdr;
        wire        rxslip, tx_a, rx_a, ql, qc, qr;
        wire        gt_txd, gt_rxd, bb_txd, bb_rxd, bb_txe, bb_rxe;
`ifdef GBX
        // the PCS leaves reset once the wizard's reset and its buffer-bypass alignment are both done
        assign tx_done[g] = gt_txd & bb_txd; assign rx_done[g] = gt_rxd & bb_rxd;
        always @(posedge bb_txe or posedge bb_rxe) $display("ERR %0d: buffer bypass error tx %b rx %b at %0.3f us", g, bb_txe, bb_rxe, $realtime/1e6);
`elsif PCS_ONLY
`else
        assign tx_done[g] = gt_txd; assign rx_done[g] = gt_rxd;
`endif
`ifdef PCS_ONLY
        // no GT: the far end's serdes TX words straight into this RX, on one shared 156.25 MHz clock
        reg c = 0; always #3200 c = ~c;
        assign txclk[g] = ln[0].c; assign rxclk[g] = ln[0].c;
        assign tx_done[g] = ~reset_all; assign rx_done[g] = ~reset_all;
        assign rxdata = ln[1-g].txdata; assign rxheader = {4'd0, ln[1-g].phy_tx_hdr};
        assign txp[g] = 1'b0; assign txn[g] = 1'b1;
`else
`ifdef GBX
        // sync gearbox (64-bit user, 4-byte internal): TXSEQUENCE 0..32 per TXUSRCLK2, data paused at 32; the PCS
        // runs on BUFGCE-gated USRCLK2s (K7 style): TX gated at the edge ending seq 32, RX at edges ending
        // cycles with RXDATAVALID low. The PCS sees an average 156.25 MHz block clock.
        wire utx2, urx2;
        reg [5:0] seq = 6'd0;
        reg       tce = 1'b1;
        always @(posedge utx2) begin
            seq <= (seq == 6'd32) ? 6'd0 : seq + 6'd1;
            tce <= (seq != 6'd31);
        end
        BUFGCE u_tg (.I(utx2), .CE(tce), .O(txclk[g]));
        BUFGCE u_rg (.I(urx2), .CE(rxdatavalid[0]), .O(rxclk[g]));
        wire [6:0] txseq = {1'b0, seq};
`else
        wire utx2, urx2;
        assign txclk[g] = utx2; assign rxclk[g] = urx2;
        wire [6:0] txseq = 7'd0;
`endif
        `GT_MOD u_gt (
            .gtwiz_userclk_tx_reset_in(1'b0),
            .gtwiz_userclk_tx_srcclk_out(), .gtwiz_userclk_tx_usrclk_out(),
            .gtwiz_userclk_tx_usrclk2_out(utx2), .gtwiz_userclk_tx_active_out(tx_a),
            .gtwiz_userclk_rx_reset_in(1'b0),
            .gtwiz_userclk_rx_srcclk_out(), .gtwiz_userclk_rx_usrclk_out(),
            .gtwiz_userclk_rx_usrclk2_out(urx2), .gtwiz_userclk_rx_active_out(rx_a),
            `ifdef GBX
            .gtwiz_buffbypass_tx_reset_in(1'b0), .gtwiz_buffbypass_tx_start_user_in(1'b0),
            .gtwiz_buffbypass_tx_done_out(bb_txd), .gtwiz_buffbypass_tx_error_out(bb_txe),
            .gtwiz_buffbypass_rx_reset_in(1'b0), .gtwiz_buffbypass_rx_start_user_in(1'b0),
            .gtwiz_buffbypass_rx_done_out(bb_rxd), .gtwiz_buffbypass_rx_error_out(bb_rxe),
`endif
            .gtwiz_reset_clk_freerun_in(ref_i),
            .gtwiz_reset_all_in(reset_all),
            .gtwiz_reset_tx_pll_and_datapath_in(1'b0), .gtwiz_reset_tx_datapath_in(1'b0),
            .gtwiz_reset_rx_pll_and_datapath_in(1'b0), .gtwiz_reset_rx_datapath_in(1'b0),
            .gtwiz_reset_rx_cdr_stable_out(),
            .gtwiz_reset_tx_done_out(gt_txd), .gtwiz_reset_rx_done_out(gt_rxd),
            .gtwiz_userdata_tx_in(txdata), .gtwiz_userdata_rx_out(rxdata),
            .gtrefclk00_in(ref_i),
            .qpll0lock_out(ql), .qpll0outclk_out(qc), .qpll0outrefclk_out(qr),
            .gtyrxn_in(~txp[1-g]), .gtyrxp_in(txp[1-g]),
            .loopback_in(3'd0), .rxgearboxslip_in(rxslip), .rxpolarity_in(1'b0),
            .txdiffctrl_in(5'b11000), .txheader_in({4'd0, phy_tx_hdr}), .txpolarity_in(1'b0),
            .txpostcursor_in(5'd0), .txprecursor_in(5'd0), .txsequence_in(txseq),
            .gtpowergood_out(), .gtytxn_out(txn[g]), .gtytxp_out(txp[g]),
            .rxbufstatus_out(), .rxcdrlock_out(),
            .rxdatavalid_out(rxdatavalid), .rxheader_out(rxheader), .rxheadervalid_out(rxheadervalid),
            .rxpmaresetdone_out(), .rxstartofseq_out(),
`ifndef GBX
            .rxprgdivresetdone_out(),
`endif
            .txbufstatus_out(), .txpmaresetdone_out(), .txprgdivresetdone_out()
        );
`endif
        wire tx_rst, rx_rst;
        rst_sync u_txrst (.clk(txclk[g]), .arst(~tx_done[g]), .rst(tx_rst));
        rst_sync u_rxrst (.clk(rxclk[g]), .arst(~rx_done[g]), .rst(rx_rst));
        eth_phy_10g #(
            .DATA_WIDTH(64), .HDR_WIDTH(2), .BIT_REVERSE(1), .SCRAMBLER_DISABLE(0), .PRBS31_ENABLE(0),
            .TX_SERDES_PIPELINE(`SERDES_PIPE), .RX_SERDES_PIPELINE(`SERDES_PIPE),
            .BITSLIP_HIGH_CYCLES(1), .BITSLIP_LOW_CYCLES(8), .COUNT_125US(125000/6.4)
        ) u_phy (
            .rx_clk(rxclk[g]), .rx_rst(rx_rst), .tx_clk(txclk[g]), .tx_rst(tx_rst),
            .xgmii_txd(xtxd[g]), .xgmii_txc(xtxc[g]), .xgmii_rxd(xrxd[g]), .xgmii_rxc(xrxc[g]),
            .serdes_tx_data(txdata), .serdes_tx_hdr(phy_tx_hdr),
            .serdes_rx_data(rxdata), .serdes_rx_hdr(rxheader[1:0]),
            .serdes_rx_bitslip(rxslip), .serdes_rx_reset_req(),
            .tx_bad_block(), .rx_error_count(), .rx_bad_block(),
            .rx_sequence_error(), .rx_block_lock(block_lock[g]), .rx_high_ber(),
            .rx_status(), .cfg_tx_prbs31_enable(1'b0), .cfg_rx_prbs31_enable(1'b0)
        );

        // ---- TX: idles, then (once both ends have block lock) NFR frames of 1 + 8 + 1 words, 40 idle words apart
        localparam [63:0] IDLE = 64'h0707070707070707;
        integer   sent = 0, gap = 0, w = 0;
        real      t_tx [$];
        reg       go = 1'b0;
        always @(posedge txclk[g]) begin
            if (tx_rst || !go) begin
                xtxd[g] <= IDLE; xtxc[g] <= 8'hFF; w <= 0; gap <= 0;
            end else if (w == 0) begin
                if (gap < 40 || sent >= `NFR) begin
                    xtxd[g] <= IDLE; xtxc[g] <= 8'hFF; gap <= gap + 1;
                end else begin
                    xtxd[g] <= 64'hD5555555555555FB; xtxc[g] <= 8'h01; w <= 1;
                    t_tx.push_back($realtime);   // this edge presents /S/ to the PCS
                end
            end else if (w <= 8) begin
                xtxd[g] <= {g[7:0], sent[15:0], w[7:0], 32'hA5A5_0000 | sent[15:0]}; xtxc[g] <= 8'h00; w <= w + 1;
            end else begin
                xtxd[g] <= 64'h07070707070707FD; xtxc[g] <= 8'hFF; w <= 0; gap <= 0; sent <= sent + 1;
            end
        end
    end endgenerate

    // ---- RX checkers: the far end's frames, in order, payload intact; latency from the far end's TX timestamps
    integer rcv [0:1], bad [0:1];
    real    lmin [0:1], lmax [0:1], lsum [0:1];
    generate for (g = 0; g < 2; g = g + 1) begin : ck
        integer w = 0, want = 0;
        initial begin rcv[g] = 0; bad[g] = 0; lmin[g] = 1e12; lmax[g] = 0; lsum[g] = 0; end
        always @(posedge rxclk[g]) begin
            if (!ln[1-g].go) begin
                w = 0;     // nothing sent yet: ignore whatever bring-up decodes (a scrambled word can look like /S/)
            end else if (xrxc[g] == 8'h01 && xrxd[g][7:0] == 8'hFB) begin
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

`ifdef DBG
    integer dn = 0;
    always @(posedge txclk[0]) if (xtxc[0] != 8'hFF && dn < 12) begin dn = dn + 1; $display("%t TX0 %h/%h", $realtime, xtxd[0], xtxc[0]); end
    always @(posedge rxclk[1]) if (xrxc[1] != 8'hFF && dn < 24) begin dn = dn + 1; $display("%t RX1 %h/%h", $realtime, xrxd[1], xrxc[1]); end
`endif
    initial begin : main
        real t0;
        wait (block_lock[0] && block_lock[1]);
        t0 = $realtime;
        $display("block lock A and B at %0.3f us", t0 / 1e6);
        #(2_000_000);   // settle 2 us
        ln[0].go = 1'b1; ln[1].go = 1'b1;
        wait (rcv[0] >= `NFR && rcv[1] >= `NFR);
        #(1_000_000);
        $display("A->B: %0d frames, min %0.3f max %0.3f mean %0.3f ns, errors %0d", rcv[1], lmin[1]/1e3, lmax[1]/1e3, lsum[1]/rcv[1]/1e3, bad[1]);
        $display("B->A: %0d frames, min %0.3f max %0.3f mean %0.3f ns, errors %0d", rcv[0], lmin[0]/1e3, lmax[0]/1e3, lsum[0]/rcv[0]/1e3, bad[0]);
        if (bad[0] == 0 && bad[1] == 0 && rcv[0] == `NFR && rcv[1] == `NFR) $display("PASS tb_gtlat");
        else $display("FAIL tb_gtlat");
        $finish;
    end
    initial begin #(2_000_000_000); $display("FAIL tb_gtlat: timeout (lock %b%b, rcv %0d %0d)", block_lock[1], block_lock[0], rcv[1], rcv[0]); $finish; end
endmodule
`default_nettype wire
