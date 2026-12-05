`timescale 1ns / 1ps
// ku5p_exchange back end (core clock): OE response datagrams and MD datagrams, built as Ethernet
// frames and handed to the lanes' TX paths (whole frames, OE before MD).
//
// Input words come from the engine-boundary tap (ex_tap), which also decides the datagram
// boundaries (bo_dg / bm_dg: [16] = first word of an output datagram, [15:0] its log id):
//   OE  [255:0] msg [259:256] session [260] last [261] epoch [277:262] engine dgram_id
//   MD  [255:0] msg [256] last [257] snapshot [258] epoch
// A datagram is complete at `last`, at 40 messages, or when the next word starts a new one; each
// path has two buffers (one filling, one waiting / being sent).
// Epoch beats (epoch = 1): OE - once the OE datagrams before it are sent, every session's OE seq
// restarts at 1, the OE epoch +1, and clr_done tells the merge to empty the session table (all
// 'C' 'K' of the CLEAR have been routed by then); MD - MD seq restarts at 1, MD epoch +1.
//
// Frames: IPv4 (IHL 5, DF, TTL 64, header checksum), UDP checksum 0, then the 16-byte header
// (magic, count, version 2, seq, epoch, flags, ts48 = ns when the frame starts) and the messages
// (from frame byte 58, 2 mod 8). OE: lane_ip:9000 -> the session's ip/port/MAC on the session's
// lane, seq = the session's number of its first message. MD: one copy per destination l = 0..3
// (md_dst enable and a nonzero MAC), lane l's ip:9100 -> md_dst; seq = the MD number of the first
// message, or for a SNAPSHOT datagram (flags bit 0) the next number, not consumed.
// TX time = the cycle the frame's first beat is handed on (to the lane's TX FIFO).
// Two beats per cycle (ku5p-symtx, doc/symeng.md): word 0 (beats 0-1), one cycle without a word (the IPv4 header
// checksum, in beat 3, keeps its 2-cycle pipeline), then beats 2-3, 4-5, ... one word per cycle; the lane's TX FIFO
// is 128 bits wide and ex_txw hands the beats on one by one. Beat 2 reaches the FIFO in the same cycle as with one
// beat per cycle, so ex_txgate starts a single frame as before; a 1-message OE frame takes 9 cycles (was 15).
// One output header record (kind 0x05 code 2) per frame, after it: dgram id from the tap (MD
// copies share it), peer = destination, aux = OE: cycles from the RX first beat of the input
// that caused the first message to this frame's first beat; MD: 0.
`default_nettype none
module ex_tx (
    input  wire         clk, rst,
    input  wire [63:0]  now_cyc,
    input  wire [63:0]  now_ns,
    input  wire         bo_valid,
    input  wire [277:0] bo_data,
    input  wire [16:0]  bo_dg,
    input  wire         bo_close,         // ex_tap: the open OE datagram ends now (no OE word this cycle)
    output wire         bo_ready,
    input  wire         bm_valid,
    input  wire [258:0] bm_data,
    input  wire [16:0]  bm_dg,
    output wire         bm_ready,
    output wire [3:0]   s_idx,
    input  wire [97:0]  s_addr,          // [97:96] lane [95:64] ip [63:48] port [47:0] mac
    output reg          clr_done = 1'b0,
    output wire [7:0]   t_idx,
    input  wire [63:0]  t_cyc,
    input  wire [4*80-1:0] lane_addr,    // per lane {MAC[47:0], IP[31:0]} (our own), quasi-static
    input  wire [4*97-1:0] md_dst,       // per lane {enable, MAC[47:0], IP[31:0], port[15:0]}
    output reg  [3:0]   tx_valid = 4'd0,
    output reg  [127:0] tx_data = 128'd0,      // two beats per word (ku5p-symtx): [63:0] first, [127:64] second
    output reg  [15:0]  tx_keep = 16'd0,       // upper 8 bits 0 only on a frame's last word with an odd beat count
    output reg          tx_last = 1'b0,
    input  wire [3:0]   tx_ready,
    output reg          lg_push = 1'b0,
    output reg  [511:0] lg_rec = 512'd0,
    output reg  [7:0]   oe_epoch = 8'd1,
    output reg  [7:0]   md_epoch = 8'd1,
    output reg  [31:0]  md_seq = 32'd1,  // next MD sequence number (MD_SEQ)
    output reg  [3:0]   ev_lane_tx = 4'd0,
    output reg          ev_dgram_out = 1'b0
);
    `include "ex_defs.vh"

    // ================= assembly =================
    // Bits of a message's first 64-bit word that are constant 0 in every OE / MD message (protocol.md: type letters
    // 0x41-0x5A have bits 4-5 / 1, 5 clear where noted, padding bytes): stored as 0 so synthesis can prune them from
    // the FF banks (review-am: at NENG = 2 they were no longer pruned, ~3.5k FF + 3.7k LUT). OE word 0: type bits 4-5,
    // byte 3. MD word 0: bits 1 and 5, bytes 2-3 and 6-7.
    localparam [63:0] OB0_MASK = ~64'h00000000_FF000030;
    localparam [63:0] MB0_MASK = ~64'hFFFF0000_FFFF0022;
    // (protocol.md "Message layout constraints" relies on this; simulation flags any word that has a masked bit set,
    // which would otherwise be corrupted on the wire without a trace)
`ifndef SYNTHESIS
    always @(posedge clk) begin
        if (!rst && bo_valid && bo_ready && !bo_data[261] && |(bo_data[63:0] & ~OB0_MASK))
            $display("ERROR ex_tx: OE word 0 '%c' has bits %h set that ex_tx stores as 0 (protocol.md: message layout constraints)",
                     bo_data[7:0], bo_data[63:0] & ~OB0_MASK);
        if (!rst && bm_valid && bm_ready && !bm_data[258] && |(bm_data[63:0] & ~MB0_MASK))
            $display("ERROR ex_tx: MD word 0 '%c' has bits %h set that ex_tx stores as 0 (protocol.md: message layout constraints)",
                     bm_data[7:0], bm_data[63:0] & ~MB0_MASK);
    end
