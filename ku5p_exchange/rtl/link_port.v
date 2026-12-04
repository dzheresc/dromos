// One 10GBASE-R port (from k7_link; ku5p_10g: MAC/IP are inputs, tx_clk is the lane's own 156.25 MHz GT user clock): verilog-ethernet 10G MAC + reply-only responder + counters.
// Logic and MAC TX run on tx_clk (gated 156.25 MHz TX PCS clock); the MAC RX side runs on
// rx_clk (this port's recovered PCS clock) and crosses in the MAC's RX async FIFO, which
// passes only whole frames with a good FCS.
`default_nettype none
module link_port #(
    parameter integer SNAP_BITS = 16      // counter snapshot period: 2^SNAP_BITS tx_clk cycles
) (
    input  wire        tx_clk, tx_rst, rx_clk, rx_rst,
    input  wire [47:0] local_mac,         // tx_clk domain, quasi-static
    input  wire [31:0] local_ip,
    output wire [63:0] xgmii_txd,
    output wire [7:0]  xgmii_txc,
    input  wire [63:0] xgmii_rxd,
    input  wire [7:0]  xgmii_rxc,
    // counters, snapshot (tx_clk); st_tgl flips with each snapshot, which then holds 0.4 ms
    output reg  [255:0] st = 256'd0,      // {tx, udp, icmp, arp, rx_ovf, rx_badframe, rx_badfcs, rx_good}
    output reg          st_tgl = 1'b0,
    output reg          act = 1'b0,       // flips about every 54 ms while frames move (LED)
    // aux TX frames (e.g. lat_gen), sent between reply frames, never inside one; tie a_tvalid 0 if unused
    input  wire [63:0] a_tdata,
    input  wire [7:0]  a_tkeep,
    input  wire        a_tvalid,
    output wire        a_tready,
    input  wire        a_tlast,
    input  wire        a_tuser,           // bad frame (the MAC's TX frame FIFO drops it)
    // ku5p_exchange cut-through MAC RX tap (rx_clk domain, BEFORE the RX frame FIFO, no
    // backpressure): every frame as the MAC decodes it, bad ones included (r_tuser on the last beat =
    // bad FCS / framing error). r_tfirst marks a frame's first beat; a frame cut off by an RX reset
    // has no last beat, the next r_tfirst tells the consumer it was abandoned.
    output wire [63:0] r_tdata,
    output wire [7:0]  r_tkeep,
    output wire        r_beat,
    output wire        r_tlast,
    output wire        r_tuser,
    output wire        r_tfirst,
    output wire        tx_ufl,            // the MAC's TX ran dry mid-frame and sent it with /E/ (tx_clk pulse)
    // ku5p_exchange: RX timestamps. ts_clk/ts_cyc = the core clock and its cycle counter; r_ts
    // (with the r_* tap) = ts_cyc at the frame's first beat in the MAC RX (rx_clk)
    input  wire        ts_clk,
    input  wire [63:0] ts_cyc,
    output wire [63:0] r_ts
);
    wire [63:0] rxd, txd;  wire [7:0] rxk, txk;
    wire rxv, rxr, rxl, txv, txr, txl, txu;
    wire [64:0] rxu_ts;                   // {rx timestamp, bad frame}, after the RX frame FIFO
    wire rxu = rxu_ts[0];
    wire [63:0] etd;  wire [7:0] etk;  wire etv, etr, etl, etu;   // echo_core output
    // cut-through tap: the MAC's own RX output (rx_clk)
    wire [63:0] rwd;  wire [7:0] rwk;  wire rwv, rwl;  wire [64:0] rwu;
    reg  r_in = 1'b0;
    always @(posedge rx_clk)
        if (rx_rst) r_in <= 1'b0; else if (rwv) r_in <= ~rwl;
    assign r_tdata = rwd;  assign r_tkeep = rwk;  assign r_beat = rwv;
    assign r_tlast = rwl;  assign r_tuser = rwu[0];  assign r_tfirst = rwv & ~r_in;
    assign r_ts = rwu[64:1];
    wire e_good, e_fcs, e_bad, e_ovf, e_tx, e_arp, e_icmp, e_udp;

    eth_mac_10g_fifo #(
        .ENABLE_PADDING(1), .ENABLE_DIC(1), .MIN_FRAME_LENGTH(64),
        // TX FIFO not a frame FIFO (tx-ex-cttx): frames go out cut-through. The responder's frames come from
        // the RX frame FIFO, so they are whole and stream without gaps; the exchange's aux frames are
        // gated in ex_core (ex_txgate.v), which also ends a frame that runs dry with tuser (/E/).
        // No TX FIFO at all since 0x0010000D (TX_FIFO_BYPASS, a local eth_mac_10g_fifo change): it was an async
        // FIFO with tx_clk on both sides, about 5 cycles of pointer sync. Its latency looked like prefill but was
        // not: it sat behind the gate, which read into it at line rate (it was always ready), so the beats in
        // flight in it had already left the gate's buffer, and a gap at the gate reached the MAC 5 cycles later
        // unchanged; while the MAC held tready low (IFG) it even let the gate's buffer drain ahead. Without it the
        // MAC's tready stalls the gate directly, and the gate keeps >= 2 beats before a running frame's last
        // beat in every tb_cttx mode (same clock, +-200 ppm, gated, gated +-200 ppm; 0 aborts). The responder's
        // frames come whole from the RX frame FIFO and stream without gaps.
        .TX_FIFO_DEPTH(16384), .TX_FRAME_FIFO(0), .TX_FIFO_BYPASS(1),
        .RX_FIFO_DEPTH(16384), .RX_FRAME_FIFO(1),
        .PTP_TS_ENABLE(1), .PTP_TS_FMT_TOD(0), .PTP_TS_WIDTH(64), .TX_PTP_TAG_ENABLE(0)
    ) u_mac (
        .rx_clk(rx_clk), .rx_rst(rx_rst), .tx_clk(tx_clk), .tx_rst(tx_rst),
        .logic_clk(tx_clk), .logic_rst(tx_rst), .ptp_sample_clk(ts_clk),
        .tx_axis_tdata(txd), .tx_axis_tkeep(txk), .tx_axis_tvalid(txv),
        .tx_axis_tready(txr), .tx_axis_tlast(txl), .tx_axis_tuser(txu),
        .m_axis_tx_ptp_ts_96(), .m_axis_tx_ptp_ts_tag(), .m_axis_tx_ptp_ts_valid(), .m_axis_tx_ptp_ts_ready(1'b1),
        .rx_axis_tdata(rxd), .rx_axis_tkeep(rxk), .rx_axis_tvalid(rxv),
        .rx_axis_tready(rxr), .rx_axis_tlast(rxl), .rx_axis_tuser(rxu_ts),
        .rx_raw_tdata(rwd), .rx_raw_tkeep(rwk), .rx_raw_tvalid(rwv), .rx_raw_tlast(rwl), .rx_raw_tuser(rwu),
        .xgmii_rxd(xgmii_rxd), .xgmii_rxc(xgmii_rxc), .xgmii_txd(xgmii_txd), .xgmii_txc(xgmii_txc),
        .tx_error_underflow(tx_ufl), .tx_fifo_overflow(), .tx_fifo_bad_frame(), .tx_fifo_good_frame(),
        .rx_error_bad_frame(e_bad), .rx_error_bad_fcs(e_fcs), .rx_fifo_overflow(e_ovf),
        .rx_fifo_bad_frame(), .rx_fifo_good_frame(e_good),
        .ptp_ts_96(ts_cyc), .ptp_ts_step(1'b0),
        .cfg_ifg(8'd12), .cfg_tx_enable(1'b1), .cfg_rx_enable(1'b1)
    );

    echo_core u_echo (
        .clk(tx_clk), .rst(tx_rst), .local_mac(local_mac), .local_ip(local_ip),
        .s_tdata(rxd), .s_tkeep(rxk), .s_tvalid(rxv), .s_tready(rxr), .s_tlast(rxl), .s_tuser(rxu),
        .m_tdata(etd), .m_tkeep(etk), .m_tvalid(etv), .m_tready(etr), .m_tlast(etl), .m_tuser(etu),
        .ev_arp(e_arp), .ev_icmp(e_icmp), .ev_udp(e_udp)
    );

    // ---- TX mux: echo_core replies and aux frames, switched only between frames ----
    reg  a_act = 1'b0, e_mid = 1'b0;
    wire a_start = a_tvalid & ~a_act & ~e_mid;
    wire sel_a   = a_act | a_start;
    assign txd = sel_a ? a_tdata : etd;
    assign txk = sel_a ? a_tkeep : etk;
    assign txv = sel_a ? a_tvalid : etv;
    assign txl = sel_a ? a_tlast : etl;
    assign txu = sel_a ? a_tuser : etu;
    assign etr = ~sel_a & txr;
    assign a_tready = sel_a & txr;
    always @(posedge tx_clk) begin
        if (tx_rst) begin
            a_act <= 1'b0;  e_mid <= 1'b0;
        end else begin
            if (~sel_a & etv & txr) e_mid <= ~etl;
            if (a_start) a_act <= 1'b1;
            if (sel_a & a_tvalid & txr & a_tlast) a_act <= 1'b0;
        end
    end

    reg [255:0] c = 256'd0;
    reg [SNAP_BITS-1:0] snap_cnt = 0;
    reg [22:0] act_cnt = 23'd0;           // 2^23 / 156.25 MHz = 54 ms
    reg        seen = 1'b0;
    // TX frames: counted entering the MAC's TX FIFO (its good-frame status exists only for a frame FIFO)
    assign e_tx = txv & txr & txl;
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
