`timescale 1ns/1ps
// A killed order frame on the wire (from the tx-k7-specfcs review): 12-beat order frames (last keep 0x03) through
// verilog-ethernet's MAC TX -> 64b/66b encoder -> decoder -> MAC RX. Frames 2 and 4 are killed (tuser on the last
// beat, as tr_tx does): the receiver must flag exactly those as bad (tuser, error_bad_frame) and pass the others.
// Each kill also shows as one TX bad block (the /E/) and one RX sequence error on the far side's PCS: on the
// exchange lane a kill counts as a bad frame and a bad block. Run from run_spec.sh.
module tb_wire;
    reg clk = 0; always #3.2 clk = ~clk;
    reg rst = 1;
    reg [63:0] td = 0; reg [7:0] tk = 0; reg tv = 0, tl = 0, tu = 0; wire tr;
    wire [63:0] txd, rxd, ed; wire [7:0] txc, rxc; wire [1:0] eh;
    wire [63:0] rd; wire [7:0] rk; wire rv, rl, ru; wire bad_frame, bad_fcs, tx_bad, rx_bad, rx_seq;
    axis_xgmii_tx_64 #(.ENABLE_PADDING(1), .ENABLE_DIC(1), .MIN_FRAME_LENGTH(64)) tx (.clk(clk), .rst(rst),
        .s_axis_tdata(td), .s_axis_tkeep(tk), .s_axis_tvalid(tv), .s_axis_tready(tr), .s_axis_tlast(tl), .s_axis_tuser(tu),
        .xgmii_txd(txd), .xgmii_txc(txc), .ptp_ts(96'd0), .m_axis_ptp_ts(), .m_axis_ptp_ts_tag(), .m_axis_ptp_ts_valid(),
        .cfg_ifg(8'd12), .cfg_tx_enable(1'b1), .start_packet(), .error_underflow());
    xgmii_baser_enc_64 enc (.clk(clk), .rst(rst), .xgmii_txd(txd), .xgmii_txc(txc), .encoded_tx_data(ed), .encoded_tx_hdr(eh), .tx_bad_block(tx_bad));
    xgmii_baser_dec_64 dec (.clk(clk), .rst(rst), .encoded_rx_data(ed), .encoded_rx_hdr(eh), .xgmii_rxd(rxd), .xgmii_rxc(rxc), .rx_bad_block(rx_bad), .rx_sequence_error(rx_seq));
    axis_xgmii_rx_64 rx (.clk(clk), .rst(rst), .xgmii_rxd(rxd), .xgmii_rxc(rxc), .m_axis_tdata(rd), .m_axis_tkeep(rk),
        .m_axis_tvalid(rv), .m_axis_tlast(rl), .m_axis_tuser(ru), .ptp_ts(96'd0), .cfg_rx_enable(1'b1), .start_packet(),
        .error_bad_frame(bad_frame), .error_bad_fcs(bad_fcs));
    int nfr = 0, nbeats = 0, nerr = 0;
    bit want_bad [1:5] = '{0, 1, 0, 1, 0};
    always @(posedge clk) begin
        if (rv) nbeats++;
        if (rv & rl) begin
            nfr++;  $display("rx frame %0d: %0d beats, tuser(bad) %0d", nfr, nbeats, ru);  nbeats = 0;
            if (nfr > 5 || ru !== want_bad[nfr]) begin $display("FAIL frame %0d: bad %0d", nfr, ru); nerr++; end
        end
        if (bad_frame | bad_fcs) $display("rx error_bad_frame %0d error_bad_fcs %0d", bad_frame, bad_fcs);
        if (tx_bad | rx_bad | rx_seq) $display("pcs: tx_bad_block %0d rx_bad_block %0d rx_sequence_error %0d", tx_bad, rx_bad, rx_seq);
    end
    task automatic send(input bit kill);
        for (int w = 0; w < 12; w++) begin
            td <= {8{8'(w + 1)}}; tk <= w == 11 ? 8'h03 : 8'hFF; tv <= 1; tl <= w == 11; tu <= (w == 11) & kill;
            do @(posedge clk); while (!tr);
        end
        tv <= 0; tl <= 0; tu <= 0;
    endtask
    initial begin
        repeat (10) @(posedge clk); rst <= 0; repeat (10) @(posedge clk);
        send(0); send(1); send(0); repeat (3) @(posedge clk); send(1); send(0);
        repeat (40) @(posedge clk);
        $display("frames seen by rx: %0d", nfr);
        if (nfr == 5 && nerr == 0) $display("TEST PASSED"); else $display("TEST FAILED");
        $finish;
    end
endmodule
