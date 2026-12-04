// k7_trader receive front end (tx_clk): MD datagrams (UDP to LOCAL_IP:9100, magic MD) and OE
// responses (UDP to LOCAL_IP:9200, magic OE), protocol.md "Received market data" and
// "Datagram validation".
//
// Input: the raw RX beat stream after the clock-domain crossing (no backpressure). Every frame
// is looked at; frames that are not UDP to our MAC/IP and port 9100/9200 are ignored here (the
// k7_link responder sees them on its own path).
//
// The UDP payload starts at frame byte 42 (2 mod 8); it is realigned so that aligned word k
// (payload bytes 8k..8k+7) = {beat(6+k)[15:0], beat(5+k)[63:16]}. Words 0-1 are the 16-byte
// header, then 4 words per 32-byte message.
//
// Messages go into a 128-entry buffer, after a reserved slot for the datagram's header entry.
// OE responses (and MD datagrams that can't be speculated: count 0, or a header that already fails)
// are released (committed) only at the frame end once the FCS is good and the datagram is valid (hold
// until FCS); otherwise the write pointer rolls back and one kind 0x30 record says why.
// MD datagrams are SPECULATIVE (SPEC = 1): once the header has arrived and passes every check that the
// header alone decides (MAC, IP, port, magic, version, count 1..40, UDP / IP lengths, no fragment), the
// header entry is written (beat 8) and each message is released the cycle its last word is written, so
// the core works on it while the rest of the frame (and its FCS) still arrives. Each such datagram gets
// a speculation number sq (8 bits, wraps), carried in its header entry as the dependency tag dep =
// {1, sq} that the core copies into the orders it fires (tr_spec, tr_tx). sp_open / sp_close report
// its start and verdict (sp_bad: FCS bad, frame cut short, or buffer overflow) to tr_spec; sp_cur_* say
// how many beats of the current speculative frame are still to come (tr_spec's early-start gate).
// A speculative datagram that fails cannot be taken back: its released messages have reached the core.
// Instead a MARKER is written right after them: a synthetic 1-message MD datagram (flags: gap,
// synthetic; message all-zero), so the core marks every top unknown before anything later; the drop
// is logged as before (0x30 with the reason) plus 0x30 code 0x0121 (rollback). The MD seq state is
// not advanced (the next datagram shows the gap, as for any lost datagram).
// The header entry carries the tag:
//   [127:0] the 16-byte datagram header  [191:128] rx ts (cycle of the frame's first beat)
//   [223:192] peer ip  [239:224] peer port  [255:240] dgram id  [271:256] flags  [272] = 1
//   [281:273] dep (speculative MD: {1, sq}; else 0)
// flags: [0] MD  [3] seq gap before this datagram  [4] epoch change  [5] snapshot  [6] synthetic
// (the rollback marker)  [7] speculative  [15:8] epoch  ([1]/[2] first/last are set later by
// tr_shell). A message entry is the message with [272] = 0 (and [281:273] = 0).
`default_nettype none
module tr_rx #(
    parameter [47:0] LOCAL_MAC = 48'h02_4B_37_00_00_6E,
    parameter [31:0] LOCAL_IP  = {8'd10, 8'd20, 8'd0, 8'd1},
    parameter [15:0] MD_PORT   = 16'd9100,
    parameter [15:0] OE_PORT   = 16'd9200,
    parameter integer AW       = 7,      // buffer 2^AW entries (>= 41 + what the core may lag)
    parameter integer SPEC     = 1,      // 1: MD datagrams are released before their FCS (see above)
    parameter integer OUTREG   = 0       // 1: an output register on the committed entries (one cycle later; as before
                                         //    k7-fcsrel), 0: the head entry straight from the (LUTRAM) buffer
) (
    input  wire         clk, rst,
    input  wire [63:0]  now_cyc, now_ns,
    // RX beats
    input  wire         s_valid,
    input  wire [63:0]  s_data,
    input  wire [7:0]   s_keep,
    input  wire         s_last,
    input  wire         s_user,          // bad frame / FCS, on the last beat
    // committed entries, first word fall-through
    output wire         e_valid,
    output wire [281:0] e_data,
    input  wire         e_pop,
    // datagram id: one is taken in the cycle id_req is high
    output wire         id_req,
    output wire         id_may,          // id_req may be high this cycle (registered terms only; a superset)
    input  wire [15:0]  id_in,
    // error / state log records (kind 0x30 / 0x20): at most one per frame, two for a failed speculative
    // datagram (its drop record, then 0x0121)
    output reg          lg_push = 1'b0,
    output reg  [511:0] lg_rec,
    input  wire         lg_room,         // (unused: a record pushed without room is counted as a drop)
    // counter events, one cycle each
    output reg          ev_md = 1'b0, ev_oe = 1'b0, ev_drop = 1'b0, ev_gap = 1'b0, ev_epoch = 1'b0,
    output reg  [5:0]   ev_nmsg = 6'd0,
    // speculation (tr_spec): a speculative datagram opened (header released) / its verdict
    output reg          sp_open = 1'b0,
    output reg          sp_close = 1'b0,
    output reg          sp_bad = 1'b0,
    output reg  [7:0]   sp_sq = 8'd0,          // of the open / close event
    output wire         sp_cur_v,              // a speculative frame is being received
    output wire [7:0]   sp_cur_sq,
    output wire [10:0]  sp_left                // its beats still to come (by the UDP length)
);
    `include "tr_defs.vh"

    function [7:0] B(input [63:0] w, input integer n); B = w[8*n +: 8]; endfunction

    // ---------------- frame parse ----------------
    reg         in_frame = 1'b0;
    reg  [10:0] bi = 11'd0;              // beat index inside the frame (saturates)
    reg  [63:0] prev = 64'd0;
    reg  [63:0] ts_first = 64'd0;
    reg         mac_ok = 1'b0, type_ok = 1'b0, ihl_ok = 1'b0, frag = 1'b0, udp_ok = 1'b0;
    reg  [31:0] src_ip = 32'd0;
    reg  [15:0] dst_ip_hi = 16'd0;
    reg  [15:0] sport = 16'd0, ulen = 16'd0;
    reg  [15:0] need = 16'd0;                // frame bytes needed: 34 + ulen
    reg  [10:0] lastb = 11'd0;               // index of the frame's last beat, by the UDP length
    reg         ulen_ok = 1'b0;
    reg  [15:0] totlen = 16'd0;
    reg         tl_ok = 1'b0;               // IP total length = 20 + UDP length
    reg         fe_v = 1'b0;                 // error record pending (built the cycle after the frame end)
    reg  [15:0] fe_code = 16'd0;
    reg  [127:0] fe_hdr = 128'd0;
    reg         cand = 1'b0, is_md = 1'b0;   // UDP to us, port 9100 (MD) or 9200 (OE)
    reg         hdr_bad = 1'b0;
    reg  [15:0] err = 16'd0;              // first reason this datagram is dropped
    reg  [127:0] hdr = 128'd0;
    reg  [5:0]  count = 6'd0;
    reg  [5:0]  nmsg = 6'd0;               // messages written
    reg  [255:0] mbuf = 256'd0;
    reg         ovf = 1'b0;
    // speculation state
    reg         spec = 1'b0;                 // this frame is speculative (header entry released)
    reg  [7:0]  sq_ctr = 8'd0, cur_sq = 8'd0;
    reg  [15:0] sp_id = 16'd0;               // the speculative datagram's dgram id (taken at beat 8)
    reg  [1:0]  mk = 2'd0;                   // rollback marker: 1 header entry, 2 message entry
    reg         mk_id = 1'b0;                // the marker takes a dgram id this cycle
    reg         sp_lg = 1'b0;                // the 0x0121 record follows the frame-end record
    reg  [5:0]  sp_nrel = 6'd0;              // messages released before the verdict
    assign sp_cur_v  = spec & in_frame;
    assign sp_cur_sq = cur_sq;
    assign sp_left   = lastb + 11'd1 - bi;

    wire        first = s_valid & ~in_frame;
    wire [10:0] b = first ? 11'd0 : bi;
    wire [63:0] aw = {s_data[15:0], prev[63:16]};
    wire [10:0] k = b - 11'd6;            // aligned word index (valid for b >= 6)
    wire [15:0] magic_want = is_md ? 16'h444D : 16'h454F;

    // header fields as they arrive
    wire [15:0] h_magic = aw[15:0];
    wire [7:0]  h_count = aw[23:16], h_ver = aw[31:24];

    // byte count of the frame at its last beat
    function [3:0] popc(input [7:0] x);
        integer j; begin popc = 0; for (j = 0; j < 8; j = j + 1) popc = popc + x[j]; end
    endfunction
    wire [14:0] nbytes = {b, 3'b000} + popc(s_keep);

    // ---------------- buffer ----------------
    localparam integer D = 1 << AW;
    reg [281:0] mem [0:D-1];
    reg [AW:0]  wp = 0, cp = 0, rp = 0, hp = 0;
    reg         ro_v = 1'b0;
    reg [281:0] ro_d = 282'd0;
    assign e_valid = OUTREG != 0 ? ro_v : (cp != rp);
    assign e_data  = OUTREG != 0 ? ro_d : mem[rp[AW-1:0]];
    reg         mwe = 1'b0, mw_rel = 1'b0;   // mw_rel: release the entry as it is written (speculative)
    reg [AW:0]  mwa = 0;
    reg [281:0] mwd;
    wire [AW:0] used = wp - rp;
    // full: a speculative frame keeps 2 entries for its rollback marker
    wire        full = spec ? (used >= D - 2) : (used == D);
    // a message's last word is written this cycle
    wire        mw_try = s_valid & cand & (b >= 11'd8) & (k <= 11'd161) & (k[1:0] == 2'b01) &
                         (nmsg < count) & (err == 16'd0);
    wire        mw_now = mw_try & ~full & ~ovf;
    // overflow as of this beat: a message that ends on the frame's last beat and finds the buffer full must
    // fail the datagram too (ovf is registered, one cycle too late for that verdict; also on main c29443f)
    wire        ovf_now = ovf | (mw_try & full);

    // commit stage (cycle after the last beat)
    reg         cm = 1'b0, cm2 = 1'b0;
    reg [AW:0]  cm2_wp = 0;
    reg         cm_md = 1'b0, cm_spec = 1'b0;
    reg [AW:0]  cm_wp = 0;
    reg [127:0] cm_hdr;
    // the commit's log record, one cycle later (see the commit below)
    localparam [2:0] LQ_NONE = 3'd0, LQ_OE_DUP = 3'd1, LQ_OE_GAP = 3'd2, LQ_OE_RESTART = 3'd3,
                     LQ_MD_EPOCH = 3'd4, LQ_MD_GAP = 3'd5;
    reg [2:0]   lq_kind = 3'd0;
    reg [31:0]  lq_seq = 0, lq_oexp = 0, lq_odiff = 0, lq_cexp = 0, lq_cdiff = 0;
    reg [7:0]   lq_curep = 0, lq_cep = 0;
    reg [15:0]  lq_id = 0;
    reg [127:0] lq_hdr = 0;
    reg [63:0]  cm_ts;
    reg [31:0]  cm_ip;
    reg [15:0]  cm_port;
    reg [5:0]   cm_n;

    // MD sequence tracking
    reg         have_ep = 1'b0;
    reg [7:0]   cur_ep = 8'd0;
    reg [31:0]  exp_seq = 32'd1;
    wire [31:0] c_seq   = cm_hdr[63:32];
    wire [7:0]  c_ep    = cm_hdr[71:64];
    wire        c_snap  = cm_hdr[72];
    wire        c_ech   = ~have_ep | (c_ep != cur_ep);
    wire [31:0] c_exp   = c_ech ? 32'd1 : exp_seq;
    wire        c_gap   = c_seq != c_exp;
    // the same MD checks on the header as it arrives (speculative release at beat 8): the seq state only
    // changes at commits, and the previous frame's commit is done long before this frame's beat 8
    wire [31:0] h_seq   = hdr[63:32];
    wire [7:0]  h_ep    = hdr[71:64];
    wire        h_snap  = hdr[72];
    wire        h_ech   = ~have_ep | (h_ep != cur_ep);
    wire        h_gap   = h_seq != (h_ech ? 32'd1 : exp_seq);
    wire        spec_go = (SPEC != 0) & s_valid & (b == 11'd8) & ~s_last & cand & is_md & (err == 16'd0) &
                          ulen_ok & tl_ok & (count != 6'd0) & ~ovf &
                          (used <= D - 2);   // room for the rollback marker (else the frame is held as before)
    // OE response seq (per session: the trader has one); the exchange epoch resets it
    reg         have_oe = 1'b0;
    reg [7:0]   oe_ep = 8'd0;
    reg [31:0]  oe_exp = 32'd1;
    wire        o_ech   = ~have_oe | (c_ep != oe_ep);
    wire [31:0] o_exp   = o_ech ? 32'd1 : oe_exp;
    wire [31:0] o_diff  = c_seq - o_exp;
    // behind by 1..1024: duplicate / replay, dropped; further behind: the exchange restarted on
    // the same epoch value, resync and deliver; ahead: gap, delivered
    // seq 1 while behind: a duplicate if its ts48 equals that of the session's last seq-1
    // datagram, else a restart (also within the first 1024 messages)
    reg  [47:0] oe_ts1 = 48'd0;
    wire        o_s1    = c_seq == 32'd1;
    wire        o_s1dup = o_s1 & (cm_hdr[127:80] == oe_ts1);
    wire        o_dup   = ~cm_md & o_diff[31] & (o_s1 ? o_s1dup : (o_diff >= 32'hFFFF_FC00));
    wire        o_rst   = ~cm_md & o_diff[31] & ~o_dup;
    wire        o_gap   = ~cm_md & ~o_diff[31] & (o_diff != 32'd0);

    // The buffer's single write port (it must stay one port so the buffer infers RAM): a message on its own beat
    // (mw_now), the held datagram's header entry at its commit (cm_hw), or the registered path (mwe: the speculative
    // header at beat 8, rollback markers). The three are exclusive by design (checked below in sim).
    wire         cm_hw  = cm & ~cm_spec & ~o_dup;
    wire         mem_we = mw_now | cm_hw | mwe;
    wire [AW:0]  mem_wa = mw_now ? wp : cm_hw ? hp : mwa;
    wire [281:0] mem_wd = mw_now ? {9'd0, 1'b0, 16'd0, aw, mbuf[255:64]}
                        : cm_hw ? {9'd0, 1'b1, cm_md ? {cm_ep_flags(c_ep, c_snap, c_gap, c_ech)} : 16'd0,
                                   id_in, cm_port, cm_ip, cm_ts, cm_hdr}
                        : mwd;
    // synthesis translate_off
    always @(posedge clk) if ((mw_now + cm_hw + mwe) > 1)
        $display("ERROR: tr_rx: two buffer writes in one cycle (msg %b hdr %b reg %b) at %0t", mw_now, cm_hw, mwe, $time);
    // synthesis translate_on

    always @(posedge clk) begin
        mwe <= 1'b0;  mw_rel <= 1'b0;  lg_push <= 1'b0;  cm2 <= 1'b0;
        sp_open <= 1'b0;  sp_close <= 1'b0;  mk_id <= 1'b0;  sp_lg <= 1'b0;
        ev_md <= 1'b0;  ev_oe <= 1'b0;  ev_drop <= 1'b0;  ev_gap <= 1'b0;  ev_epoch <= 1'b0;
        ev_nmsg <= 6'd0;
        cm <= 1'b0;
        if (s_valid) prev <= s_data;

        if (s_valid) begin
            in_frame <= ~s_last;
            bi <= s_last ? 11'd0 : (&b ? b : b + 1'b1);
            case (b)
                11'd0: begin
                    ts_first <= now_cyc;
                    mac_ok <= {B(s_data,0),B(s_data,1),B(s_data,2),B(s_data,3),B(s_data,4),B(s_data,5)} == LOCAL_MAC;
                    cand <= 1'b0;  hdr_bad <= 1'b0;  err <= 16'd0;  nmsg <= 6'd0;  ovf <= 1'b0;  count <= 6'd0;
                    spec <= 1'b0;
                end
                11'd1: begin
                    type_ok <= {B(s_data,4), B(s_data,5)} == 16'h0800;
                    ihl_ok  <= B(s_data,6) == 8'h45;
                end
                11'd2: begin
                    totlen <= {B(s_data,0), B(s_data,1)};
                    frag   <= ({B(s_data,4), B(s_data,5)} & 16'h3FFF) != 16'd0;
                    udp_ok <= B(s_data,7) == 8'd17;
                end
                11'd3: begin
                    src_ip    <= {B(s_data,2), B(s_data,3), B(s_data,4), B(s_data,5)};
                    dst_ip_hi <= {B(s_data,6), B(s_data,7)};
                end
                11'd4: begin
                    sport <= {B(s_data,2), B(s_data,3)};
                    ulen  <= {B(s_data,6), B(s_data,7)};
                    if (mac_ok & type_ok & ihl_ok & udp_ok &
                        {dst_ip_hi, B(s_data,0), B(s_data,1)} == LOCAL_IP &&
                        ({B(s_data,4), B(s_data,5)} == MD_PORT || {B(s_data,4), B(s_data,5)} == OE_PORT)) begin
                        if (s_last) begin
                            // a frame to us cut at 5 beats (33-40 bytes): rejected here, no header slot
                            // reserved (the frame-end code below only sees cand from the next cycle on, so
                            // a slot reserved now would never be rolled back and would reach the core)
                            ev_drop <= 1'b1;
                            fe_v <= 1'b1;  fe_code <= s_user ? E_BAD_FCS : E_LENGTH;  fe_hdr <= 128'd0;
                        end else begin
                            cand  <= 1'b1;
                            is_md <= {B(s_data,4), B(s_data,5)} == MD_PORT;
                            if (frag) err <= E_IP_HDR;
                            // reserve the header slot
                            hp <= wp;
                            if (used == D) ovf <= 1'b1; else wp <= wp + 1'b1;
                        end
                    end
                end
                11'd5: begin
                    need <= 16'd34 + ulen;  tl_ok <= totlen == ulen + 16'd20;
                    lastb <= ((ulen + 16'd41) >> 3) - 1'b1;   // ceil((34 + ulen) / 8) - 1
                end
                default: ;
            endcase

            // aligned words
            if (cand && b >= 11'd6) begin
                if (k == 11'd0) begin
                    hdr[63:0] <= aw;
                    count <= h_count[5:0];
                    ulen_ok <= ulen == 16'd24 + {h_count[5:0], 5'd0};
                    if (err == 16'd0) begin
                        if (h_magic != magic_want)  err <= E_MAGIC;
                        else if (h_ver != 8'd2)      err <= E_VERSION;
                        else if (h_count > 8'd40)    err <= E_COUNT;
                    end
                end else if (k == 11'd1) begin
                    hdr[127:64] <= aw;
                end else if (k <= 11'd161) begin       // 40 messages
                    mbuf <= {aw, mbuf[255:64]};
                    if (k[1:0] == 2'b01 && nmsg < count && err == 16'd0) begin   // k = 5, 9, ... : last word
                        if (full) ovf <= 1'b1;
                        nmsg <= nmsg + 1'b1;
                    end
                    if (mw_now) begin
                        // written on its own beat (k7-fcsrel: no write register); a speculative one is released now
                        // (written through the single write port below)
                        if (spec) cp <= wp + 1'b1;
                        wp <= wp + 1'b1;
                    end
                end
            end

            // speculative MD datagram: the header entry goes into its slot now and is released
            if (spec_go) begin
                spec <= 1'b1;  cur_sq <= sq_ctr;  sq_ctr <= sq_ctr + 1'b1;  sp_id <= id_in;
                sp_open <= 1'b1;  sp_sq <= sq_ctr;  sp_nrel <= 6'd0;
                mwe <= 1'b1;  mwa <= hp;  mw_rel <= 1'b1;
                mwd <= {1'b1, sq_ctr, 1'b1, {h_ep, 1'b1, 1'b0, h_snap, h_ech, h_gap, 2'b00, 1'b1},
                        id_in, sport, src_ip, ts_first, hdr};
            end
            if (spec & mw_now) sp_nrel <= sp_nrel + 1'b1;

            // frame end: commit or roll back. cand is this frame's only from beat 5 on: on a 1-beat frame
            // it still belongs to the previous datagram (cleared at beat 0, registered), which rolled wp back
            // to that datagram's header slot (the next datagram lost, or delivered without its header)
            if (s_last && cand && b != 11'd0) begin : fin
                reg [15:0] e;
                e = err;
`ifdef MUT_REL_NOFCS
                if (1'b0)                                             e = E_BAD_FCS;   // mutant: no FCS verdict
`else
                if (s_user)                                           e = E_BAD_FCS;
`endif
                else if (e == 16'd0 && b < 11'd7)                     e = E_LENGTH;   // header incomplete
                else if (e == 16'd0 && (~ulen_ok || ~tl_ok || {1'b0, nbytes} < need)) e = E_LENGTH;
                else if (e == 16'd0 && ovf_now)                       e = E_RX_OVF;
                spec <= 1'b0;
                if (spec) begin
                    sp_close <= 1'b1;  sp_bad <= e != 16'd0;  sp_sq <= cur_sq;
                end
                if (e != 16'd0 && spec) begin
                    // released messages can't be taken back: the rollback marker follows them
                    mk <= 2'd1;
                    ev_drop <= 1'b1;
                    fe_v <= 1'b1;  fe_code <= e;  sp_lg <= 1'b0;
                    fe_hdr <= (b >= 11'd8) ? hdr : (b == 11'd7) ? {aw, hdr[63:0]} : (b == 11'd6) ? {64'd0, aw} : 128'd0;
                end else if (e != 16'd0) begin
                    wp <= hp;
                    ev_drop <= 1'b1;
                    fe_v <= 1'b1;  fe_code <= e;
                    // the header bytes this frame carried (word k on beat 6 + k), zeros for the rest:
                    // hdr still holds the previous datagram's header before beat 6 / 7
                    fe_hdr <= (b >= 11'd8) ? hdr : (b == 11'd7) ? {aw, hdr[63:0]} : (b == 11'd6) ? {64'd0, aw} : 128'd0;
                end else begin
                    cm <= 1'b1;  cm_md <= is_md;  cm_spec <= spec;
                    cm_wp <= wp + mw_now;
                    cm_hdr <= (b == 11'd7) ? {aw, hdr[63:0]} : hdr;
                    cm_ts <= ts_first;  cm_ip <= src_ip;  cm_port <= sport;
                    cm_n <= count;
                end
            end
        end

        if (fe_v) begin
            fe_v <= 1'b0;
            begin
                lg_push <= 1'b1;
                lg_rec  <= lrec(now_ns, K_ERROR, fe_code, 16'd0, src_ip, sport, {16'd0, ulen}, {128'd0, fe_hdr});
            end
            sp_lg <= mk != 2'd0 || mk_id;      // a speculative datagram: its rollback record next
        end
        if (sp_lg) begin
            // 0x30 code 0x0121: a speculative MD datagram failed after its first messages reached the core;
            // aux = {reason code, messages released}, msg = its header as received
            lg_push <= 1'b1;
            lg_rec  <= lrec(now_ns, K_ERROR, E_SPEC_ROLLBACK, 16'd0, src_ip, sport, {fe_code, 10'd0, sp_nrel},
                            {128'd0, fe_hdr});
        end
        // rollback marker: header entry (a synthetic 1-message MD datagram: gap, synthetic), then the
        // all-zero message, each released as written
        if (mk == 2'd1) begin
            mk <= 2'd2;  mk_id <= 1'b1;
            mwe <= 1'b1;  mwa <= wp;  mw_rel <= 1'b1;  wp <= wp + 1'b1;
            mwd <= {9'd0, 1'b1, {cur_ep, 1'b0, 1'b1, 1'b0, 1'b0, 1'b1, 2'b00, 1'b1}, id_in, 16'd0, 32'd0, ts_first,
                    {now_ns[47:0], 8'd0, cur_ep, 32'd0, 8'd2, 8'd1, 16'h444D}};
        end else if (mk == 2'd2) begin
            mk <= 2'd0;
            mwe <= 1'b1;  mwa <= wp;  mw_rel <= 1'b1;  wp <= wp + 1'b1;
            mwd <= 282'd0;
        end
        // commit: header entry into its reserved slot, then release
        // The commit's log record (dup / OE gap / restart / MD epoch / MD gap) is built one cycle after
        // the commit from registered operands (lq_*): only the 3-bit kind depends on the seq checks in
        // the commit cycle, not the 512-bit record (cm_hdr -> o_diff / o_dup -> lg_rec was a 17-level
        // path). The commit itself (drop, header write, seq state) is unchanged, so t2t is too; the
        // record reaches tr_log one cycle later (its ts is stamped there). The lq case below must never
        // share a cycle with the fe_v record (the later block would win and the fe record be lost): it
        // can't, since lq follows a commit and fe_v a rejected frame end, and frame ends are always
        // more than one cycle apart: a frame that logs a frame-end record is a candidate, i.e. at least 5
        // beats long (a 1-beat frame is never one, a 5-beat one ends on its 5th beat), so it ends at least 5
        // cycles after the previous frame's end.
        lq_kind <= LQ_NONE;
        if (cm) begin
            lq_seq <= c_seq;  lq_oexp <= o_exp;  lq_odiff <= o_diff;  lq_cexp <= c_exp;  lq_cdiff <= c_seq - c_exp;
            lq_curep <= cur_ep;  lq_cep <= c_ep;  lq_id <= cm_spec ? sp_id : id_in;  lq_hdr <= cm_hdr;
        end
        if (cm & cm_spec) begin
            // a good speculative datagram: its entries are out already; only the seq state and records
            ev_md <= 1'b1;  ev_nmsg <= cm_n;
            have_ep <= 1'b1;  cur_ep <= c_ep;
            exp_seq <= c_snap ? c_seq : c_seq + cm_n;
            ev_gap <= c_gap;  ev_epoch <= c_ech;
            if (c_gap || c_ech) lq_kind <= c_ech ? LQ_MD_EPOCH : LQ_MD_GAP;
        end else if (cm & o_dup) begin
            wp <= hp;  ev_drop <= 1'b1;
            lq_kind <= LQ_OE_DUP;
        end else if (cm) begin
            if (~cm_md) begin
                have_oe <= 1'b1;  oe_ep <= c_ep;  oe_exp <= c_seq + cm_n;
                if (o_s1) oe_ts1 <= cm_hdr[127:80];
                if (o_gap | o_rst) lq_kind <= o_rst ? LQ_OE_RESTART : LQ_OE_GAP;
            end
            // the header entry into its reserved slot and the release in the same cycle (k7-fcsrel: the messages
            // are in memory already, written on their beats; before, the header went through the write register
            // and cp moved one cycle later)
            // (header entry: through the single write port, cm_hw)
`ifdef MUT_REL_NOLAST
            cp <= cm_wp - 1'b1;                  // mutant: released without the last message
`else
            cp <= cm_wp;
`endif
            ev_md <= cm_md;  ev_oe <= ~cm_md;  ev_nmsg <= cm_n;
            if (cm_md) begin
                have_ep <= 1'b1;  cur_ep <= c_ep;
                exp_seq <= c_snap ? c_seq : c_seq + cm_n;
                ev_gap <= c_gap;  ev_epoch <= c_ech;
                if (c_gap || c_ech) lq_kind <= c_ech ? LQ_MD_EPOCH : LQ_MD_GAP;
            end
        end

        case (lq_kind)
            LQ_OE_DUP: begin
                lg_push <= 1'b1;
                lg_rec  <= lrec(now_ns, K_ERROR, E_OE_DUP, 16'd0, lq_seq, lq_oexp[15:0], lq_oexp, {128'd0, lq_hdr});
            end
            LQ_OE_GAP, LQ_OE_RESTART: begin
                lg_push <= 1'b1;
                lg_rec  <= lrec(now_ns, K_ERROR, lq_kind == LQ_OE_RESTART ? E_OE_RESTART : E_OE_GAP, lq_id, lq_seq,
                                lq_oexp[15:0], lq_kind == LQ_OE_RESTART ? lq_oexp : lq_odiff, {128'd0, lq_hdr});
            end
            LQ_MD_EPOCH: begin
                lg_push <= 1'b1;
                lg_rec  <= lrec(now_ns, K_STATE, S_EPOCH, lq_id, {24'd0, lq_curep}, 16'd0, {24'd0, lq_cep}, {128'd0, lq_hdr});
            end
            LQ_MD_GAP: begin
                lg_push <= 1'b1;
                lg_rec  <= lrec(now_ns, K_ERROR, E_SEQ_GAP, lq_id, lq_seq, lq_cexp[15:0], lq_cdiff, {128'd0, lq_hdr});
            end
            default: ;
        endcase

        if (mwe & mw_rel) cp <= mwa + 1'b1;   // speculative entries: released as written
        if (mem_we) mem[mem_wa[AW-1:0]] <= mem_wd;

        // read side (first word fall-through): OUTREG = 1 through one output register, else the head entry is read
        // straight from the buffer (e_valid = cp != rp) and popped by e_pop
        if (OUTREG != 0) begin
            if (rst) begin
                ro_v <= 1'b0;
            end else if ((cp != rp) && (~ro_v || e_pop)) begin
                ro_d <= mem[rp[AW-1:0]];
                rp <= rp + 1'b1;
                ro_v <= 1'b1;
            end else if (e_pop) begin
                ro_v <= 1'b0;
            end
        end else if (e_pop && cp != rp) begin
            rp <= rp + 1'b1;
        end

        if (rst) begin
            in_frame <= 1'b0;  bi <= 11'd0;  cand <= 1'b0;
            wp <= 0;  cp <= 0;  rp <= 0;  hp <= 0;  cm <= 1'b0;  cm2 <= 1'b0;  mwe <= 1'b0;  mw_rel <= 1'b0;
            spec <= 1'b0;  mk <= 2'd0;  sp_open <= 1'b0;  sp_close <= 1'b0;
            have_ep <= 1'b0;  exp_seq <= 32'd1;  have_oe <= 1'b0;  oe_exp <= 32'd1;  lq_kind <= LQ_NONE;
        end
    end

    // a dgram id for: a held datagram's commit, a speculative header (beat 8), a rollback marker
    assign id_req = (cm & ~cm_spec & ~o_dup) | spec_go | (mk == 2'd1);
    assign id_may = cm | (mk == 2'd1) | (s_valid & (b == 11'd8));

    function [15:0] cm_ep_flags(input [7:0] ep, input snap, input gap, input ech);
        cm_ep_flags = {ep, 2'b00, snap, ech, gap, 2'b00, 1'b1};
    endfunction
endmodule
`default_nettype wire
