`timescale 1ns / 1ps
// ku5p_exchange order-entry front end for one lane (core clock): OE datagrams = UDP to
// local_ip:9000 at local_mac, protocol.md "Datagram validation and overload".
//
// Input: the lane's MAC RX beats after the lane -> core clock crossing, no backpressure, cut-through
// (straight from the MAC, before its RX frame FIFO): bad frames arrive too. Nothing reaches the
// merge before the frame's last beat: messages are written to the buffer as they arrive, but the
// datagram is committed (cp) only at s_last with s_user = 0 (good FCS); s_user = 1 (bad FCS, /E/,
// link error) rolls the write pointer back silently (no record, as before: the MAC counts it,
// LANE_FCS / RX_BAD_FRAME). A frame abandoned without a last beat (RX reset mid-frame) is rolled
// back the same way when the next frame's first beat (s_first) arrives. Valid gaps mid-frame are fine. Frames that are not IPv4/UDP to our MAC and IP are ignored (the responder
// sees them on its own path); UDP to us on a port other than 9000 and 7 is dropped and logged.
//
// Checks (the first failing one names the drop, kind 0x30):
//   E_LENGTH  IHL != 5, a fragment, IP total length != 20 + UDP length, header incomplete,
//             UDP length != 8 + 16 + 32 * count, or the frame shorter than that
//   E_MAGIC   magic != "OE" (0x454F)      E_VERSION version != 2      E_COUNT count > 40
//   E_PORT    UDP to us, port not 9000 / 7 (aux = the port)
// The record has peer = source ip/port, aux = the bad value, msg = the first 32 bytes of the
// datagram as far as received.
//
// The UDP payload starts at frame byte 42 (2 mod 8); aligned word k (payload bytes 8k..8k+7)
// = {beat(6+k)[15:0], beat(5+k)[63:16]}. Words 0-1 are the 16-byte header, then 4 words per
// message.
//
// Output: committed entries, first word fall-through. A datagram is a header entry followed by
// its `count` message entries; the entries become visible together at the frame end (the write
// pointer rolls back on a drop):
//   header  [288] = 1  [287:240] source MAC  [239:224] source port  [223:192] source ip
//           [191:128] rx cycle of the frame's first beat (MAC RX)  [127:0] the 16-byte datagram header
//   message [288] = 0  [255:0] the message (byte i = bits 8i+7..8i)
// The buffer (2^AW entries) holds at least two maximum datagrams; the merge stage drains it at
// one entry per cycle and drops whole datagrams there if the engine FIFO is full, so it only
// overflows if the merge is stalled (then the datagram is dropped as E_FIFO_FULL).
`default_nettype none
module ex_rx #(
    parameter [1:0]   LANE = 2'd1,
    parameter integer AW   = 7,
    parameter integer FIRST_SYNC = 0     // 1: after a reset, ignore beats until the first s_first (ex_core:
                                         // the RX FIFO keeps draining while ex_rx is in reset, so the first
                                         // beat after the release may be in the middle of a frame)
) (
    input  wire         clk, rst,
    input  wire [47:0]  local_mac,       // quasi-static
    input  wire [31:0]  local_ip,
    // RX beats; s_ts = core cycle count at the frame's first beat in the MAC RX (protocol.md
    // "Timestamps": the input timestamp), from the MAC's PTP tuser, valid on the first beat
    input  wire         s_valid,
    input  wire [63:0]  s_data,
    input  wire [7:0]   s_keep,
    input  wire         s_last,
    input  wire         s_user,
    input  wire         s_first,         // first beat of a frame (0 when unused: in_frame tracks it)
    input  wire [63:0]  s_ts,
    // committed entries
    output reg          e_valid = 1'b0,
    output reg  [288:0] e_data = 289'd0,
    input  wire         e_pop,
    // drop records (kind 0x30), at most one per frame
    output reg          lg_push = 1'b0,
    output reg  [511:0] lg_rec = 512'd0,
    input  wire         lg_room,
    // counter events, one cycle each
    output reg          ev_frame = 1'b0,   // a frame arrived
    output reg          ev_dgram = 1'b0,   // a valid OE datagram was committed
    output reg          ev_drop  = 1'b0    // an OE-port / port datagram was dropped by validation
);
    `include "ex_defs.vh"

    reg         synced = 1'b0;             // FIRST_SYNC: an s_first was seen since the reset
    wire        s_v = s_valid & ((FIRST_SYNC == 0) | synced | s_first);   // the beats ex_rx takes

    function [7:0] B(input [63:0] w, input integer n); B = w[8*n +: 8]; endfunction
    function [3:0] popc(input [7:0] x);
        integer j; begin popc = 0; for (j = 0; j < 8; j = j + 1) popc = popc + x[j]; end
    endfunction

    // ---------------- frame parse ----------------
    reg         in_frame = 1'b0;
    reg  [10:0] bi = 11'd0;
    reg  [63:0] prev = 64'd0;
    reg  [63:0] ts_first = 64'd0;
    reg         mac_ok = 1'b0, type_ok = 1'b0, ihl_ok = 1'b0, frag = 1'b0, udp_ok = 1'b0;
    reg  [47:0] src_mac = 48'd0;
    reg  [15:0] ip_tlen = 16'd0;
    reg  [31:0] src_ip = 32'd0;
    reg  [15:0] dst_ip_hi = 16'd0;
    reg  [15:0] sport = 16'd0, dport = 16'd0, ulen = 16'd0;
    reg  [15:0] need = 16'd0;            // frame bytes needed: 34 + ulen
    reg         ulen_ok = 1'b0;
    reg         cand = 1'b0;             // UDP to us on 9000: an OE datagram being received
    reg         portdrop = 1'b0;         // UDP to us on another port (not 7)
    reg  [15:0] err = 16'd0;
    reg  [31:0] err_aux = 32'd0;
    reg  [127:0] hdr = 128'd0;
    reg  [127:0] m0 = 128'd0;            // first 16 bytes after the header (for drop records)
    reg  [5:0]  count = 6'd0;
    reg  [5:0]  nmsg = 6'd0;
    reg  [255:0] mbuf = 256'd0;
    reg         ovf = 1'b0;

    wire        first = s_v & (~in_frame | s_first);
    wire        abandon = s_v & s_first & in_frame;    // the previous frame never ended
    wire [10:0] b = first ? 11'd0 : bi;
    wire [63:0] aw = {s_data[15:0], prev[63:16]};
    wire [10:0] k = b - 11'd6;
    wire [15:0] h_magic = aw[15:0];
    wire [7:0]  h_count = aw[23:16], h_ver = aw[31:24];
    wire [14:0] nbytes = {b, 3'b000} + popc(s_keep);

    // ---------------- buffer ----------------
    localparam integer D = 1 << AW;
    reg [288:0] mem [0:D-1];
    reg [AW:0]  wp = 0, cp = 0, rp = 0, hp = 0;
    reg         mwe = 1'b0;
    reg [AW:0]  mwa = 0;
    reg [288:0] mwd = 289'd0;
    wire [AW:0] used = wp - rp;
    wire        mw_now = s_v & cand & (b >= 11'd8) & (k <= 11'd161) & (k[1:0] == 2'b01) &
                         (nmsg < count) & (err == 16'd0) & (used != D) & ~ovf;
    // a message that does not fit on this beat: ovf is only set at the next edge, too late when this
    // is the frame's last beat (the datagram would commit without its last message)
    wire        ovf_now = s_v & cand & (b >= 11'd8) & (k <= 11'd161) & (k[1:0] == 2'b01) &
                          (nmsg < count) & (err == 16'd0) & (used == D) & ~ovf;

    reg         cm = 1'b0;
    reg [AW:0]  cm_wp = 0;
    reg [288:0] cm_hdr = 289'd0;
    // Release in 2 cycles after the frame's last beat (ku5p-fcsrel; it was 4): messages are written into the buffer on
    // their own beat (no write register), and the header entry, whose content does not depend on the FCS, is written
    // early into its reserved slot, on the first cycle after the header's second word in which no message is written.
    // At the last beat with a good FCS, cp (what the read side may take) moves at once: the read side takes the header
    // the next cycle. Nothing reaches the merge before the verdict: cp only moves on s_last with s_user = 0.
    // If the header could not be written early (a frame that ends right after it), the commit takes the old path:
    // cm, the header written the next cycle together with cp.
    reg         h_ready = 1'b0;          // hdr holds both header words (after k == 1)
    reg         h_done = 1'b0;           // the header entry is in its slot
    wire [288:0] hdr_e = {1'b1, src_mac, sport, src_ip, ts_first, hdr};
    // ~ovf: a frame that found the buffer full at its header reservation (b == 4) has hp == wp, i.e. the slot of the
    // oldest unread entry: its header must never be written (review-am B1)
// ~first (review-am B4): in the first beat of a new frame, cand / h_ready may still be the abandoned previous frame's
    // (cut right after its header beat, the new s_first in the very next cycle); an early write then would set h_done
    // after b == 0 cleared it, and the new frame would commit over a header slot it never wrote
`ifdef MUT_HWR_OVF
    wire        h_wr = cand & h_ready & ~h_done & ~mw_now & ~cm & ~first;
