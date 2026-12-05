// SFP A of k7_trader: verilog-ethernet 10G MAC without its frame FIFOs, so that market data
// reaches the trader cut-through (tr_shell holds a datagram only until its FCS is checked).
//   RX: MAC on rx_clk -> low-latency async FIFO (tr_rxcdc.v; not a frame FIFO, whole frames) -> tx_clk beat stream, which goes
//       to both the trader (tr_shell) and, through a frame FIFO that drops bad frames, to the
//       k7_link responder (ARP / ping / UDP 7) with the 1/s ARP heartbeat, as in link_port.
//   TX: orders from tr_shell go first; responder frames go through a TX frame FIFO, and a frame
//       is never interrupted (the MAC must not underflow).
// Port counters (st) as link_port, for the k7_link registers at 0x200; rx_badfcs counts every
// bad frame (the MAC's FCS / framing flags are in the rx_clk domain and not split here).
`default_nettype none
module trader_port #(
    parameter [47:0] LOCAL_MAC = 48'h02_4B_37_00_00_6E,
    parameter [31:0] LOCAL_IP  = {8'd10, 8'd20, 8'd0, 8'd1},
    parameter integer SNAP_BITS = 16,
    parameter integer HB_PERIOD = 0,
    parameter [31:0]  HB_TPA    = 32'd0,
    parameter integer RXCDC     = 1,     // 1: tr_rxcdc, 0: the axis_async_fifo 512 (0x0011000C and before)
    parameter integer RXCDC_RDREG = 0    // tr_rxcdc RD_REG: 1 registers its output (+1 core cycle; timing fallback)
) (
    input  wire        tx_clk, tx_rst, rx_clk, rx_rst,
    output wire [63:0] xgmii_txd,
    output wire [7:0]  xgmii_txc,
    input  wire [63:0] xgmii_rxd,
    input  wire [7:0]  xgmii_rxc,
    // RX beats (tx_clk) for the trader
    output wire        rb_valid,
    output wire [63:0] rb_data,
    output wire [7:0]  rb_keep,
    output wire        rb_last,
    output wire        rb_user,
    // order frames from the trader
    input  wire        ot_valid,
    output wire        ot_ready,
    input  wire [63:0] ot_data,
    input  wire [7:0]  ot_keep,
    input  wire        ot_last,
    input  wire        ot_user,           // last beat: the MAC ends the frame with an error (FCS speculation)
    output reg  [255:0] st = 256'd0,
    output reg          st_tgl = 1'b0,
    output reg          act = 1'b0
);
    // ---------------- MAC ----------------
    wire [63:0] mrd;  wire [7:0] mrk;  wire mrv, mrl, mru;
    wire [63:0] mtd;  wire [7:0] mtk;  wire mtv, mtr, mtl, mtu;
    eth_mac_10g #(.ENABLE_PADDING(1), .ENABLE_DIC(1), .MIN_FRAME_LENGTH(64)) u_mac (
        .rx_clk(rx_clk), .rx_rst(rx_rst), .tx_clk(tx_clk), .tx_rst(tx_rst),
        .tx_axis_tdata(mtd), .tx_axis_tkeep(mtk), .tx_axis_tvalid(mtv), .tx_axis_tready(mtr),
        .tx_axis_tlast(mtl), .tx_axis_tuser(mtu),
        .rx_axis_tdata(mrd), .rx_axis_tkeep(mrk), .rx_axis_tvalid(mrv), .rx_axis_tlast(mrl),
        .rx_axis_tuser(mru),
        .xgmii_rxd(xgmii_rxd), .xgmii_rxc(xgmii_rxc), .xgmii_txd(xgmii_txd), .xgmii_txc(xgmii_txc),
        .tx_ptp_ts(96'd0), .rx_ptp_ts(96'd0), .tx_axis_ptp_ts(), .tx_axis_ptp_ts_tag(),
        .tx_axis_ptp_ts_valid(),
        .tx_error_underflow(), .rx_error_bad_frame(), .rx_error_bad_fcs(),
        .cfg_ifg(8'd12), .cfg_tx_enable(1'b1), .cfg_rx_enable(1'b1)
    );

    // ---------------- RX: rx_clk -> tx_clk, cut-through ----------------
    // RXCDC 1 (default): tr_rxcdc, the low-latency LUTRAM crossing (2 core cycles less to the first beat);
    // 0: the axis_async_fifo 512 of 0x0011000C and before (kept for A/B sims).
    generate if (RXCDC != 0) begin : g_rxq
        tr_rxcdc #(.RD_REG(RXCDC_RDREG)) u_rxq (
            .wr_clk(rx_clk), .wr_rst(rx_rst),
            .s_valid(mrv), .s_last(mrl), .s_user(mru), .s_data(mrd), .s_keep(mrk),
            .rd_clk(tx_clk), .rd_rst(tx_rst),
            .m_valid(rb_valid), .m_data(rb_data), .m_keep(rb_keep), .m_last(rb_last), .m_user(rb_user)
        );
    end else begin : g_rxa
    axis_async_fifo #(.DEPTH(512), .DATA_WIDTH(64), .KEEP_ENABLE(1), .KEEP_WIDTH(8), .LAST_ENABLE(1),
        .USER_ENABLE(1), .USER_WIDTH(1), .FRAME_FIFO(0)) u_rxcdc (
        .s_clk(rx_clk), .s_rst(rx_rst),
        .s_axis_tdata(mrd), .s_axis_tkeep(mrk), .s_axis_tvalid(mrv), .s_axis_tready(),
        .s_axis_tlast(mrl), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(mru),
        .m_clk(tx_clk), .m_rst(tx_rst),
        .m_axis_tdata(rb_data), .m_axis_tkeep(rb_keep), .m_axis_tvalid(rb_valid), .m_axis_tready(1'b1),
        .m_axis_tlast(rb_last), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(rb_user),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(), .s_status_bad_frame(),
        .s_status_good_frame(), .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame()
    );
    end endgenerate

    // ---------------- responder path ----------------
    wire [63:0] fd;  wire [7:0] fk;  wire fv, fr, fl, fu, f_ovf;
    axis_fifo #(.DEPTH(16384), .DATA_WIDTH(64), .KEEP_ENABLE(1), .KEEP_WIDTH(8), .LAST_ENABLE(1),
        .USER_ENABLE(1), .USER_WIDTH(1), .FRAME_FIFO(1), .DROP_BAD_FRAME(1), .DROP_WHEN_FULL(1)) u_rspin (
        .clk(tx_clk), .rst(tx_rst),
        .s_axis_tdata(rb_data), .s_axis_tkeep(rb_keep), .s_axis_tvalid(rb_valid), .s_axis_tready(),
        .s_axis_tlast(rb_last), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(rb_user),
        .m_axis_tdata(fd), .m_axis_tkeep(fk), .m_axis_tvalid(fv), .m_axis_tready(fr),
        .m_axis_tlast(fl), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(fu),
        .pause_req(1'b0), .pause_ack(),
        .status_depth(), .status_depth_commit(), .status_overflow(f_ovf), .status_bad_frame(),
        .status_good_frame()
    );

    wire [63:0] etd;  wire [7:0] etk;  wire etv, etr, etl, etu;
    wire e_arp, e_icmp, e_udp;
    echo_core #(.LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP)) u_echo (
        .clk(tx_clk), .rst(tx_rst),
        .s_tdata(fd), .s_tkeep(fk), .s_tvalid(fv), .s_tready(fr), .s_tlast(fl), .s_tuser(fu),
        .m_tdata(etd), .m_tkeep(etk), .m_tvalid(etv), .m_tready(etr), .m_tlast(etl), .m_tuser(etu),
        .ev_arp(e_arp), .ev_icmp(e_icmp), .ev_udp(e_udp)
    );

    // heartbeat ARP request, 42 bytes in 6 words (the MAC pads it to 60), as in link_port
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
    wire       rtr;                       // responder TX FIFO ready
    wire hb_start = hb_pend & ~hb_act & ~e_mid;
    wire sel_hb   = (HB_PERIOD != 0) & (hb_act | hb_start);
    reg [63:0] hb_d;
    always @* case (hb_w)
        3'd0: hb_d = hb_word(0);  3'd1: hb_d = hb_word(1);  3'd2: hb_d = hb_word(2);
        3'd3: hb_d = hb_word(3);  3'd4: hb_d = hb_word(4);  default: hb_d = hb_word(5);
    endcase
    wire [63:0] rsd = sel_hb ? hb_d : etd;
    wire [7:0]  rsk = sel_hb ? ((hb_w == 3'd5) ? 8'h03 : 8'hFF) : etk;
    wire        rsv = sel_hb ? 1'b1 : etv;
    wire        rsl = sel_hb ? (hb_w == 3'd5) : etl;
    wire        rsu = sel_hb ? 1'b0 : etu;
    assign etr = ~sel_hb & rtr;
    always @(posedge tx_clk) begin
        if (tx_rst || HB_PERIOD == 0) begin
            hb_pend <= 1'b0;  hb_act <= 1'b0;  hb_w <= 3'd0;  hb_cnt <= 32'd0;  e_mid <= 1'b0;
        end else begin
            if (hb_cnt == HB_PERIOD - 1) begin hb_cnt <= 32'd0; hb_pend <= 1'b1; end
            else hb_cnt <= hb_cnt + 1'b1;
            if (~sel_hb & etv & rtr) e_mid <= ~etl;
            if (hb_start) begin hb_act <= 1'b1; hb_pend <= 1'b0; end
            if (sel_hb & rtr) begin
                hb_w <= (hb_w == 3'd5) ? 3'd0 : hb_w + 1'b1;
                if (hb_w == 3'd5) hb_act <= 1'b0;
            end
        end
    end

    wire [63:0] qd;  wire [7:0] qk;  wire qv, qr, ql;
    axis_fifo #(.DEPTH(16384), .DATA_WIDTH(64), .KEEP_ENABLE(1), .KEEP_WIDTH(8), .LAST_ENABLE(1),
        .USER_ENABLE(1), .USER_WIDTH(1), .FRAME_FIFO(1), .DROP_BAD_FRAME(1)) u_rspout (
        .clk(tx_clk), .rst(tx_rst),
        .s_axis_tdata(rsd), .s_axis_tkeep(rsk), .s_axis_tvalid(rsv), .s_axis_tready(rtr),
        .s_axis_tlast(rsl), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(rsu),
        .m_axis_tdata(qd), .m_axis_tkeep(qk), .m_axis_tvalid(qv), .m_axis_tready(qr),
        .m_axis_tlast(ql), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
        .pause_req(1'b0), .pause_ack(),
        .status_depth(), .status_depth_commit(), .status_overflow(), .status_bad_frame(),
        .status_good_frame()
    );

    // ---------------- TX mux: orders first, whole frames ----------------
    reg  busy = 1'b0, sel_o = 1'b0;
    wire pick_o = busy ? sel_o : ot_valid;
    assign mtd = pick_o ? ot_data : qd;
    assign mtk = pick_o ? ot_keep : qk;
    assign mtl = pick_o ? ot_last : ql;
    assign mtv = pick_o ? ot_valid : qv;
    assign mtu = pick_o & ot_user;
    assign ot_ready = pick_o & mtr;
    assign qr       = ~pick_o & mtr;
    always @(posedge tx_clk) begin
        if (mtv & mtr) begin
            busy  <= ~mtl;
            sel_o <= pick_o;
        end
        if (tx_rst) busy <= 1'b0;
    end

    // ---------------- counters (as link_port) ----------------
    reg [255:0] c = 256'd0;
    reg [SNAP_BITS-1:0] snap_cnt = 0;
    reg [22:0] act_cnt = 23'd0;
    reg        seen = 1'b0;
    wire e_good = rb_valid & rb_last & ~rb_user;
    wire e_bad  = rb_valid & rb_last & rb_user;
    wire e_tx   = mtv & mtr & mtl;
    wire [7:0] ev = {e_tx, e_udp, e_icmp, e_arp, f_ovf, e_bad, e_bad, e_good};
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
