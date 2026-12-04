`timescale 1ns / 1ps
// tr_strat_core: the k7_trader fair-value strategy in hand-written RTL, bit-exact with the HLS core
// (hls/strategy/strategy.cpp v0.4) and so with tr::Strategy (k7_trader/model). Design and review:
// ~/work/e2e_results/hls_profile_0948/K7_RTL_STRATEGY_DESIGN.md (approved 2026-12-04).
//
// One event at a time (a parameter beat, served first, or one input message), in short pipelines:
//   firing 'Q':      take -> T1 (compares, timeouts) -> DEC (decide, order register) = order valid 2 cycles after
//                    the take, back to idle 3 cycles after it (the wire delivers one message per 4 cycles)
//   other MD:        take -> T1 -> idle (2 cycles)
//   OE response:     take -> T1 -> OD (decide) -> OE (apply, records) -> [RQ] -> idle (3-5 cycles)
//   parameter write: take -> T1 (apply) -> PRM (record, compares) -> DEC [-> EC -> DEC] x3 for a global write
// Extra record cycles only when there is something to log: ack timeouts (one per symbol hit) and the gap / epoch
// record, before the event's own records, as the HLS core writes them.
//
// Ports follow the HLS core's streams (st_types.h), as plain valid/ready:
//   in   s_msg / s_tag {rx_ts[63:0], peer_ip, peer_port, dgram_id} / s_flags / s_dep, valid/ready
//   prm  pr_id / pr_sym / pr_value (raw), valid/ready; a parameter beat and an input word offered in the same
//        cycle: the parameter is taken first (s_ready is low while pr_valid)
//   ord  o_word = {dep[8:0], auxv, aux[31:0], msg[255:0]}, a one-deep output register
//   log  l_rec: the HLS core's records (kind, code, words, aux, msg; ts / component / seq 0) plus the dgram id of the
//        event that wrote it (s_tag[15:0], 0 for a parameter write; the HLS core leaves it 0), from a
//        16-entry FIFO, so log backpressure never holds the order path
//   ev   ev_v / ev_code: one pulse per evaluation (never stalls)
// Backpressure: no event is taken while the order register is full (o_valid & ~o_ready) or while the log FIFO
// has fewer than 9 free entries (the most one event writes: 4 timeouts + param record + 4 decisions).
// Time: now_ns / now_ms are sampled one cycle before the take, as the HLS core does (it reads them in its poll
// state, the cycle before it reads the input); simcheck's decision bounds assume that.
`default_nettype none
module tr_strat_core (
    input  wire         clk, rst,
    input  wire         s_valid,
    output wire         s_ready,
    input  wire [255:0] s_msg,
    input  wire [127:0] s_tag,
    input  wire [15:0]  s_flags,
    input  wire [8:0]   s_dep,
    input  wire         pr_valid,
    output wire         pr_ready,
    input  wire [7:0]   pr_id, pr_sym,
    input  wire [31:0]  pr_value,
    output reg          o_valid = 1'b0,
    input  wire         o_ready,
    output reg  [297:0] o_word = 298'd0,
    output wire         l_valid,
    input  wire         l_ready,
    output wire [511:0] l_rec,
    output reg          ev_v = 1'b0,
    output reg  [3:0]   ev_code = 4'd0,
    input  wire [63:0]  now_ns, now_ms,
    output wire [127:0] pos_o,
    output wire [255:0] eb_o, es_o,
    output reg  [31:0]  n_timeouts = 32'd0, n_late = 32'd0, n_unmatched = 32'd0,
    output wire         idle
);
    // ---- constants (st_types.h) ----
    localparam [7:0]  P_FV = 8'd1, P_EDGE = 8'd2, P_CLIP = 8'd3, P_MAXPOS = 8'd4, P_ENABLE = 8'd5,
                      P_KILL = 8'd16, P_USER = 8'd17, P_RATE = 8'd18, P_ACK = 8'd19;
    localparam [7:0]  K_DEC = 8'h10, K_STATE = 8'h20, K_ERR = 8'h30;
    localparam [3:0]  D_FIRED = 4'd1, D_EDGE = 4'd2, D_POS = 4'd3, D_RATE = 4'd4, D_OUTST = 4'd5, D_KILL = 4'd6,
                      D_DISABLED = 4'd7, D_UNKNOWN = 4'd8;
    localparam [15:0] S_PARAM = 16'd1, S_TOPS_UNKNOWN = 16'd2, S_POSITION = 16'd3, S_DONE = 16'd4;
    localparam [15:0] E_UNMATCHED = 16'd1, E_BAD_PARAM = 16'd2, E_TIMEOUT = 16'd3, E_LATE = 16'd4,
                      E_UNMATCHED_FILL = 16'd5;
    localparam [31:0] MAXQTY = 32'h000F_FFFF, MAXPOS = 32'h7FFF_FFFF;

    // ---- state (the HLS core's statics, same reset values: syn.rtl.reset=state) ----
    reg  [31:0]        p_fv [0:3], p_edge [0:3];
    reg  signed [34:0] p_lo [0:3], p_hi [0:3];
    reg  [19:0]        p_clip [0:3];
    reg  [30:0]        p_maxpos [0:3];
    reg  [3:0]         p_en = 4'd0, tdis = 4'd0, known = 4'd0;
    reg                kill = 1'b0;
    reg  [15:0]        user = 16'd100;
    reg  [31:0]        rate = 32'd1;
    reg  [63:0]        ack_ns = 64'd1000000;
    reg  [199:0]       top [0:3];
    reg  signed [63:0] pos64 [0:3], eb [0:3], es [0:3], room_b [0:3], room_s [0:3];
    reg  [3:0]         last_dec [0:3];
    reg  [3:0]         o_act = 4'd0, o_sell = 4'd0, l_act = 4'd0, l_sell = 4'd0;
    reg  [31:0]        o_tok [0:3], o_filled [0:3], o_fv [0:3], l_tok [0:3], l_fv [0:3];
    reg  [63:0]        o_sent [0:3];
    reg                win_ok = 1'b0;
    reg  [63:0]        window = 64'd0;
    reg  [31:0]        in_window = 32'd0;
    reg  [31:0]        next_token = 32'd1;
    reg  [8:0]         last_dep = 9'd0;
    integer i;
    initial for (i = 0; i < 4; i = i + 1) begin
        p_fv[i] = 0; p_edge[i] = 0; p_lo[i] = 0; p_hi[i] = 0; p_clip[i] = 0; p_maxpos[i] = 0; top[i] = 0;
        pos64[i] = 0; eb[i] = 0; es[i] = 0; room_b[i] = 0; room_s[i] = 0; last_dec[i] = 0;
        o_tok[i] = 0; o_filled[i] = 0; o_fv[i] = 0; l_tok[i] = 0; l_fv[i] = 0; o_sent[i] = 0;
    end
    genvar g;
    generate for (g = 0; g < 4; g = g + 1) begin : st_o
        assign pos_o[32*g +: 32] = pos64[g][31:0];
        assign eb_o[64*g +: 64]  = eb[g];
        assign es_o[64*g +: 64]  = es[g];
    end endgenerate

    // ---- time: one cycle before the take; free-running age of each outstanding order on the same sample ----
    reg  [63:0] now_q = 64'd0, ms_q = 64'd0, now_l = 64'd0, ms_l = 64'd0;
    reg  [63:0] age [0:3];   // now_q - o_sent[s], so at T1 it is now_l - o_sent[s]
    initial for (i = 0; i < 4; i = i + 1) age[i] = 0;
    always @(posedge clk) begin
        now_q <= now_ns;  ms_q <= now_ms;
        for (i = 0; i < 4; i = i + 1) age[i] <= now_q - o_sent[i];
    end

    // ---- log FIFO (16 x 512, LUTRAM), one push per cycle from the record register ----
    reg          lp_v = 1'b0;          // record register -> FIFO
    reg  [7:0]   lp_kind = 8'd0;  reg [15:0] lp_code = 16'd0, lp_w24 = 16'd0;
    reg  [31:0]  lp_w20 = 32'd0, lp_aux = 32'd0;  reg [15:0] lp_dg = 16'd0;  reg [255:0] lp_msg = 256'd0;
    reg  [511:0] lmem [0:15];
    reg  [4:0]   lwp = 5'd0, lrp = 5'd0;
    reg  [4:0]   lcnt = 5'd0;          // records issued (record register + FIFO) not yet popped
    assign l_valid = lwp != lrp;
    assign l_rec   = lmem[lrp[3:0]];
    wire         l_pop = l_valid & l_ready;
    always @(posedge clk) begin
        if (lp_v) begin
            lmem[lwp[3:0]] <= {lp_msg, lp_aux, 16'd0, lp_w24, lp_w20, 32'd0, lp_dg, lp_code, 16'd0, lp_kind, 72'd0};
            lwp <= lwp + 1'b1;
        end
        if (l_pop) lrp <= lrp + 1'b1;
        if (rst) begin lwp <= 5'd0; lrp <= 5'd0; end
    end
    // sim only: a push never finds the 16-entry FIFO full (the take rule reserves 9 entries per event)
    // synthesis translate_off
    always @(posedge clk) if (!rst && lp_v && (lwp - lrp) > 5'd15) begin
        $display("ERROR: tr_strat_core log FIFO overflow (lwp %0d lrp %0d) at %0t", lwp, lrp, $time);
        $error("tr_strat_core log FIFO overflow");
    end
    // synthesis translate_on
    // the FSM issues a record by setting these (one per cycle)
    reg        rq_push;
    reg [7:0]  rq_kind;  reg [15:0] rq_code, rq_w24;  reg [31:0] rq_w20, rq_aux;  reg [255:0] rq_msg;

    // ---- FSM ----
    localparam [3:0] ST_IDLE = 4'd0, ST_T1 = 4'd1, ST_TO = 4'd2, ST_GAP = 4'd3, ST_PRM = 4'd4, ST_EC = 4'd5,
                     ST_DEC = 4'd6, ST_OE = 4'd7, ST_RQ = 4'd8, ST_OD = 4'd9;
    reg  [3:0]   st = ST_IDLE;
`ifdef MUT_LCNT9
    wire         can_take = (st == ST_IDLE) && !(o_valid && !o_ready) && lcnt <= 5'd8;   // mutant: 8 free entries
`else
    wire         can_take = (st == ST_IDLE) && !(o_valid && !o_ready) && lcnt <= 5'd7;
`endif
`ifdef MUT_TAKE_FULL
    // mutant: ignores order backpressure (takes, and decides, while the order register is full)
    wire         can_take_m = (st == ST_IDLE) && lcnt <= 5'd7;
    wire         o_full_hold = 1'b0;
`elsif MUT_DEC_NOHOLD
    // mutant: the take waits for the order register, the decision step does not (a global write's 2nd fire)
    wire         can_take_m = can_take;
    wire         o_full_hold = 1'b0;
`else
    wire         can_take_m = can_take;
    wire         o_full_hold = o_valid && !o_ready;
`endif
    assign pr_ready = can_take_m;
    assign s_ready  = can_take_m && !pr_valid;
    assign idle     = st == ST_IDLE;

    // the event
    reg          e_prm = 1'b0;
    reg  [255:0] e_m = 256'd0;
    reg  [15:0]  e_fl = 16'd0;
    reg  [31:0]  e_aux = 32'd0;       // rx_ts[31:0]
    reg  [8:0]   e_dep = 9'd0;
    reg  [15:0]  e_dg = 16'd0;        // dgram id of the event (records)
    reg  [7:0]   e_pid = 8'd0, e_psym = 8'd0;
    reg  [31:0]  e_pv = 32'd0;
    wire [7:0]   e_type = e_m[7:0];
    wire [15:0]  e_sym16 = e_m[47:32];
    wire [1:0]   e_s = e_sym16[1:0];
    wire         e_md = e_fl[0], e_gap = e_fl[3], e_ep = e_fl[4];
    wire         e_isq = !e_prm && e_md && e_type == "Q" && e_sym16 < 16'd4;
    wire [199:0] e_tq = {e_m[255:192], e_m[191:64], e_m[15:8]};    // flags, bid px/qty, ask px/qty, ts

    // parameter decode (T1)
    wire         p_per = e_pid >= P_FV && e_pid <= P_ENABLE;
    wire         p_glob = e_pid == P_KILL || e_pid == P_USER || e_pid == P_RATE || e_pid == P_ACK;
    wire         p_bad = (!p_per && !p_glob) || (p_per && e_psym >= 8'd4);
    wire [1:0]   p_s = e_psym[1:0];
`ifdef MUT_NO_CLAMP
    wire [31:0]  p_v = (e_pid == P_ENABLE || e_pid == P_KILL) ? {31'd0, e_pv != 32'd0} : e_pid == P_USER ? {16'd0, e_pv[15:0]} : e_pv;
`else
    wire [31:0]  p_v = e_pid == P_CLIP   ? (e_pv > MAXQTY ? MAXQTY : e_pv) :
                       e_pid == P_MAXPOS ? (e_pv > MAXPOS ? MAXPOS : e_pv) :
                       (e_pid == P_ENABLE || e_pid == P_KILL) ? {31'd0, e_pv != 32'd0} :
                       e_pid == P_USER   ? {16'd0, e_pv[15:0]} : e_pv;
`endif

    // timeouts (T1), on the state before this event
`ifdef MUT_TMO_GE
    wire [3:0]   hit = {4{ack_ns != 64'd0}} & o_act & {age[3] >= ack_ns, age[2] >= ack_ns, age[1] >= ack_ns, age[0] >= ack_ns};
`elsif MUT_ACK0
    wire [3:0]   hit = o_act & {age[3] > ack_ns, age[2] > ack_ns, age[1] > ack_ns, age[0] > ack_ns};
`else
    wire [3:0]   hit = {4{ack_ns != 64'd0}} & o_act & {age[3] > ack_ns, age[2] > ack_ns, age[1] > ack_ns, age[0] > ack_ns};
`endif
    reg  [3:0]   to_pend = 4'd0;      // timeout records still to write
    reg  [3:0]   ev_mask = 4'd0;      // evaluations still to do (ascending)
    reg  [1:0]   ev_s = 2'd0;         // the symbol being evaluated
    reg          gap_pend = 1'b0;

    // ---- evaluation compares (T1 for a 'Q', EC / PRM for parameter evaluations) on symbol ev_sel ----
    // ev_s_next: the symbol the EC / PRM cycle compares (lowest bit of the mask)
    wire [1:0]   ev_s_next = ev_mask[0] ? 2'd0 : ev_mask[1] ? 2'd1 : ev_mask[2] ? 2'd2 : 2'd3;
    wire         cmp_q   = st == ST_T1;                 // T1 compares a 'Q' on its own new top
    wire [1:0]   cs      = cmp_q ? e_s : ev_s_next;
    wire [199:0] ctp     = cmp_q ? e_tq : top[cs];
    wire [7:0]   c_fl    = ctp[7:0];
    wire [31:0]  c_bpx = ctp[39:8], c_bq = ctp[71:40], c_apx = ctp[103:72], c_aq = ctp[135:104];
`ifdef MUT_EDGE_STRICT
    wire         c_buy  = c_fl[1] && $signed({3'd0, c_apx}) <  p_lo[cs];
`else
    wire         c_buy  = c_fl[1] && $signed({3'd0, c_apx}) <= p_lo[cs];
`endif
    wire         c_sell = c_fl[0] && $signed({3'd0, c_bpx}) >= p_hi[cs];
    // both sides in parallel (the side is picked in DEC): no compare waits for c_buy
    wire signed [63:0] c_rb = room_b[cs], c_rs = room_s[cs];
    wire [31:0]  c_clip = {12'd0, p_clip[cs]};
    wire         c_clipq_b = c_clip < c_aq,  c_clipq_s = c_clip < c_bq;    // clip < qty
    wire         c_rq_b = c_rb < $signed({32'd0, c_aq}), c_rq_s = c_rs < $signed({32'd0, c_bq});    // room < qty
    wire         c_rc_b = c_rb < $signed({32'd0, c_clip}), c_rc_s = c_rs < $signed({32'd0, c_clip}); // room < clip
`ifdef MUT_WIN_NORESET
    wire         c_newwin = !win_ok;
`else
    wire         c_newwin = !win_ok || ms_l != window;
`endif
    // registered compare results
    reg          r_buy = 0, r_sell = 0, r_newwin = 0, r_auxv = 0;
    reg          r_clipq_b = 0, r_clipq_s = 0, r_rq_b = 0, r_rq_s = 0, r_rc_b = 0, r_rc_s = 0;
    reg  [31:0]  r_aq = 0, r_bq = 0, r_clip = 0, r_apx = 0, r_bpx = 0;
    reg  signed [63:0] r_rb = 0, r_rs = 0;
    wire         r_clipq = r_buy ? r_clipq_b : r_clipq_s, r_rq = r_buy ? r_rq_b : r_rq_s, r_rc = r_buy ? r_rc_b : r_rc_s;
    wire [31:0]  r_qty = r_buy ? r_aq : r_bq;
    wire signed [63:0] r_room = r_buy ? r_rb : r_rs;
    reg  [199:0] r_tp = 0;
    reg  [1:0]   r_s = 0;
    reg  [31:0]  r_aux = 0;
    reg  [8:0]   r_dep = 0;

    // ---- decision (DEC), on the registered compares and the current state of symbol r_s ----
    wire signed [63:0] d_q = r_clipq ? (r_rc ? r_room : $signed({32'd0, r_clip})) : (r_rq ? r_room : $signed({32'd0, r_qty}));
`ifdef MUT_POS_LT
    wire         d_qle0 = d_q < 0;
`else
    wire         d_qle0 = d_q <= 0;
`endif
    wire [31:0]  d_inw = r_newwin ? 32'd0 : in_window;
`ifdef MUT_RATE_GT
    wire         d_rate = d_inw > rate;
`else
    wire         d_rate = d_inw >= rate;
`endif
    reg  [3:0]   d_code;
    always @* begin
        if (!known[r_s])                                         d_code = D_UNKNOWN;
`ifdef MUT_PRIO_KILL
        else if (!p_en[r_s] || r_clip == 32'd0 || tdis[r_s])    d_code = D_DISABLED;
        else if (kill)                                           d_code = D_KILL;
`else
        else if (kill)                                           d_code = D_KILL;
`ifdef MUT_CLIP0
        else if (!p_en[r_s] || tdis[r_s])                        d_code = D_DISABLED;
`else
        else if (!p_en[r_s] || r_clip == 32'd0 || tdis[r_s])    d_code = D_DISABLED;
`endif
`endif
`ifdef MUT_PRIO_OUTST
        else if (!r_buy && !r_sell)                              d_code = D_EDGE;
        else if (o_act[r_s])                                     d_code = D_OUTST;
`else
        else if (o_act[r_s])                                     d_code = D_OUTST;
        else if (!r_buy && !r_sell)                              d_code = D_EDGE;
`endif
`ifdef MUT_PRIO_RATE
        else if (d_rate)                                         d_code = D_RATE;
        else if (d_qle0)                                         d_code = D_POS;
`else
        else if (d_qle0)                                         d_code = D_POS;
        else if (d_rate)                                         d_code = D_RATE;
`endif
        else                                                     d_code = D_FIRED;
    end
    wire [7:0]   d_side = r_buy ? "B" : "S";
    wire [255:0] d_order = {96'd0, d_q[31:0], r_buy ? r_apx : r_bpx, next_token, user, 14'd0, r_s, 8'd0, 8'd1, d_side, "O"};
    wire [255:0] d_top   = {r_tp[199:136], r_tp[135:104], r_tp[103:72], r_tp[71:40], r_tp[39:8], 16'd0, 14'd0, r_s,
                            16'd0, r_tp[7:0], "Q"};
    wire         d_fire  = d_code == D_FIRED;
    wire         d_rlog  = d_code == D_RATE || d_fire;
    wire [7:0]   d_rside = (d_code == D_POS || d_rlog) ? d_side : 8'd0;
`ifdef MUT_TOKEN_WRAP0
    wire [31:0]  d_ntok  = next_token + 1'b1;
`else
    wire [31:0]  d_ntok  = next_token + 1'b1 == 32'd0 ? 32'd1 : next_token + 1'b1;
`endif

    // ---- OE response decision (OE), on the state after this event's timeouts ----
    wire [31:0]  m_tok = e_m[95:64], m_px = e_m[127:96], m_q = e_m[159:128], m_lv = e_m[255:224];
    wire [7:0]   m_es = e_m[15:8];
    wire         x_exec = e_type == "E";
    wire         x_live = o_act[e_s] && o_tok[e_s] == m_tok;
    wire         x_late = !x_live && l_act[e_s] && l_tok[e_s] == m_tok;
    wire         x_known = e_type == "A" || x_exec || e_type == "C" || e_type == "J";
    wire         x_bad = e_sym16 >= 16'd4;
    reg          x_pre;  reg [7:0] x_pkind;  reg [15:0] x_pcode;  reg [31:0] x_paux;
    reg          x_fill, x_sell, x_post;  reg [31:0] x_fv;
    reg  [1:0]   x_case;   // 0 none, 1 unmatched fill, 2 late, 3 unmatched; 4.. below
    always @* begin
        x_pre = 1'b0; x_pkind = 8'd0; x_pcode = 16'd0; x_paux = 32'd0; x_fill = 1'b0; x_sell = 1'b0; x_fv = 32'd0;
        x_post = 1'b0;
        if (x_bad) begin
            x_pre = 1'b1; x_pkind = K_ERR; x_pcode = E_UNMATCHED;
        end else if (x_exec && !x_live && !x_late) begin
            x_pre = 1'b1; x_pkind = K_ERR; x_pcode = E_UNMATCHED_FILL; x_paux = m_q;
`ifdef MUT_UNM_SIDE
            x_fill = m_es == "B" || m_es == "S"; x_sell = m_es == "B"; x_fv = p_fv[e_s];
`else
            x_fill = m_es == "B" || m_es == "S"; x_sell = m_es == "S"; x_fv = p_fv[e_s];
`endif
        end else if (x_late && x_known) begin
            x_pre = 1'b1; x_pkind = K_ERR; x_pcode = E_LATE; x_paux = x_exec ? m_q : 32'd0;
`ifdef MUT_LATE_FV
            x_fill = x_exec; x_sell = l_sell[e_s]; x_fv = p_fv[e_s];
`else
            x_fill = x_exec; x_sell = l_sell[e_s]; x_fv = l_fv[e_s];
`endif
        end else if (!x_live || !x_known) begin
            x_pre = 1'b1; x_pkind = K_ERR; x_pcode = E_UNMATCHED;
        end else if (x_exec) begin
`ifdef MUT_LIVE_FV
            x_fill = 1'b1; x_sell = o_sell[e_s]; x_fv = p_fv[e_s]; x_post = m_lv == 32'd0;
`else
            x_fill = 1'b1; x_sell = o_sell[e_s]; x_fv = o_fv[e_s]; x_post = m_lv == 32'd0;
`endif
`ifdef MUT_ADONE
        end else if (e_type == "C" || e_type == "J" || e_type == "A") begin   // mutant: a live 'A' ends the order (S_DONE)
`else
        end else if (e_type == "C" || e_type == "J") begin
`endif
            x_pre = 1'b1; x_pkind = K_STATE; x_pcode = S_DONE; x_paux = o_filled[e_s];
        end
    end
    // OD registers the decision (y_*), OE applies it: the token compares and the 64-bit updates in separate cycles
    localparam [2:0] Y_BAD = 3'd0, Y_UNMFILL = 3'd1, Y_LATE = 3'd2, Y_UNM = 3'd3, Y_FILL = 3'd4, Y_DONE = 3'd5, Y_NONE = 3'd6;
    reg  [2:0]   y_br = 3'd0;
    reg          y_pre = 0, y_fill = 0, y_sell = 0, y_post = 0;
    reg  [7:0]   y_pkind = 0;  reg [15:0] y_pcode = 0;  reg [31:0] y_paux = 0, y_fv = 0;
    wire signed [63:0] x_op = pos64[e_s];
    wire signed [63:0] x_np = y_sell ? x_op - $signed({32'd0, m_q}) : x_op + $signed({32'd0, m_q});
    wire [31:0]  x_filled = o_filled[e_s] + m_q;    // after this fill (S_DONE aux)
    // the queued records of an OE event (position, done) written after the first
    reg          q1_v = 0, q2_v = 0;
    reg  [31:0]  q1_w20 = 0, q1_aux = 0, q2_w20 = 0, q2_aux = 0;

    // realised edge: d = (sell ? px - fv : fv - px) as 34-bit, e = d * q (34 x 34, low 64 bits, wrapping)
    reg          f1 = 0, f2 = 0, f3 = 0, f1_sell = 0, f2_sell = 0, f3_sell = 0;
    reg  [1:0]   f1_s = 0, f2_s = 0, f3_s = 0;
    reg  signed [33:0] f1_d = 0, f1_q = 0;
    reg  signed [67:0] f2_p = 0;
    reg  signed [63:0] f3_e = 0;
    always @(posedge clk) begin
        f2 <= f1;  f2_sell <= f1_sell;  f2_s <= f1_s;  f2_p <= f1_d * f1_q;
        f3 <= f2;  f3_sell <= f2_sell;  f3_s <= f2_s;  f3_e <= f2_p[63:0];
        if (f3) begin
`ifdef MUT_EDGE_SIDE
            if (!f3_sell) es[f3_s] <= es[f3_s] + f3_e; else eb[f3_s] <= eb[f3_s] + f3_e;
`else
            if (f3_sell) es[f3_s] <= es[f3_s] + f3_e; else eb[f3_s] <= eb[f3_s] + f3_e;
`endif
        end
        if (rst) begin
            f2 <= 1'b0; f3 <= 1'b0;
            for (i = 0; i < 4; i = i + 1) begin eb[i] <= 0; es[i] <= 0; end
        end
    end

    // ---- the FSM proper ----
    always @(posedge clk) begin
        rq_push = 1'b0;
        rq_kind = 8'd0; rq_code = 16'd0; rq_w20 = 32'd0; rq_w24 = 16'd0; rq_aux = 32'd0; rq_msg = 256'd0;
        ev_v <= 1'b0;
        f1 <= 1'b0;
        if (o_valid && o_ready) o_valid <= 1'b0;
        case (st)
        ST_IDLE:
            if (can_take_m && (pr_valid || s_valid)) begin
`ifdef MUT_NOW_LATE
                now_l <= now_ns;  ms_l <= now_ms;     // mutant: now at the take, not one cycle before
`else
                now_l <= now_q;  ms_l <= ms_q;
`endif
                if (pr_valid) begin
                    e_prm <= 1'b1;  e_dg <= 16'd0;  e_pid <= pr_id;  e_psym <= pr_sym;  e_pv <= pr_value;
                end else begin
                    e_prm <= 1'b0;  e_dg <= s_tag[15:0];  e_m <= s_msg;  e_fl <= s_flags;  e_aux <= s_tag[95:64];  e_dep <= s_dep;
                end
                st <= ST_T1;
            end
        ST_T1: begin
            // ack timeouts (check_timeouts): on the state before the event, every event
            to_pend <= hit;
            for (i = 0; i < 4; i = i + 1) if (hit[i]) begin
                l_act[i] <= 1'b1;  l_tok[i] <= o_tok[i];  l_sell[i] <= o_sell[i];  l_fv[i] <= o_fv[i];
                o_act[i] <= 1'b0;
`ifndef MUT_NO_TDIS
                tdis[i] <= 1'b1;
`endif
            end
            n_timeouts <= n_timeouts + hit[0] + hit[1] + hit[2] + hit[3];
            // compares of a 'Q' on its own new top (used in DEC)
            r_buy <= c_buy;  r_sell <= c_sell;  r_newwin <= c_newwin;  r_clipq_b <= c_clipq_b;  r_clipq_s <= c_clipq_s;  r_rq_b <= c_rq_b;  r_rq_s <= c_rq_s;  r_rc_b <= c_rc_b;  r_rc_s <= c_rc_s;
            r_aq <= c_aq;  r_bq <= c_bq;  r_clip <= c_clip;  r_apx <= c_apx;  r_bpx <= c_bpx;  r_rb <= c_rb;  r_rs <= c_rs;  r_tp <= ctp;  r_s <= cs;
            r_aux <= e_aux;  r_auxv <= 1'b1;
            r_dep <= e_dep;
            gap_pend <= 1'b0;
            ev_mask <= 4'd0;
            if (e_prm) begin
`ifdef MUT_DEP_PARAM0
                r_dep <= 9'd0;  r_aux <= 32'd0;  r_auxv <= 1'b0;
`else
                r_dep <= last_dep;  r_aux <= 32'd0;  r_auxv <= 1'b0;
`endif
                if (!p_bad) begin
                    if (p_per) begin
                        case (e_pid)
                            P_FV:     begin p_fv[p_s] <= p_v;
                                            p_lo[p_s] <= $signed({3'd0, p_v}) - $signed({3'd0, p_edge[p_s]});
                                            p_hi[p_s] <= $signed({3'd0, p_v}) + $signed({3'd0, p_edge[p_s]}); end
                            P_EDGE:   begin p_edge[p_s] <= p_v;
                                            p_lo[p_s] <= $signed({3'd0, p_fv[p_s]}) - $signed({3'd0, p_v});
                                            p_hi[p_s] <= $signed({3'd0, p_fv[p_s]}) + $signed({3'd0, p_v}); end
                            P_CLIP:   p_clip[p_s] <= p_v[19:0];
                            P_MAXPOS: begin p_maxpos[p_s] <= p_v[30:0];
`ifndef MUT_ROOM_PARAM
                                            room_b[p_s] <= $signed({32'd0, p_v}) - pos64[p_s];
                                            room_s[p_s] <= $signed({32'd0, p_v}) + pos64[p_s];
`endif
                                      end
`ifdef MUT_ENABLE_RAW
                            default:  begin p_en[p_s] <= e_pv[0];
`else
                            default:  begin p_en[p_s] <= p_v[0];
`endif
`ifndef MUT_ENABLE_TDIS
                                            tdis[p_s] <= 1'b0;
`endif
                                      end
                        endcase
                        ev_mask <= 4'd1 << p_s;
                    end else begin
                        case (e_pid)
                            P_KILL:  kill <= p_v[0];
                            P_USER:  user <= p_v[15:0];
                            P_RATE:  rate <= p_v;
                            default: ack_ns <= {32'd0, p_v} * 64'd1000;
                        endcase
                        ev_mask <= 4'hF;
                    end
                end
                st <= hit != 4'd0 ? ST_TO : ST_PRM;
            end else if (e_md) begin
                last_dep <= e_dep;
                gap_pend <= e_gap || e_ep;
                for (i = 0; i < 4; i = i + 1)
`ifdef MUT_GAP_KEEP
                    known[i] <= (e_isq && i == e_s) || known[i];
`else
                    known[i] <= (e_isq && i == e_s) || (known[i] && !e_gap && !e_ep);
`endif
                if (e_isq) top[e_s] <= e_tq;
                // non-'Q' MD without records: done
                st <= hit != 4'd0 ? ST_TO : (e_gap || e_ep) ? ST_GAP : e_isq ? ST_DEC : ST_IDLE;
                if (e_isq) ev_mask <= 4'd1 << e_s;
            end else begin
                st <= hit != 4'd0 ? ST_TO : ST_OD;
            end
        end
        ST_TO: begin   // one timeout record per cycle, ascending symbol
            begin : to_rec
                reg [1:0] k;
`ifdef MUT_TMO_ORDER
                k = to_pend[3] ? 2'd3 : to_pend[2] ? 2'd2 : to_pend[1] ? 2'd1 : 2'd0;
`else
                k = to_pend[0] ? 2'd0 : to_pend[1] ? 2'd1 : to_pend[2] ? 2'd2 : 2'd3;
`endif
                rq_push = 1'b1;  rq_kind = K_ERR;  rq_code = E_TIMEOUT;  rq_w20 = l_tok[k];  rq_w24 = {14'd0, k};
                rq_aux = o_filled[k];
                to_pend[k] <= 1'b0;
                if ((to_pend & ~(4'd1 << k)) == 4'd0)
                    st <= e_prm ? ST_PRM : !e_md ? ST_OD : gap_pend ? ST_GAP : e_isq ? ST_DEC : ST_IDLE;
            end
        end
        ST_GAP: begin
            rq_push = 1'b1;  rq_kind = K_STATE;  rq_code = S_TOPS_UNKNOWN;  rq_aux = {30'd0, e_ep, e_gap};
            gap_pend <= 1'b0;
            st <= e_isq ? ST_DEC : ST_IDLE;
        end
        ST_PRM: begin  // the parameter's record, and the first evaluation's compares
            rq_push = 1'b1;
            if (p_bad) begin
                rq_kind = K_ERR;  rq_code = E_BAD_PARAM;  rq_w20 = {24'd0, e_pid};  rq_w24 = {8'd0, e_psym};  rq_aux = e_pv;
                st <= ST_IDLE;
            end else begin
                rq_kind = K_STATE;  rq_code = S_PARAM;  rq_w20 = {24'd0, e_pid};  rq_w24 = p_per ? {8'd0, e_psym} : 16'd0;
                rq_aux = p_v;
                r_buy <= c_buy;  r_sell <= c_sell;  r_newwin <= c_newwin;  r_clipq_b <= c_clipq_b;  r_clipq_s <= c_clipq_s;  r_rq_b <= c_rq_b;  r_rq_s <= c_rq_s;  r_rc_b <= c_rc_b;  r_rc_s <= c_rc_s;
                r_aq <= c_aq;  r_bq <= c_bq;  r_clip <= c_clip;  r_apx <= c_apx;  r_bpx <= c_bpx;  r_rb <= c_rb;  r_rs <= c_rs;  r_tp <= ctp;  r_s <= cs;
                st <= ST_DEC;
            end
        end
        ST_EC: begin   // compares for the next evaluation of a global parameter write
            r_buy <= c_buy;  r_sell <= c_sell;  r_newwin <= c_newwin;  r_clipq_b <= c_clipq_b;  r_clipq_s <= c_clipq_s;  r_rq_b <= c_rq_b;  r_rq_s <= c_rq_s;  r_rc_b <= c_rc_b;  r_rc_s <= c_rc_s;
            r_aq <= c_aq;  r_bq <= c_bq;  r_clip <= c_clip;  r_apx <= c_apx;  r_bpx <= c_bpx;  r_rb <= c_rb;  r_rs <= c_rs;  r_tp <= ctp;  r_s <= cs;
            st <= ST_DEC;
        end
        ST_DEC: if (o_full_hold) ; else begin
            // evaluate(): decide, order, window / token / outstanding, the 0x10 record, the ev beat. Held while
            // the order register is still full (a global parameter write can fire more than one order).
            ev_v <= 1'b1;  ev_code <= d_code;
`ifdef MUT_WIN_ANY
            begin win_ok <= 1'b1;  window <= ms_l;  in_window <= d_inw; end
`else
            if (d_rlog) begin win_ok <= 1'b1;  window <= ms_l;  in_window <= d_inw; end
`endif
            if (d_fire) begin
`ifdef MUT_RATE_NOINC
                in_window <= d_inw;
`else
                in_window <= d_inw + 1'b1;
`endif
                next_token <= d_ntok;
                o_act[r_s] <= 1'b1;  o_tok[r_s] <= next_token;  o_filled[r_s] <= 32'd0;  o_sell[r_s] <= !r_buy;
`ifdef MUT_NOWO
                o_sent[r_s] <= now_q;                     // mutant: the order's send time sampled at DEC, not the event's
`else
                o_sent[r_s] <= now_l;
`endif  o_fv[r_s] <= p_fv[r_s];
                o_valid <= 1'b1;
                o_word <= {r_dep, r_auxv, r_auxv ? r_aux : 32'd0, d_order};
            end
`ifdef MUT_NO_DEDUP
            if (1'b1) begin
`elsif MUT_DEDUP_FIRE
            if (d_code != last_dec[r_s]) begin
`else
            if (d_fire || d_code != last_dec[r_s]) begin
`endif
                last_dec[r_s] <= d_code;
                rq_push = 1'b1;  rq_kind = K_DEC;  rq_code = {12'd0, d_code};  rq_w20 = p_fv[r_s];
                rq_w24 = {d_rside, 6'd0, r_s};  rq_aux = d_rlog ? d_q[31:0] : 32'd0;
                rq_msg = d_fire ? d_order : d_code == D_UNKNOWN ? 256'd0 : d_top;
            end
            ev_mask[r_s] <= 1'b0;
            if ((ev_mask & ~(4'd1 << r_s)) != 4'd0) st <= ST_EC;
            else st <= ST_IDLE;
        end
        ST_OD: begin   // oe_resp(): decide (on the state after this event's timeouts)
            y_pre <= x_pre;  y_pkind <= x_pkind;  y_pcode <= x_pcode;  y_paux <= x_paux;
            y_fill <= x_fill;  y_sell <= x_sell;  y_fv <= x_fv;  y_post <= x_post;
            y_br <= x_bad ? Y_BAD : (x_exec && !x_live && !x_late) ? Y_UNMFILL : (x_late && x_known) ? Y_LATE :
`ifdef MUT_ADONE
                    (!x_live || !x_known) ? Y_UNM : x_exec ? Y_FILL : (e_type == "C" || e_type == "J" || e_type == "A") ? Y_DONE : Y_NONE;
`else
                    (!x_live || !x_known) ? Y_UNM : x_exec ? Y_FILL : (e_type == "C" || e_type == "J") ? Y_DONE : Y_NONE;
`endif
            st <= ST_OE;
        end
        ST_OE: begin   // apply: counters, order state, position / room, the edge product; first record, rest queued
            case (y_br)
                Y_BAD, Y_UNM: n_unmatched <= n_unmatched + 1'b1;
                Y_LATE: begin
                    n_late <= n_late + 1'b1;
`ifndef MUT_LATE_KEEP
                    if (e_type == "C" || e_type == "J" || (x_exec && m_lv == 32'd0)) l_act[e_s] <= 1'b0;
`endif
                end
                Y_FILL: begin
                    o_filled[e_s] <= x_filled;
                    if (m_lv == 32'd0) o_act[e_s] <= 1'b0;
                end
                Y_DONE: o_act[e_s] <= 1'b0;
`ifdef MUT_A_FINAL
                Y_NONE: if (e_type == "A") o_act[e_s] <= 1'b0;    // mutant: a lone 'A' ends the order
`endif
                default: ;
            endcase
            if (y_fill) begin
                pos64[e_s] <= x_np;
`ifndef MUT_ROOM_FILL
                room_b[e_s] <= y_sell ? room_b[e_s] + $signed({32'd0, m_q}) : room_b[e_s] - $signed({32'd0, m_q});
                room_s[e_s] <= y_sell ? room_s[e_s] - $signed({32'd0, m_q}) : room_s[e_s] + $signed({32'd0, m_q});
`endif
                f1 <= 1'b1;  f1_sell <= y_sell;  f1_s <= e_s;  f1_q <= $signed({2'd0, m_q});
                f1_d <= y_sell ? $signed({2'd0, m_px}) - $signed({2'd0, y_fv}) : $signed({2'd0, y_fv}) - $signed({2'd0, m_px});
            end
            q1_v <= 1'b0;  q2_v <= 1'b0;
            q1_w20 <= x_np[31:0];  q1_aux <= m_q;  q2_w20 <= m_tok;  q2_aux <= x_filled;
            if (y_pre) begin
                rq_push = 1'b1;  rq_kind = y_pkind;  rq_code = y_pcode;  rq_w20 = m_tok;  rq_w24 = e_sym16;  rq_aux = y_paux;
                rq_msg = e_m;
                q1_v <= y_fill;  q2_v <= y_post;
                st <= (y_fill || y_post) ? ST_RQ : ST_IDLE;
            end else if (y_fill) begin
                rq_push = 1'b1;  rq_kind = K_STATE;  rq_code = S_POSITION;  rq_w20 = x_np[31:0];  rq_w24 = e_sym16;
                rq_aux = m_q;  rq_msg = e_m;
                q2_v <= y_post;
                st <= y_post ? ST_RQ : ST_IDLE;
            end else st <= ST_IDLE;
        end
        ST_RQ: begin
            rq_push = 1'b1;  rq_w24 = e_sym16;  rq_msg = e_m;  rq_kind = K_STATE;
            if (q1_v) begin
                rq_code = S_POSITION;  rq_w20 = q1_w20;  rq_aux = q1_aux;  q1_v <= 1'b0;
                if (!q2_v) st <= ST_IDLE;
            end else begin
                rq_code = S_DONE;  rq_w20 = q2_w20;  rq_aux = q2_aux;  q2_v <= 1'b0;
                st <= ST_IDLE;
            end
        end
        default: st <= ST_IDLE;
        endcase

        // record register -> FIFO; issued-record count for the take rule
        lp_v <= rq_push;
        if (rq_push) begin
            lp_kind <= rq_kind;  lp_code <= rq_code;  lp_w20 <= rq_w20;  lp_w24 <= rq_w24;  lp_aux <= rq_aux;  lp_msg <= rq_msg;  lp_dg <= e_dg;
        end
        lcnt <= lcnt + rq_push - l_pop;

        if (rst) begin
            st <= ST_IDLE;  o_valid <= 1'b0;  lp_v <= 1'b0;  lcnt <= 5'd0;  ev_v <= 1'b0;
            f1 <= 1'b0;   // (#17 N2) a fill decided in the reset cycle must not reach eb / es after it
`ifndef MUT_RST_EN
            p_en <= 4'd0;
`endif
`ifndef MUT_RST_KNOWN
            known <= 4'd0;
`endif
            tdis <= 4'd0;  kill <= 1'b0;  user <= 16'd100;  rate <= 32'd1;
            ack_ns <= 64'd1000000;  o_act <= 4'd0;  o_sell <= 4'd0;  l_act <= 4'd0;  l_sell <= 4'd0;
            win_ok <= 1'b0;  window <= 64'd0;  in_window <= 32'd0;  next_token <= 32'd1;  last_dep <= 9'd0;
            n_timeouts <= 32'd0;  n_late <= 32'd0;  n_unmatched <= 32'd0;  to_pend <= 4'd0;  ev_mask <= 4'd0;
            q1_v <= 1'b0;  q2_v <= 1'b0;  gap_pend <= 1'b0;
            for (i = 0; i < 4; i = i + 1) begin
                p_fv[i] <= 0; p_edge[i] <= 0; p_lo[i] <= 0; p_hi[i] <= 0; p_clip[i] <= 0; p_maxpos[i] <= 0;
                top[i] <= 0; pos64[i] <= 0; room_b[i] <= 0; room_s[i] <= 0; last_dec[i] <= 0;
                o_tok[i] <= 0; o_filled[i] <= 0; o_fv[i] <= 0; l_tok[i] <= 0; l_fv[i] <= 0; o_sent[i] <= 0;
            end
        end
    end
endmodule
`default_nettype wire