`elsif MUT_HWR_FIRST
    wire        h_wr = cand & h_ready & ~h_done & ~mw_now & ~cm & ~ovf;
`else
    wire        h_wr = cand & h_ready & ~h_done & ~mw_now & ~cm & ~ovf & ~first;   // early header write, this cycle
`endif
    // single write port: message (mw_now), early header (h_wr), or the old-path header (cm)
    wire        mem_we = mw_now | h_wr | cm;
    wire [AW:0] mem_wa = mw_now ? wp : hp;
    wire [288:0] mem_wd = mw_now ? {1'b0, 32'd0, aw, mbuf[255:64]} : h_wr ? hdr_e : cm_hdr;
    // synthesis translate_off
    always @(posedge clk) if ((mw_now + h_wr + cm) > 1)
        $display("ERROR: ex_rx: two buffer writes in one cycle (msg %b hdr %b cm %b) at %0t", mw_now, h_wr, cm, $time);
    // synthesis translate_on
    reg         fe_v = 1'b0;
    reg [15:0]  fe_code = 16'd0;
    reg [31:0]  fe_aux = 32'd0;
    reg [255:0] fe_msg = 256'd0;

    always @(posedge clk) begin
        mwe <= 1'b0;  lg_push <= 1'b0;  cm <= 1'b0;
        ev_frame <= 1'b0;  ev_dgram <= 1'b0;  ev_drop <= 1'b0;
        if (s_v) prev <= s_data;

        if (abandon && cand) wp <= hp;     // drop its uncommitted entries (before this frame's b = 4)
        if (s_v) begin
            in_frame <= ~s_last;
            if (s_last) h_ready <= 1'b0;                  // the frame is over: no early header write after it
            bi <= s_last ? 11'd0 : (&b ? b : b + 1'b1);
            if (s_last) ev_frame <= 1'b1;
            case (b)
                11'd0: begin
                    ts_first <= s_ts;
                    mac_ok <= {B(s_data,0),B(s_data,1),B(s_data,2),B(s_data,3),B(s_data,4),B(s_data,5)} == local_mac;
                    src_mac[47:32] <= {B(s_data,6), B(s_data,7)};
                    cand <= 1'b0;  portdrop <= 1'b0;  err <= 16'd0;  err_aux <= 32'd0;  h_ready <= 1'b0;  h_done <= 1'b0;
                    nmsg <= 6'd0;  ovf <= 1'b0;  count <= 6'd0;  hdr <= 128'd0;  m0 <= 128'd0;
                end
                11'd1: begin
                    src_mac[31:0] <= {B(s_data,0), B(s_data,1), B(s_data,2), B(s_data,3)};
                    type_ok <= {B(s_data,4), B(s_data,5)} == 16'h0800;
                    ihl_ok  <= B(s_data,6) == 8'h45;
                end
                11'd2: begin
                    ip_tlen <= {B(s_data,0), B(s_data,1)};
                    frag    <= ({B(s_data,4), B(s_data,5)} & 16'h3FFF) != 16'd0;
                    udp_ok  <= B(s_data,7) == 8'd17;
                end
                11'd3: begin
                    src_ip    <= {B(s_data,2), B(s_data,3), B(s_data,4), B(s_data,5)};
                    dst_ip_hi <= {B(s_data,6), B(s_data,7)};
                end
                11'd4: begin : udp
                    reg [15:0] dp, ul;
                    dp = {B(s_data,4), B(s_data,5)};
                    ul = {B(s_data,6), B(s_data,7)};
                    sport <= {B(s_data,2), B(s_data,3)};
                    dport <= dp;
                    ulen  <= ul;
                    // UDP to our MAC and IP (IHL is checked below: with IHL != 5 the "UDP header"
                    // bytes are not the UDP header, but the datagram is dropped either way)
                    if (mac_ok & type_ok & udp_ok & ({dst_ip_hi, B(s_data,0), B(s_data,1)} == local_ip)) begin
                        if (dp == OE_PORT && s_last) begin
                            // a frame that ends on this beat (a bad runt: good frames are >= 60 B)
                            // reserves nothing: the frame end below would not see this cand
                        end else if (dp == OE_PORT) begin
                            cand <= 1'b1;
                            if (!ihl_ok || frag || ip_tlen != 16'd20 + ul) begin
                                err <= E_LENGTH;  err_aux <= {16'd0, ul};
                            end
                            hp <= wp;                       // reserve the header slot
                            if (used == D) ovf <= 1'b1; else wp <= wp + 1'b1;
                        end else if (dp != ECHO_PORT) begin
                            portdrop <= 1'b1;
                        end
                    end
                end
                11'd5: need <= 16'd34 + ulen;
                default: ;
            endcase

            if (cand && b >= 11'd6) begin
                if (k == 11'd0) begin
                    hdr[63:0] <= aw;
                    count <= h_count[5:0];
                    ulen_ok <= ulen == 16'd24 + {h_count[5:0], 5'd0};
                    if (err == 16'd0) begin
                        if (h_magic != 16'h454F)      begin err <= E_MAGIC;   err_aux <= {16'd0, h_magic}; end
                        else if (h_ver != 8'd2)       begin err <= E_VERSION; err_aux <= {24'd0, h_ver};   end
                        else if (h_count > 8'd40)     begin err <= E_COUNT;   err_aux <= {24'd0, h_count}; end
                    end
                end else if (k == 11'd1) begin
                    hdr[127:64] <= aw;
                    h_ready <= ~s_last;
                end else if (k <= 11'd161) begin
                    if (k == 11'd2) m0[63:0] <= aw;
                    if (k == 11'd3) m0[127:64] <= aw;
                    mbuf <= {aw, mbuf[255:64]};
                    if (k[1:0] == 2'b01 && nmsg < count && err == 16'd0) begin
                        if (used == D) ovf <= 1'b1;
                        nmsg <= nmsg + 1'b1;
                    end
                    if (mw_now) begin
                        // written on its own beat (through the single write port below)
                        wp <= wp + 1'b1;
                    end
                end
            end

            // b != 0: on a 1-beat frame cand / portdrop are still the previous frame's
            if (s_last && (cand || portdrop) && b != 11'd0) begin : fin
                reg [15:0] e;  reg [31:0] ea;  reg [127:0] h;
                e = err;  ea = err_aux;
                h = (cand && b == 11'd7) ? {aw, hdr[63:0]} : hdr;
`ifdef MUT_REL_NOFCS
                if (1'b0)                                        e = 16'hFFFF;        // mutant: released without the FCS verdict
`else
                if (s_user)                                      e = 16'hFFFF;        // bad frame: silent
`endif
                else if (portdrop)                               begin e = E_PORT; ea = {16'd0, dport}; end
                else if (e == 16'd0 && b < 11'd7)                begin e = E_LENGTH; ea = {16'd0, ulen}; end
                else if (e == 16'd0 && (~ulen_ok || {1'b0, nbytes} < need)) begin e = E_LENGTH; ea = {16'd0, ulen}; end
                else if (e == 16'd0 && (ovf | ovf_now))          e = E_FIFO_FULL;   // incl. a message refused on this beat
                if (e != 16'd0) begin
                    if (cand) wp <= hp;
                    if (e != 16'hFFFF) begin
                        ev_drop <= 1'b1;
                        fe_v <= 1'b1;  fe_code <= e;  fe_aux <= ea;
                        fe_msg <= {m0, h};
                    end
                end else if (h_done || h_wr) begin
`ifdef MUT_REL_NOLAST
                    cp <= wp;                                 // mutant: released without this beat's message
`else
                    cp <= wp + mw_now;                        // released now (header in place, messages written)
`endif
                    ev_dgram <= 1'b1;
                end else begin
                    cm <= 1'b1;                               // header not written yet: the old 2-step commit
                    cm_wp <= wp + mw_now;
                    cm_hdr <= {1'b1, src_mac, sport, src_ip, ts_first, h};
                end
            end
        end

        if (fe_v) begin
            // always pushed: a full log source FIFO refuses it and the logger counts it (LOG_DROPS)
            fe_v <= 1'b0;
            lg_push <= 1'b1;
            lg_rec  <= lrec(K_ERROR, LANE, fe_code, 16'd0, src_ip, sport, fe_aux, fe_msg);
        end
        // the header entry: early (h_wr), or on the old path the cycle after the frame end (cm), with cp
        if (h_wr) h_done <= 1'b1;
        else if (cm) begin cp <= cm_wp;  ev_dgram <= 1'b1; end
        // the buffer's single write port (it must stay one port so the buffer infers block RAM): a message on its
        // beat, the early header entry, or the header on the old commit path; the three are exclusive by design
        if (mem_we) mem[mem_wa[AW-1:0]] <= mem_wd;

        // read side: one output register, first word fall-through. cp moves one cycle after the
        // header write is issued, so the header is in mem before any read can reach it.
        if (rst) begin
            e_valid <= 1'b0;
        end else if ((cp != rp) && (~e_valid || e_pop)) begin
            e_data <= mem[rp[AW-1:0]];
            rp <= rp + 1'b1;
            e_valid <= 1'b1;
        end else if (e_pop) begin
            e_valid <= 1'b0;
        end

        if (s_valid && s_first) synced <= 1'b1;
        if (rst) begin
            synced <= 1'b0;
            in_frame <= 1'b0;  bi <= 11'd0;  cand <= 1'b0;  portdrop <= 1'b0;
            wp <= 0;  cp <= 0;  rp <= 0;  hp <= 0;  cm <= 1'b0;  mwe <= 1'b0;  fe_v <= 1'b0;  h_ready <= 1'b0;  h_done <= 1'b0;
        end
    end
endmodule
`default_nettype wire
