// k7_trader order-entry back end (tx_clk): one 'O' per datagram, sent at once.
// Frame (90 bytes, 12 beats): Ethernet to EX_MAC, IPv4 LOCAL_IP -> EX_IP (DF, TTL 64, header
// checksum), UDP 9200 -> 9000 (checksum 0, length 56), the 16-byte header (magic OE, count 1,
// version 2, seq = datagram counter from 1, epoch 0, flags 0, ts48 = ns when built), the message.
// At the first beat handed to the MAC: a dgram id is taken, and two log records are queued:
// the message copy (kind 0x02, aux = tick-to-trade cycles, 0 if not applicable) and the header
// (kind 0x05 code 2). The copy is logged at TX rather than at core output so that its aux can
// hold the latency; nothing else happens to the message in between.
`default_nettype none
module tr_tx #(
    parameter [47:0] LOCAL_MAC = 48'h02_4B_37_00_00_6E,
    parameter [31:0] LOCAL_IP  = {8'd10, 8'd20, 8'd0, 8'd1},
    parameter [15:0] SRC_PORT  = 16'd9200,
    parameter [15:0] DST_PORT  = 16'd9000
) (
    input  wire         clk, rst,
    input  wire [63:0]  now_cyc, now_ns,
    input  wire [47:0]  ex_mac,
    input  wire [31:0]  ex_ip,
    // orders from the core (after the kill gate)
    input  wire         o_valid,
    output wire         o_ready,
    input  wire [255:0] o_msg,
    input  wire [31:0]  o_aux,           // low 32 bits of the rx ts (cycles) of the 'Q' that caused it
    input  wire         o_auxv,          // o_aux is meaningful
    // to the MAC (via the TX mux)
    output wire         m_valid,
    output wire [63:0]  m_data,
    output wire [7:0]   m_keep,
    output wire         m_last,
    input  wire         m_ready,
    // dgram id, taken while id_req is high
    output wire         id_req,
    input  wire [15:0]  id_in,
    // log records
    output reg          lg_push = 1'b0,
    output reg  [511:0] lg_rec,
    input  wire         lg_room,
    // tick-to-trade
    output reg          t2t_v = 1'b0,
    output reg  [31:0]  t2t = 32'd0,
    output reg          ev_tx = 1'b0
);
    `include "tr_defs.vh"

    function [15:0] sw16(input [15:0] v); sw16 = {v[7:0], v[15:8]}; endfunction
    function [31:0] sw32(input [31:0] v); sw32 = {v[7:0], v[15:8], v[23:16], v[31:24]}; endfunction
    function [47:0] sw48(input [47:0] v); sw48 = {v[7:0], v[15:8], v[23:16], v[31:24], v[39:32], v[47:40]}; endfunction

    reg  [15:0] ip_id = 16'd0;
    reg  [31:0] seq = 32'd1;

    reg [767:0] fr = 768'd0;
    reg         busy = 1'b0;
    reg [3:0]   w = 4'd0;
    reg [31:0]  aux = 32'd0;
    reg         auxv = 1'b0;
    reg [255:0] msg_q = 256'd0;
    reg [127:0] hdr_q = 128'd0;
    reg         hdr_pend = 1'b0;
    reg [15:0]  id_q = 16'd0;

    assign o_ready = ~busy & lg_room & ~hdr_pend;
    assign m_valid = busy;
    assign m_data  = fr[64*w +: 64];
    assign m_keep  = (w == 4'd11) ? 8'h03 : 8'hFF;
    assign m_last  = (w == 4'd11);
    wire   go      = busy & m_ready;
    assign id_req  = go & (w == 4'd0);
    // IPv4 header checksum, registered, for the ip_id the next frame will carry: ip_id steps on a
    // frame's last beat and the next order can be taken the very next cycle, so the checksum is
    // computed from the stepped value in that cycle already (a back-to-back frame got the previous
    // frame's checksum before).
    reg  [15:0] csum = 16'd0;
    reg  [31:0] ex_ip_q = 32'd0;         // the EX_IP that csum was computed from (a write lands in both together)
    wire        id_step = go & (w == 4'd11);
    wire [15:0] id_nx = id_step ? ip_id + 1'b1 : ip_id;
    wire [19:0] csum_raw = 20'h4500 + 20'h004C + id_nx + 20'h4000 + 20'h4011 +
                           LOCAL_IP[31:16] + LOCAL_IP[15:0] + ex_ip[31:16] + ex_ip[15:0];
    wire [16:0] csum_f1 = csum_raw[15:0] + csum_raw[19:16];
    always @(posedge clk) begin csum <= ~(csum_f1[15:0] + csum_f1[16]);  ex_ip_q <= ex_ip; end

    wire [127:0] hdr = {now_ns[47:0], 8'd0, 8'd0, seq, 8'd2, 8'd1, 16'h454F};
    wire [31:0]  lat = now_cyc[31:0] - aux;

    always @(posedge clk) begin
        lg_push <= 1'b0;  t2t_v <= 1'b0;  ev_tx <= 1'b0;
        if (o_valid & o_ready) begin
            busy <= 1'b1;  w <= 4'd0;
            aux <= o_aux;  auxv <= o_auxv;  msg_q <= o_msg;  hdr_q <= hdr;
            fr <= {48'd0, o_msg, hdr, 16'h0000, sw16(16'd56), sw16(DST_PORT), sw16(SRC_PORT),
                   sw32(ex_ip_q), sw32(LOCAL_IP), sw16(csum), 8'h11, 8'h40, sw16(16'h4000), sw16(ip_id),
                   sw16(16'd76), 8'h00, 8'h45, sw16(16'h0800), sw48(LOCAL_MAC), sw48(ex_mac)};
        end
        if (go) begin
            w <= w + 1'b1;
            if (w == 4'd0) begin
                id_q <= id_in;  hdr_pend <= 1'b1;  ev_tx <= 1'b1;
                lg_push <= 1'b1;
                lg_rec  <= lrec(now_ns, K_OE_OUT, 16'd0, id_in, ex_ip, DST_PORT, auxv ? lat : 32'd0, msg_q);
                t2t_v <= auxv;  t2t <= lat;
            end
            if (w == 4'd11) begin
                busy <= 1'b0;  ip_id <= ip_id + 1'b1;  seq <= seq + 1'b1;
            end
        end
        if (hdr_pend & ~(go & (w == 4'd0)) & lg_room) begin
            hdr_pend <= 1'b0;
            lg_push <= 1'b1;
            lg_rec  <= lrec(now_ns, K_HDR, 16'd2, id_q, ex_ip, DST_PORT, 32'd0, {128'd0, hdr_q});
        end
        if (rst) begin
            busy <= 1'b0;  w <= 4'd0;  hdr_pend <= 1'b0;  ip_id <= 16'd0;  seq <= 32'd1;
        end
    end
endmodule
`default_nettype wire