`endif
    // message m of buffer b, 64-bit word j: bank j, address 40b + m
    reg [63:0] ob [0:3][0:79];
    reg [63:0] mb [0:3][0:79];
    reg        o_wb = 1'b0, o_open = 1'b0;  reg [5:0] o_n = 6'd0;
    reg [3:0]  o_sess = 4'd0;  reg [15:0] o_id = 16'd0;  reg [8:0] o_eid = 9'd0;   // [8] caused by CTRL
    reg [1:0]  o_full = 2'b00;
    reg [5:0]  o_cnt [0:1];  reg [3:0] o_ss [0:1];  reg [15:0] o_did [0:1];  reg [8:0] o_e [0:1];
    reg        m_wb = 1'b0, m_open = 1'b0, m_snap = 1'b0;  reg [5:0] m_n = 6'd0;  reg [15:0] m_id = 16'd0;
    reg [1:0]  m_full = 2'b00;
    reg [5:0]  m_cnt [0:1];  reg m_sn [0:1];  reg [15:0] m_did [0:1];  reg [31:0] m_sq [0:1];  reg [7:0] m_ep [0:1];
    reg [31:0] md_next = 32'd1;           // MD number of the next sequenced message (assembly side)
    reg        o_ep = 1'b0, m_ep_p = 1'b0; // an epoch beat waits for the datagrams before it
    wire       f_done_o, f_done_m;  wire f_buf;
    reg        oe_ep_ack = 1'b0;      // the emitter applied an OE epoch beat

    // Which full buffer is older, kept at the same clock edge as the full flags (o_first / m_first,
    // meaningful when both are full). A datagram closes when its last word arrives (`last` / 40
    // messages: the target buffer) or when the next datagram's first word or an epoch beat arrives
    // while it is open (the open buffer); both can close in the same cycle, the open one first.
    // (Was: o_old / m_old, derived a cycle later from the full flags' rising edges. In the cycle
    // both buffers first became full it was stale, and for two closes in one cycle it named the
    // wrong one, so the emitter could send the newer datagram first: R3, e8c3925, MD seq 159512
    // before 159510 on both lanes; tb_txorder.)
    reg        o_first = 1'b0, m_first = 1'b0;
    // target buffer of a word: a new datagram while one is open goes to the other buffer
    wire o_tb = (bo_dg[16] & o_open) ? ~o_wb : o_wb;
    wire m_tb = (bm_dg[16] & m_open) ? ~m_wb : m_wb;
    assign bo_ready = ~o_ep & (bo_data[261] ? 1'b1 : ~o_full[o_tb]);
    assign bm_ready = ~m_ep_p & (bm_data[258] ? 1'b1 : ~m_full[m_tb]);

    always @(posedge clk) begin
        // ---- OE word ----
        if (bo_valid && bo_ready) begin
            if (bo_data[261]) begin
                if (o_open) begin
                    o_full[o_wb] <= 1'b1;  o_cnt[o_wb] <= o_n;  o_ss[o_wb] <= o_sess;
                    o_did[o_wb] <= o_id;   o_e[o_wb] <= o_eid;  o_wb <= ~o_wb;
                end
                o_open <= 1'b0;  o_n <= 6'd0;  o_ep <= 1'b1;
            end else begin : ow
                reg [5:0] n;  reg [3:0] ss;  reg [15:0] id;  reg [8:0] eid;
                n = o_n;  ss = o_sess;  id = o_id;  eid = o_eid;
                if (bo_dg[16]) begin
                    if (o_open) begin
                        o_full[o_wb] <= 1'b1;  o_cnt[o_wb] <= o_n;  o_ss[o_wb] <= o_sess;
                        o_did[o_wb] <= o_id;   o_e[o_wb] <= o_eid;
                    end
                    n = 6'd0;  ss = bo_data[259:256];  id = bo_dg[15:0];
                    eid = {bo_data[277:262] == 16'd0, bo_data[269:262]};   // engine dgram_id 0 = a CTRL input
                end
                ob[0][(o_tb ? 40 : 0) + n] <= bo_data[63:0] & OB0_MASK;
                ob[1][(o_tb ? 40 : 0) + n] <= bo_data[127:64];
                ob[2][(o_tb ? 40 : 0) + n] <= bo_data[191:128];
                ob[3][(o_tb ? 40 : 0) + n] <= bo_data[255:192];
                o_sess <= ss;  o_id <= id;  o_eid <= eid;
                if (bo_data[260] || n == 6'd39) begin
                    o_full[o_tb] <= 1'b1;  o_cnt[o_tb] <= n + 1'b1;  o_ss[o_tb] <= ss;
                    o_did[o_tb] <= id;     o_e[o_tb] <= eid;
                    o_wb <= ~o_tb;  o_open <= 1'b0;  o_n <= 6'd0;
                end else begin
                    o_wb <= o_tb;  o_open <= 1'b1;  o_n <= n + 1'b1;
                end
            end
        end
        // the tap closes an open OE datagram in a cycle without an OE word (never together with one)
        if (bo_close && o_open && !(bo_valid && bo_ready)) begin
            o_full[o_wb] <= 1'b1;  o_cnt[o_wb] <= o_n;  o_ss[o_wb] <= o_sess;
            o_did[o_wb] <= o_id;   o_e[o_wb] <= o_eid;  o_wb <= ~o_wb;
            o_open <= 1'b0;  o_n <= 6'd0;
        end
        // ---- MD word ----
        if (bm_valid && bm_ready) begin
            if (bm_data[258]) begin
                if (m_open) begin
                    m_full[m_wb] <= 1'b1;  m_cnt[m_wb] <= m_n;  m_sn[m_wb] <= m_snap;  m_did[m_wb] <= m_id;
                    m_sq[m_wb] <= md_next;  m_ep[m_wb] <= md_epoch;  m_wb <= ~m_wb;
                    if (!m_snap) md_next <= md_next + m_n;
                end
                m_open <= 1'b0;  m_n <= 6'd0;  m_ep_p <= 1'b1;
            end else begin : mw
                reg [5:0] n;  reg sn;  reg [15:0] id;  reg [31:0] nx;
                n = m_n;  sn = m_snap;  id = m_id;  nx = md_next;
                if (bm_dg[16]) begin
                    if (m_open) begin
                        m_full[m_wb] <= 1'b1;  m_cnt[m_wb] <= m_n;  m_sn[m_wb] <= m_snap;  m_did[m_wb] <= m_id;
                        m_sq[m_wb] <= md_next;  m_ep[m_wb] <= md_epoch;
                        if (!m_snap) nx = md_next + m_n;
                    end
                    n = 6'd0;  sn = bm_data[257];  id = bm_dg[15:0];
                end
                mb[0][(m_tb ? 40 : 0) + n] <= bm_data[63:0] & MB0_MASK;
                mb[1][(m_tb ? 40 : 0) + n] <= bm_data[127:64];
                mb[2][(m_tb ? 40 : 0) + n] <= bm_data[191:128];
                mb[3][(m_tb ? 40 : 0) + n] <= bm_data[255:192];
                m_snap <= sn;  m_id <= id;
                if (bm_data[256] || n == 6'd39) begin
                    m_full[m_tb] <= 1'b1;  m_cnt[m_tb] <= n + 1'b1;  m_sn[m_tb] <= sn;  m_did[m_tb] <= id;
                    m_sq[m_tb] <= nx;  m_ep[m_tb] <= md_epoch;
                    md_next <= sn ? nx : nx + n + 1'b1;
                    m_wb <= ~m_tb;  m_open <= 1'b0;  m_n <= 6'd0;
                end else begin
                    md_next <= nx;
                    m_wb <= m_tb;  m_open <= 1'b1;  m_n <= n + 1'b1;
                end
            end
        end
        // ---- which full buffer is older (see o_first / m_first) ----
        begin : ord
            reg c_old, c_new;  reg [5:0] nn;
            nn    = bo_dg[16] ? 6'd0 : o_n;
            c_old = o_open & ((bo_valid & bo_ready & (bo_data[261] | bo_dg[16])) | (bo_close & ~(bo_valid & bo_ready)));
            c_new = bo_valid & bo_ready & ~bo_data[261] & (bo_data[260] | nn == 6'd39);
            if (c_old & c_new) o_first <= o_wb;
            else if (c_old) o_first <= (o_full[~o_wb] & ~(f_done_o & f_buf == ~o_wb)) ? ~o_wb : o_wb;
            else if (c_new) o_first <= (o_full[~o_tb] & ~(f_done_o & f_buf == ~o_tb)) ? ~o_tb : o_tb;
            nn    = bm_dg[16] ? 6'd0 : m_n;
            c_old = bm_valid & bm_ready & m_open & (bm_data[258] | bm_dg[16]);
            c_new = bm_valid & bm_ready & ~bm_data[258] & (bm_data[256] | nn == 6'd39);
            if (c_old & c_new) m_first <= m_wb;
            else if (c_old) m_first <= (m_full[~m_wb] & ~(f_done_m & f_buf == ~m_wb)) ? ~m_wb : m_wb;
            else if (c_new) m_first <= (m_full[~m_tb] & ~(f_done_m & f_buf == ~m_tb)) ? ~m_tb : m_tb;
        end
        // ---- send side releases ----
        if (f_done_o) o_full[f_buf] <= 1'b0;
        if (f_done_m) begin
            m_full[f_buf] <= 1'b0;
            if (!m_sn[f_buf]) md_seq <= m_sq[f_buf] + m_cnt[f_buf];
        end
        // ---- MD epoch: after the datagrams before it ----
        if (m_ep_p && m_full == 2'b00 && !f_done_m) begin
            m_ep_p <= 1'b0;
            md_epoch <= (md_epoch == 8'd255) ? 8'd1 : md_epoch + 1'b1;
            md_next <= 32'd1;  md_seq <= 32'd1;
        end
        if (oe_ep_ack) o_ep <= 1'b0;
        if (rst) begin
            o_wb <= 1'b0; o_open <= 1'b0; o_n <= 6'd0; o_full <= 2'b00; o_ep <= 1'b0;
            m_wb <= 1'b0; m_open <= 1'b0; m_n <= 6'd0; m_full <= 2'b00; m_ep_p <= 1'b0;
            md_next <= 32'd1; md_seq <= 32'd1; md_epoch <= 8'd1;
        end
    end

    // ================= frame emitter =================
    localparam S_IDLE = 2'd0, S_BODY = 2'd1, S_REC = 2'd2, S_GAP = 2'd3;
    reg [1:0]  st = S_IDLE;
    reg        f_md = 1'b0;
    reg        f_b_r = 1'b0;
    assign     f_buf = f_b_r;
    reg [1:0]  f_lane = 2'd0;
    reg [5:0]  f_n = 6'd0;
    reg [2:0]  f_dst = 3'd0;
    reg [7:0]  f_b = 8'd0, f_nb = 8'd0;
    reg [7:0]  f_lk = 8'd0;
    reg [47:0] f_dmac = 48'd0, f_smac = 48'd0;
    reg [31:0] f_dip = 32'd0, f_sip = 32'd0;
    reg [15:0] f_sport = 16'd0, f_dport = 16'd0, f_csum = 16'd0, f_did = 16'd0, ip_id = 16'd0;
    reg [127:0] f_hdr = 128'd0;
    reg [31:0] f_aux = 32'd0;
    reg [63:0] f_t0 = 64'd0;
    reg        f_ctrl = 1'b0;             // the datagram was caused by a CTRL input: no RX time, aux 0
    reg        r_done_o = 1'b0, r_done_m = 1'b0;
    assign     f_done_o = r_done_o;  assign f_done_m = r_done_m;
    reg [31:0] sseq [0:15];
    integer q;
    initial for (q = 0; q < 16; q = q + 1) sseq[q] = 32'd1;

    // the older full buffer goes first (o_first / m_first, kept with the full flags in the assembly
    // block), and an MD buffer stays the job until all its copies are sent (tb_model found a
    // datagram's later copies taken from the next buffer: lost and duplicated MD)
    reg        m_lock = 1'b0, m_cb = 1'b0;     // MD copies in progress for buffer m_cb
    wire       jo_v = o_full[0] | o_full[1];
    wire       jo_b = (o_full == 2'b11) ? o_first : o_full[1];
    wire       jm_v = m_full[0] | m_full[1];
    wire       jm_b = m_lock ? m_cb : (m_full == 2'b11) ? m_first : m_full[1];
    assign s_idx = o_ss[jo_b];
    assign t_idx = o_e[jo_b][7:0];

    function dst_ok(input [96:0] d); dst_ok = d[96] && d[95:48] != 48'd0; endfunction
    function [7:0] nbeats(input [5:0] n);   // ceil(max(60, 58 + 32n) / 8)
        reg [15:0] fl; begin fl = 16'd58 + {n, 5'd0}; if (fl < 16'd60) fl = 16'd60; nbeats = (fl + 16'd7) >> 3; end
    endfunction
    function [7:0] lastkeep(input [5:0] n);
        reg [15:0] fl; begin fl = 16'd58 + {n, 5'd0}; if (fl < 16'd60) fl = 16'd60;
            lastkeep = (fl[2:0] == 3'd0) ? 8'hFF : (8'hFF >> (4'd8 - fl[2:0])); end
    endfunction
    function [15:0] ipfold(input [19:0] x);   // end-around carry fold, then invert
        reg [19:0] a; begin
            a = x[15:0] + x[19:16];  a = a[15:0] + a[19:16];
            ipfold = ~a[15:0];
        end
    endfunction
    reg [19:0] cs_a = 20'd0;

    // the first 58 bytes: Ethernet, IPv4, UDP, then 16 header bytes
    wire [15:0] ul = 16'd24 + {f_n, 5'd0};
    wire [15:0] tl = 16'd20 + ul;
    wire [463:0] hb = {f_hdr,
                       16'h0000, ul[7:0], ul[15:8], f_dport[7:0], f_dport[15:8], f_sport[7:0], f_sport[15:8],
                       f_dip[7:0], f_dip[15:8], f_dip[23:16], f_dip[31:24], f_sip[7:0], f_sip[15:8], f_sip[23:16], f_sip[31:24],
                       f_csum[7:0], f_csum[15:8], 8'd17, 8'd64, 8'h00, 8'h40, ip_id[7:0], ip_id[15:8], tl[7:0], tl[15:8], 8'h00, 8'h45,
                       8'h00, 8'h08,
                       f_smac[7:0], f_smac[15:8], f_smac[23:16], f_smac[31:24], f_smac[39:32], f_smac[47:40],
                       f_dmac[7:0], f_dmac[15:8], f_dmac[23:16], f_dmac[31:24], f_dmac[39:32], f_dmac[47:40]};
    // message area words f_b - 8, f_b - 7, f_b - 6 for beats f_b (even) and f_b + 1, 0 outside 0 .. 4n-1. f_b is
    // even, so the first of them is word 4a or 4a + 2 (kh): banks 1, 2, 3 are read at buffer row a only, bank 0 at a
    // or a + 1, one read port per bank (ku5p-symtx review: a function of k read every bank at any row, 3 ports each,
    // +15k LUT). Plain continuous logic, no function: a function reading module signals that are not its arguments is
    // not re-evaluated when only those change (the beat() checksum bug; review-am's mword() nit).
    wire [7:0] kb  = f_b - 8'd8;                            // word index of wk0 (8-bit wrap: f_b < 8 is out of range)
    wire       kh  = kb[1];
    wire [7:0] kn  = {f_n, 2'b00};
    // (8-bit wrap: f_b = 6 -> kb + 2 = word 0, valid; do not widen these)
    wire       kv0 = kb < kn, kv1 = (kb + 8'd1) < kn, kv2 = (kb + 8'd2) < kn;
    wire [5:0] q1  = kb[7:2];                               // row of words kb, kb + 1 (banks 1-3)
    wire [5:0] q0  = kb[7:2] + {5'd0, kh};                  // row of bank 0's word (6-bit wrap: f_b = 6 reads row 0)
    wire [6:0] rb  = f_b_r ? 7'd40 : 7'd0;
    wire [6:0] a1  = rb + ((q1 > 6'd39) ? 7'd0 : {1'b0, q1});   // (an out-of-range row is only read when not valid)
    wire [6:0] a0  = rb + ((q0 > 6'd39) ? 7'd0 : {1'b0, q0});
    wire [63:0] r0 = f_md ? mb[0][a0] : ob[0][a0];
    wire [63:0] r1 = f_md ? mb[1][a1] : ob[1][a1];
    wire [63:0] r2 = f_md ? mb[2][a1] : ob[2][a1];
    wire [63:0] r3 = f_md ? mb[3][a1] : ob[3][a1];
    wire [63:0] wk0 = !kv0 ? 64'd0 : kh ? r2 : r0;
    wire [63:0] wk1 = !kv1 ? 64'd0 : kh ? r3 : r1;
    wire [63:0] wk2 = !kv2 ? 64'd0 : kh ? r0 : r2;
    // (hb is an argument: a function called from a continuous assignment is re-evaluated only when its arguments
    // change, so a module-level hb read inside it went stale in simulation when only f_csum changed)
    function [63:0] beat(input [7:0] i, input [463:0] h, input [63:0] w_lo, input [63:0] w_hi);   // w_lo = word i-8, w_hi = word i-7
        beat = (i < 8'd7) ? h[64*i +: 64] : (i == 8'd7) ? {w_hi[47:0], h[463:448]} : {w_hi[47:0], w_lo[63:48]};
    endfunction
    wire [63:0] cur_beat0 = beat(f_b, hb, wk0, wk1);
    wire [63:0] cur_beat1 = beat(f_b + 8'd1, hb, wk1, wk2);
    reg         f_hole = 1'b0;            // the cycle after word 0: no word (checksum)

    wire busy_out = tx_valid != 4'd0 && !(tx_valid & tx_ready);   // a beat still waiting
    integer l;
    always @(posedge clk) begin
        r_done_o <= 1'b0;  r_done_m <= 1'b0;  lg_push <= 1'b0;  oe_ep_ack <= 1'b0;  clr_done <= 1'b0;
        ev_lane_tx <= 4'd0;  ev_dgram_out <= 1'b0;
        if (tx_valid & tx_ready) tx_valid <= 4'd0;
        case (st)
            S_IDLE: if (!busy_out) begin
                if (jo_v) begin
                    f_md <= 1'b0;  f_b_r <= jo_b;  f_n <= o_cnt[jo_b];
                    f_lane <= s_addr[97:96];
                    f_dmac <= s_addr[47:0];  f_dip <= s_addr[95:64];  f_dport <= s_addr[63:48];
                    f_smac <= lane_addr[80*s_addr[97:96] + 32 +: 48];
                    f_sip  <= lane_addr[80*s_addr[97:96] +: 32];
                    f_sport <= OE_PORT;
                    f_hdr <= {now_ns[47:0], 8'd0, oe_epoch, sseq[o_ss[jo_b]], 8'd2, 2'b00, o_cnt[jo_b], 16'h454F};
                    sseq[o_ss[jo_b]] <= sseq[o_ss[jo_b]] + o_cnt[jo_b];
                    f_did <= o_did[jo_b];  f_t0 <= t_cyc;  f_ctrl <= o_e[jo_b][8];
                    f_b <= 8'd0;  f_nb <= nbeats(o_cnt[jo_b]);  f_lk <= lastkeep(o_cnt[jo_b]);
                    st <= S_BODY;
                end else if (o_ep) begin
                    // OE epoch beat: everything before it is sent
                    for (q = 0; q < 16; q = q + 1) sseq[q] <= 32'd1;
                    oe_epoch <= (oe_epoch == 8'd255) ? 8'd1 : oe_epoch + 1'b1;
                    oe_ep_ack <= 1'b1;  clr_done <= 1'b1;
                    st <= S_GAP;
                end else if (jm_v) begin : md
                    reg found;  reg [1:0] dl;
                    found = 1'b0;  dl = 2'd0;
                    for (l = 3; l >= 0; l = l - 1)
                        if (l >= f_dst && dst_ok(md_dst[97*l +: 97])) begin found = 1'b1; dl = l; end
                    f_b_r <= jm_b;
                    if (!found) begin
                        r_done_m <= 1'b1;  f_dst <= 3'd0;  m_lock <= 1'b0;  st <= S_GAP;
                    end else begin
                        m_lock <= 1'b1;  m_cb <= jm_b;
                        f_md <= 1'b1;  f_n <= m_cnt[jm_b];  f_lane <= dl;
                        f_dmac <= md_dst[97*dl + 48 +: 48];  f_dip <= md_dst[97*dl + 16 +: 32];
                        f_dport <= md_dst[97*dl +: 16];
                        f_smac <= lane_addr[80*dl + 32 +: 48];  f_sip <= lane_addr[80*dl +: 32];
                        f_sport <= MD_PORT;
                        f_hdr <= {now_ns[47:0], 7'd0, m_sn[jm_b], m_ep[jm_b], m_sq[jm_b], 8'd2, 2'b00, m_cnt[jm_b], 16'h444D};
                        f_did <= m_did[jm_b];  f_t0 <= 64'd0;
                        f_b <= 8'd0;  f_nb <= nbeats(m_cnt[jm_b]);  f_lk <= lastkeep(m_cnt[jm_b]);
                        f_dst <= {1'b0, dl} + 3'd1;
                        st <= S_BODY;
                    end
                end
            end
            S_BODY: if (f_hole) begin
                // IPv4 header checksum from the registered frame fields, over two cycles (it goes out in beat 3, in
                // the next word): was one combinational step from the MD destination mux (23 levels)
                f_csum <= ipfold(cs_a + 20'h4500 + tl + ip_id + 20'h4000 + 20'h4011);
                f_hole <= 1'b0;
            end else if (!busy_out) begin : body
                reg lw;                       // this word carries the frame's last beat
                lw = (f_b + 8'd2 >= f_nb);
                tx_valid <= 4'd1 << f_lane;
                tx_data <= {cur_beat1, cur_beat0};
                tx_last <= lw;
                // a frame is 58 + 32n bytes (>= 60): 8 + 4n beats, always even, so the upper keep is never 0 here; the
                // 0 case is kept for safety (ex_txw handles it; tb_txw / MUT_TXW_NOKEEP test it with odd beat counts)
                tx_keep <= {(f_b + 8'd1 == f_nb - 1'b1) ? f_lk : (f_b + 8'd1 > f_nb - 1'b1) ? 8'h00 : 8'hFF,
                            (f_b == f_nb - 1'b1) ? f_lk : 8'hFF};
                if (f_b == 8'd0) begin
                    cs_a <= f_sip[31:16] + f_sip[15:0] + f_dip[31:16] + f_dip[15:0];
`ifndef MUT_TX_NOHOLE
                    f_hole <= 1'b1;               // (mutant MUT_TX_NOHOLE: beat 3 leaves before the checksum is ready)
