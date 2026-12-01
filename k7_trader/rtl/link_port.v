// One 10GBASE-R port of k7_link: verilog-ethernet 10G MAC + reply-only responder + counters.
// Logic and MAC TX run on tx_clk (gated 156.25 MHz TX PCS clock); the MAC RX side runs on
// rx_clk (this port's recovered PCS clock) and crosses in the MAC's RX async FIFO, which
// passes only whole frames with a good FCS.
`default_nettype none
module link_port #(
    parameter [47:0] LOCAL_MAC = 48'd0,
    parameter [31:0] LOCAL_IP  = 32'd0,
    parameter integer SNAP_BITS = 16,     // counter snapshot period: 2^SNAP_BITS tx_clk cycles
    // Heartbeat: every HB_PERIOD tx_clk cycles, broadcast an ARP request "who has HB_TPA, tell
    // LOCAL_IP" (0 = off; the port then only replies). Sent between reply frames, never inside one.
    parameter integer HB_PERIOD = 0,
    parameter [31:0]  HB_TPA    = 32'd0
) (
    input  wire        tx_clk, tx_rst, rx_clk, rx_rst,
    output wire [63:0] xgmii_txd,
    output wire [7:0]  xgmii_txc,
    input  wire [63:0] xgmii_rxd,
    input  wire [7:0]  xgmii_rxc,
    // counters, snapshot (tx_clk); st_tgl flips with each snapshot, which then holds 0.4 ms
    output reg  [255:0] st = 256'd0,      // {tx, udp, icmp, arp, rx_ovf, rx_badframe, rx_badfcs, rx_good}
    output reg          st_tgl = 1'b0,
    output reg          act = 1'b0        // flips about every 54 ms while frames move (LED)
);
    wire [63:0] rxd, txd;  wire [7:0] rxk, txk;
    wire rxv, rxr, rxl, rxu, txv, txr, txl, txu;
    wire [63:0] etd;  wire [7:0] etk;  wire etv, etr, etl, etu;   // echo_core output
    wire e_good, e_fcs, e_bad, e_ovf, e_tx, e_arp, e_icmp, e_udp;

    eth_mac_10g_fifo #(
        .ENABLE_PADDING(1), .ENABLE_DIC(1), .MIN_FRAME_LENGTH(64),
        .TX_FIFO_DEPTH(16384), .TX_FRAME_FIFO(1),
        .RX_FIFO_DEPTH(16384), .RX_FRAME_FIFO(1)
    ) u_mac (
        .rx_clk(rx_clk), .rx_rst(rx_rst), .tx_clk(tx_clk), .tx_rst(tx_rst),
        .logic_clk(tx_clk), .logic_rst(tx_rst), .ptp_sample_clk(1'b0),
        .tx_axis_tdata(txd), .tx_axis_tkeep(txk), .tx_axis_tvalid(txv),
        .tx_axis_tready(txr), .tx_axis_tlast(txl), .tx_axis_tuser(txu),
        .m_axis_tx_ptp_ts_96(), .m_axis_tx_ptp_ts_tag(), .m_axis_tx_ptp_ts_valid(), .m_axis_tx_ptp_ts_ready(1'b1),
        .rx_axis_tdata(rxd), .rx_axis_tkeep(rxk), .rx_axis_tvalid(rxv),
        .rx_axis_tready(rxr), .rx_axis_tlast(rxl), .rx_axis_tuser(rxu),
        .xgmii_rxd(xgmii_rxd), .xgmii_rxc(xgmii_rxc), .xgmii_txd(xgmii_txd), .xgmii_txc(xgmii_txc),
        .tx_error_underflow(), .tx_fifo_overflow(), .tx_fifo_bad_frame(), .tx_fifo_good_frame(e_tx),
        .rx_error_bad_frame(e_bad), .rx_error_bad_fcs(e_fcs), .rx_fifo_overflow(e_ovf),
        .rx_fifo_bad_frame(), .rx_fifo_good_frame(e_good),
        .ptp_ts_96(96'd0), .ptp_ts_step(1'b0),
        .cfg_ifg(8'd12), .cfg_tx_enable(1'b1), .cfg_rx_enable(1'b1)
    );

    echo_core #(.LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP)) u_echo (
        .clk(tx_clk), .rst(tx_rst),
        .s_tdata(rxd), .s_tkeep(rxk), .s_tvalid(rxv), .s_tready(rxr), .s_tlast(rxl), .s_tuser(rxu),
        .m_tdata(etd), .m_tkeep(etk), .m_tvalid(etv), .m_tready(etr), .m_tlast(etl), .m_tuser(etu),
        .ev_arp(e_arp), .ev_icmp(e_icmp), .ev_udp(e_udp)
    );

    // ---- heartbeat ARP request, 42 bytes in 6 words (the MAC pads it to 60) ----
    // wire byte n of the frame
    function [7:0] hb_byte(input integer n);
        begin
            if (n < 6)       hb_byte = 8'hFF;
            else if (n < 12) hb_byte = LOCAL_MAC[8*(11-n) +: 8];
            else if (n < 14) hb_byte = (n == 12) ? 8'h08 : 8'h06;
            else if (n < 22) hb_byte = {8'h00, 8'h01, 8'h08, 8'h00, 8'h06, 8'h04, 8'h00, 8'h01} >> (8*(21-n));
            else if (n < 28) hb_byte = LOCAL_MAC[8*(27-n) +: 8];
            else if (n < 32) hb_byte = LOCAL_IP[8*(31-n) +: 8];
            else if (n < 38) hb_byte = 8'h00;
            else if (n < 42) hb_byte = HB_TPA[8*(41-n) +: 8];
            else             hb_byte = 8'h00;
        end
    endfunction
    function [63:0] hb_word(input integer w);
        integer j;
        begin
            for (j = 0; j < 8; j = j + 1) hb_word[8*j +: 8] = hb_byte(8*w + j);
        end
    endfunction

    reg        hb_pend = 1'b0, hb_act = 1'b0, e_mid = 1'b0;
    reg [2:0]  hb_w = 3'd0;
    reg [31:0] hb_cnt = 32'd0;
    wire hb_start = hb_pend & ~hb_act & ~e_mid;
    wire sel_hb   = (HB_PERIOD != 0) & (hb_act | hb_start);
    reg [63:0] hb_d;
    always @* case (hb_w)
        3'd0: hb_d = hb_word(0);  3'd1: hb_d = hb_word(1);  3'd2: hb_d = hb_word(2);
        3'd3: hb_d = hb_word(3);  3'd4: hb_d = hb_word(4);  default: hb_d = hb_word(5);
    endcase
    assign txd = sel_hb ? hb_d : etd;
    assign txk = sel_hb ? ((hb_w == 3'd5) ? 8'h03 : 8'hFF) : etk;
    assign txv = sel_hb ? 1'b1 : etv;
    assign txl = sel_hb ? (hb_w == 3'd5) : etl;
    assign txu = sel_hb ? 1'b0 : etu;
    assign etr = ~sel_hb & txr;
    always @(posedge tx_clk) begin
        if (tx_rst || HB_PERIOD == 0) begin
            hb_pend <= 1'b0;  hb_act <= 1'b0;  hb_w <= 3'd0;  hb_cnt <= 32'd0;  e_mid <= 1'b0;
        end else begin
            if (hb_cnt == HB_PERIOD - 1) begin hb_cnt <= 32'd0; hb_pend <= 1'b1; end
            else hb_cnt <= hb_cnt + 1'b1;
            if (~sel_hb & etv & txr) e_mid <= ~etl;
            if (hb_start) begin hb_act <= 1'b1; hb_pend <= 1'b0; end
            if (sel_hb & txr) begin
                hb_w <= (hb_w == 3'd5) ? 3'd0 : hb_w + 1'b1;
                if (hb_w == 3'd5) hb_act <= 1'b0;
            end
        end
    end

    reg [255:0] c = 256'd0;
    reg [SNAP_BITS-1:0] snap_cnt = 0;
    reg [22:0] act_cnt = 23'd0;           // 2^23 / 156.25 MHz = 54 ms
    reg        seen = 1'b0;
    wire [7:0] ev = {e_tx, e_udp, e_icmp, e_arp, e_ovf, e_bad, e_fcs, e_good};
    integer i;
    always @(posedge tx_clk) begin
        for (i = 0; i < 8; i = i + 1) c[32*i +: 32] <= c[32*i +: 32] + ev[i];
        snap_cnt <= snap_cnt + 1'b1;
        if (&snap_cnt) begin
            st     <= c;
            st_tgl <= ~st_tgl;
        end
        act_cnt <= act_cnt + 1'b1;
        seen <= (seen & ~(&act_cnt)) | e_good | e_tx;
        if (&act_cnt) act <= seen ? ~act : 1'b0;
    end
endmodule
`default_nettype wire
