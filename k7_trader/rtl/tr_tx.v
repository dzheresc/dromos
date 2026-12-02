// k7_trader order-entry back end (tx_clk): one 'O' per datagram, sent at once.
// Frame (90 bytes, 12 beats): Ethernet to EX_MAC, IPv4 LOCAL_IP -> EX_IP (DF, TTL 64, header
// checksum), UDP 9200 -> 9000 (checksum 0, length 56), the 16-byte header (magic OE, count 1,
// version 2, seq = datagram counter from 1, epoch 0, flags 0, ts48 = ns when built), the message.
// At the first beat handed to the MAC: a dgram id is taken, and two log records are queued:
// the message copy (kind 0x02, aux = tick-to-trade cycles, 0 if not applicable) and the header
// (kind 0x05 code 2). The copy is logged at TX rather than at core output so that its aux can
// hold the latency; nothing else happens to the message in between.
// FCS speculation: every order carries its dependency dep (tr_spec). Before its first beat the order
// waits until tr_spec says go: at once if it depends on no speculative input or on a good one; if its
// datagram is still arriving, once that frame has at most tr_spec.EARLY beats left. An order whose
// datagram failed is dropped (never sent). An order sent early is checked again on its last beat: if
// its datagram is not good by then, the frame is killed on the wire (m_user on the last beat: the MAC
// ends it with an error, the exchange drops it). A dropped or killed order (pend timeout included)
// logs 0x30 code 0x0122 (aux [15:0] = 1 dropped: datagram failed, 2 killed on the wire, 3 dropped: no
// verdict after TMO cycles, 4 dropped: KILL engaged while it was pending; aux [31:24] = the dependency's
// sq; msg = the order) and asks the shell for
// a synthetic 'C' (reason 'V') to the core, so the core's outstanding order ends as the exchange never
// saw it. A killed frame takes no OE seq and no ip_id (the exchange sees the next one in sequence).
// Tick-to-trade (t2t_v) is reported on the frame's last beat, only for frames that were not killed; the
// order copy (0x02, aux = t2t) is still logged at the first beat, the 0x0122 record marks it killed.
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
    input  wire [8:0]   o_dep,           // speculation dependency (tr_spec)
    // tr_spec query for the order at hand
    output wire [8:0]   q_dep,
    input  wire         q_go, q_bad, q_good,
    input  wire         kill,            // KILL engaged: a pending order is dropped (aux 4)
    // to the MAC (via the TX mux)
    output wire         m_valid,
    output wire [63:0]  m_data,
    output wire [7:0]   m_keep,
    output wire         m_last,
    output wire         m_user,          // last beat: kill this frame (FCS speculation failed)
    input  wire         m_ready,
    // dgram id, taken while id_req is high
    output wire         id_req,
    output wire         id_may,          // id_req may be high this cycle (a superset, from registers)
    input  wire [15:0]  id_in,
    // log records
    output reg          lg_push = 1'b0,
    output reg  [511:0] lg_rec,
    input  wire         lg_room,
    // tick-to-trade
    output reg          t2t_v = 1'b0,
    output reg  [31:0]  t2t = 32'd0,
    output reg          ev_tx = 1'b0,
    // a synthetic 'C' for the core (an order that was dropped or killed), one pulse each
    output reg          sc_v = 1'b0,
    output reg  [255:0] sc_msg = 256'd0,
    input  wire         sc_room,         // >= 2 free in the shell's queue
    output reg          ev_abort = 1'b0
);
    parameter integer TMO = 4096;        // an order still pending after TMO cycles is dropped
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
    reg [8:0]   dep_q = 9'd0;
    reg         pend = 1'b0;            // an order taken, waiting for tr_spec's go
    reg [12:0]  pcnt = 13'd0;           // cycles pending
    reg         kill_q = 1'b0;          // registered: the frame on the wire must be killed (its datagram not good)
    reg         ab_pend = 1'b0;         // 0x0122 record to log
    reg [15:0]  ab_why = 16'd0;
    reg [8:0]   ab_dep = 9'd0;
    reg [15:0]  ab_id = 16'd0;

    // tr_spec is asked about the taken order (pend / sending) or the one on offer
    assign q_dep   = (pend | busy) ? dep_q : o_dep;
    assign o_ready = ~busy & ~pend & lg_room & ~hdr_pend & ~ab_pend & sc_room;
    assign m_valid = busy;
    assign m_data  = fr[64*w +: 64];
    assign m_keep  = (w == 4'd11) ? 8'h03 : 8'hFF;
    assign m_last  = (w == 4'd11);
    assign m_user  = (w == 4'd11) & kill_q;
    wire   go      = busy & m_ready;
    assign id_req  = go & (w == 4'd0);
    assign id_may  = busy & (w == 4'd0);
    wire   take    = o_valid & o_ready;
    wire   drop    = pend & (q_bad | (pcnt == TMO) | kill);   // datagram failed, no verdict in time, KILL
    reg         t2t_p = 1'b0;           // t2t of the frame on the wire, reported at its last beat if not killed
    reg  [31:0] t2t_q = 32'd0;
    // IPv4 header checksum, registered, for the ip_id the next frame will carry: ip_id steps on a
    // frame's last beat and the next order can be taken the very next cycle, so the checksum is
    // computed from the stepped value in that cycle already (a back-to-back frame got the previous
    // frame's checksum before).
    reg  [15:0] csum = 16'd0;
    reg  [31:0] ex_ip_q = 32'd0;         // the EX_IP that csum was computed from (a write lands in both together)
    wire        id_step = go & (w == 4'd11) & ~kill_q;
    wire [15:0] id_nx = id_step ? ip_id + 1'b1 : ip_id;
    wire [19:0] csum_raw = 20'h4500 + 20'h004C + id_nx + 20'h4000 + 20'h4011 +
                           LOCAL_IP[31:16] + LOCAL_IP[15:0] + ex_ip[31:16] + ex_ip[15:0];
    wire [16:0] csum_f1 = csum_raw[15:0] + csum_raw[19:16];
    always @(posedge clk) begin csum <= ~(csum_f1[15:0] + csum_f1[16]);  ex_ip_q <= ex_ip; end

    wire [127:0] hdr = {now_ns[47:0], 8'd0, 8'd0, seq, 8'd2, 8'd1, 16'h454F};
    wire [31:0]  lat = now_cyc[31:0] - aux;

    // the synthetic 'C' for an aborted order (Canceled layout, reason 'V'): symbol, user, token, qty of the order
    function [255:0] synth_c(input [255:0] o, input [63:0] ts);
        synth_c = {ts, 32'd0, o[159:128], 32'd0, o[95:64], o[63:48], o[47:32], 16'd0, "V", "C"};
    endfunction

    always @(posedge clk) begin
        lg_push <= 1'b0;  t2t_v <= 1'b0;  ev_tx <= 1'b0;  sc_v <= 1'b0;  ev_abort <= 1'b0;
        // tr_spec's verdict for the frame on the wire, one cycle ahead of its last beat
        kill_q <= busy & ~q_good;
        if (take) begin
            dep_q <= o_dep;
            // go at once when clean / good / early; else wait (pend); a known-bad order is dropped (below)
            busy <= q_go;  pend <= ~q_go & ~q_bad;  pcnt <= 13'd0;
            w <= 4'd0;
            aux <= o_aux;  auxv <= o_auxv;  msg_q <= o_msg;  hdr_q <= hdr;
            fr <= {48'd0, o_msg, hdr, 16'h0000, sw16(16'd56), sw16(DST_PORT), sw16(SRC_PORT),
                   sw32(ex_ip_q), sw32(LOCAL_IP), sw16(csum), 8'h11, 8'h40, sw16(16'h4000), sw16(ip_id),
                   sw16(16'd76), 8'h00, 8'h45, sw16(16'h0800), sw48(LOCAL_MAC), sw48(ex_mac)};
        end
        if (pend) begin
            pcnt <= pcnt + 1'b1;
            if (drop) begin
                pend <= 1'b0;
                ab_pend <= 1'b1;  ab_why <= q_bad ? 16'd1 : kill ? 16'd4 : 16'd3;  ab_dep <= dep_q;  ab_id <= 16'd0;
                sc_v <= 1'b1;  sc_msg <= synth_c(msg_q, now_ns);  ev_abort <= 1'b1;
            end else if (q_go) begin
                pend <= 1'b0;  busy <= 1'b1;
            end
        end
        if (take & q_bad) begin                 // its datagram failed already: never sent
            ab_pend <= 1'b1;  ab_why <= 16'd1;  ab_dep <= o_dep;  ab_id <= 16'd0;
            sc_v <= 1'b1;  sc_msg <= synth_c(o_msg, now_ns);  ev_abort <= 1'b1;
        end
        if (go) begin
            w <= w + 1'b1;
            if (w == 4'd0) begin
                id_q <= id_in;  hdr_pend <= 1'b1;  ev_tx <= 1'b1;
                lg_push <= 1'b1;
                lg_rec  <= lrec(now_ns, K_OE_OUT, 16'd0, id_in, ex_ip, DST_PORT, auxv ? lat : 32'd0, msg_q);
                t2t_p <= auxv;  t2t_q <= lat;
            end
            if (w == 4'd11) begin
                busy <= 1'b0;
                t2t_v <= t2t_p & ~kill_q;  t2t <= t2t_q;
                if (kill_q) begin
                    // killed on the wire: no seq / ip_id used up; the core gets its 'C'
                    ab_pend <= 1'b1;  ab_why <= 16'd2;  ab_dep <= dep_q;  ab_id <= id_q;
                    sc_v <= 1'b1;  sc_msg <= synth_c(msg_q, now_ns);  ev_abort <= 1'b1;
                end else begin
                    ip_id <= ip_id + 1'b1;  seq <= seq + 1'b1;
                end
            end
        end
        if (hdr_pend & ~(go & (w == 4'd0)) & lg_room) begin
            hdr_pend <= 1'b0;
            lg_push <= 1'b1;
            lg_rec  <= lrec(now_ns, K_HDR, 16'd2, id_q, ex_ip, DST_PORT, 32'd0, {128'd0, hdr_q});
        end else if (ab_pend & ~(go & (w == 4'd0)) & lg_room) begin
            ab_pend <= 1'b0;
            lg_push <= 1'b1;
            lg_rec  <= lrec(now_ns, K_ERROR, E_SPEC_ORDER, ab_id, ex_ip, DST_PORT, {ab_dep[7:0], 8'd0, ab_why}, msg_q);
        end
        if (rst) begin
            busy <= 1'b0;  pend <= 1'b0;  w <= 4'd0;  hdr_pend <= 1'b0;  ab_pend <= 1'b0;  ip_id <= 16'd0;  seq <= 32'd1;
        end
    end
endmodule
`default_nettype wire