`endif
                    ev_lane_tx[f_lane] <= 1'b1;
                    f_aux <= (f_md || f_ctrl) ? 32'd0 : now_cyc[31:0] - f_t0[31:0];
                end
                f_b <= f_b + 8'd2;
`ifdef MUT_TX_EARLYREL
                if (f_b == 8'd2 && !f_md) r_done_o <= 1'b1;   // mutant: the OE buffer released after word 1
`endif
                if (lw) begin
                    st <= S_REC;
                    // release the OE buffer now (its last word is read in this cycle): the full flag clears at the
                    // end of S_REC, so S_REC can go straight to S_IDLE (was S_REC, S_GAP)
                    if (!f_md) r_done_o <= 1'b1;
                end
            end
            S_REC: begin
                lg_push <= 1'b1;
                lg_rec <= lrec(K_HDR, f_lane, 16'd2, f_did, f_dip, f_dport, f_aux, {128'd0, f_hdr});
                ip_id <= ip_id + 1'b1;
                ev_dgram_out <= 1'b1;
                st <= S_IDLE;
            end
            S_GAP: st <= S_IDLE;          // the release takes effect before the next job is chosen
            default: st <= S_IDLE;
        endcase
        if (rst) begin
            st <= S_IDLE;  tx_valid <= 4'd0;  f_dst <= 3'd0;  oe_epoch <= 8'd1;  m_lock <= 1'b0;
            for (q = 0; q < 16; q = q + 1) sseq[q] <= 32'd1;
        end
    end
endmodule
`default_nettype wire
