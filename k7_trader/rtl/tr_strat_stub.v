// Strategy core STUB for k7_trader (tx_clk). Placeholder for the HLS `strategy` core, with the
// same stream interface (k7_trader/README.md "Strategy core interface"):
//   in   s_msg[255:0] + s_tag[127:0] + s_flags[15:0], valid/ready
//        tag = {rx_ts_cycles[63:0], peer_ip[31:0], peer_port[15:0], dgram_id[15:0]}
//        flags: [0] MD (else OE response) [1] first msg of its datagram [2] last [3] seq gap
//               before this datagram [4] epoch change [5] snapshot [15:8] epoch
//               ([3]/[4] are only set on the first message)
//   out  orders o_msg[255:0] + o_aux[31:0] (rx_ts[31:0] of the causing 'Q') + o_auxv, valid/ready
//   out  log records l_rec[511:0] (ts, component and log seq are filled in by the shell), valid/ready;
//        a 0x10 decision is logged only when it fires or its reason changed for that symbol
//   out  ev_v / ev_code: one pulse per evaluation with its decision code, counted by the shell
//   params (levels, tx_clk): per symbol fv, edge, clip (0 = disabled), max_pos, enable; kill, user,
//        rate, ack_timeout_us (the shell's register copies)
//   in   parameter writes pr_id[7:0] / pr_sym[7:0] / pr_value[31:0], valid/ready, one per register
//        write (ids 1 fv, 2 edge, 3 clip, 4 max_pos, 5 enable, 16 kill, 17 user, 18 rate,
//        19 ack_timeout_us; sym 0 for globals); the real core keeps its own copy from these
//   in   now_ns, now_ms (levels): protocol time, ns = cycles*32/5 and floor(ns / 1e6)
//   out  pos_o[32s +: 32] (s32), eb_o / es_o[64s +: 64] (s64): position and realised edge per
//        symbol, sum (fv - px) * qty of buy fills / (px - fv) * qty of sell fills
// What the stub does: the fair-value rule of architecture.md with clip and max_pos, the position
// from 'E' responses, tops marked unknown on a gap / epoch change, re-evaluation on parameter
// writes (per-symbol: that symbol; global: all four, ascending) and the model's decision priority
// (unknown > kill > disabled > edge > position limit > fired), so ev codes compare with the core.
// Not done here, the HLS core is the reference for them: the rate limit, the one-outstanding-
// order-per-symbol limit and the ack timeout (codes RATE / OUTSTANDING never come from the stub).
// One message at a time: accept, decide (3 pipeline cycles), hand out the outputs, then the next.
`default_nettype none
module tr_strat_stub (
    input  wire         clk, rst,
    input  wire         s_valid,
    output wire         s_ready,
    input  wire [255:0] s_msg,
    input  wire [127:0] s_tag,
    input  wire [15:0]  s_flags,
    input  wire [8:0]   s_dep,           // FCS speculation dependency of the input (tr_spec)
    output reg          o_valid = 1'b0,
    input  wire         o_ready,
    output reg  [255:0] o_msg,
    output reg  [31:0]  o_aux,
    output reg          o_auxv,
    output reg  [8:0]   o_dep = 9'd0,     // the dep of the last MD input taken (as the HLS core)
    output reg          l_valid = 1'b0,
    input  wire         l_ready,
    output reg  [511:0] l_rec,
    output reg          ev_v = 1'b0,         // one pulse per evaluation
    output reg  [3:0]   ev_code = 4'd0,      //   its decision code (1..8)
    input  wire [127:0] p_fv, p_edge, p_clip, p_maxpos,   // symbol s at [32s +: 32]
    input  wire [3:0]   p_en,
    input  wire         p_kill,
    input  wire [15:0]  p_user,
    input  wire [31:0]  p_rate,          // max orders per fixed 1 ms window; 0 blocks all
    input  wire [31:0]  p_ack_to,        // ack_timeout_us: outstanding order with no final response
    input  wire         pr_valid,
    output wire         pr_ready,
    input  wire [7:0]   pr_id, pr_sym,
    input  wire [31:0]  pr_value,
    input  wire [63:0]  now_ns, now_ms,
    output wire [127:0] pos_o,
    output wire [255:0] eb_o, es_o,
    output wire [31:0]  n_timeouts, n_late, n_unmatched   // counters for the 0x40 stats (stub: 0)
);
    assign n_timeouts = 32'd0;  assign n_late = 32'd0;  assign n_unmatched = 32'd0;
    `include "tr_defs.vh"

    reg [3:0]   known = 4'd0;
    reg [3:0]   bv = 4'd0, av = 4'd0;
    reg [31:0]  bpx [0:3], bqty [0:3], apx [0:3], aqty [0:3];
    reg signed [31:0] pos [0:3];
    reg [31:0]  token = 32'd1;
    integer i;
    initial for (i = 0; i < 4; i = i + 1) begin
        bpx[i] = 0; bqty[i] = 0; apx[i] = 0; aqty[i] = 0; pos[i] = 0;
    end

    localparam ST_IDLE = 3'd0, ST_EVAL = 3'd1, ST_OUT = 3'd2, ST_EV2 = 3'd3, ST_EV3 = 3'd4;
    reg [2:0]   st = ST_IDLE;
    reg [255:0] m;
    reg [127:0] tg;
    reg [15:0]  fl;
    reg         from_pw = 1'b0;
    reg  [8:0]  last_dep = 9'd0;
    reg [1:0]   pw_sym = 2'd0;
    reg         pw_all = 1'b0;       // a global write: evaluate symbols 0..3 in turn (as the model)

    assign s_ready  = (st == ST_IDLE) && !pr_valid;
    assign pr_ready = (st == ST_IDLE);
    reg signed [63:0] eb [0:3], es [0:3];
    initial for (i = 0; i < 4; i = i + 1) begin eb[i] = 0; es[i] = 0; end
    genvar g;
    generate for (g = 0; g < 4; g = g + 1) begin : o
        assign pos_o[32*g +: 32] = pos[g];
        assign eb_o[64*g +: 64] = eb[g];
        assign es_o[64*g +: 64] = es[g];
    end endgenerate
    // realised edge of a fill, two cycles behind (DSP multiply)
    reg               f1 = 1'b0, f2 = 1'b0, f_buy = 1'b0, f2_buy = 1'b0;
    reg [1:0]         f_s = 2'd0, f2_s = 2'd0;
    reg signed [32:0] f_d = 0;
    reg [31:0]        f_q = 0;
    reg signed [63:0] f_p = 0;

    wire [7:0]  m_type = m[7:0];
    wire [15:0] m_sym  = m[47:32];
    wire        is_q   = fl[0] && m_type == "Q" && m_sym < 16'd4;
    wire        is_e   = ~fl[0] && m_type == "E" && m_sym < 16'd4;
    wire [1:0]  s      = from_pw ? pw_sym : m_sym[1:0];

    // the rule for symbol s, on the top as it is after this message
    wire        t_bv  = is_q & ~from_pw ? m[8]  : bv[s];
    wire        t_av  = is_q & ~from_pw ? m[9]  : av[s];
    wire [31:0] t_bpx = is_q & ~from_pw ? m[95:64]   : bpx[s];
    wire [31:0] t_bq  = is_q & ~from_pw ? m[127:96]  : bqty[s];
    wire [31:0] t_apx = is_q & ~from_pw ? m[159:128] : apx[s];
    wire [31:0] t_aq  = is_q & ~from_pw ? m[191:160] : aqty[s];
    wire        t_known = (is_q & ~from_pw) | (known[s] & ~(~from_pw & fl[0] & fl[1] & (fl[3] | fl[4])));
    wire [31:0] fv = p_fv[32*s +: 32], edg = p_edge[32*s +: 32], clip = p_clip[32*s +: 32],
                mp = p_maxpos[32*s +: 32];
    wire signed [33:0] ps = {{2{pos[s][31]}}, pos[s]};
    wire signed [33:0] room_b = $signed({2'b00, mp}) - ps;      // can still buy
    wire signed [33:0] room_s = $signed({2'b00, mp}) + ps;      // can still sell
    function [31:0] min3(input [31:0] a, input [31:0] b, input [33:0] c);
        reg [31:0] x; begin
            x = (a < b) ? a : b;
            min3 = ($signed(c) <= 0) ? 32'd0 : (c[33:32] != 2'b00 || x < c[31:0]) ? x : c[31:0];
        end
    endfunction

    // pipeline for timing (6.2 ns): EVAL registers the operands, EV2 compares, EV3 decides
    reg         r_bv, r_av, r_known, r_dis, r_kill;
    reg [31:0]  r_bpx, r_bq, r_apx, r_aq, r_fv, r_edg, r_clip;
    reg [33:0]  r_rb, r_rs;
    reg [1:0]   r_s;
    reg         k_buy, k_sell;
    reg [31:0]  k_qb, k_qs;

    reg [15:0]  code;
    reg [31:0]  qty, px;
    reg [7:0]   side;
    always @* begin
        qty = 32'd0;  px = 32'd0;  side = "B";
        // the model's priority: top unknown, kill, disabled (enable 0 or clip 0), then the rule
        if (!r_known)        code = D_UNKNOWN;
        else if (r_kill)     code = D_KILL;
        else if (r_dis)      code = D_DISABLED;
        else if (k_buy) begin
            side = "B";  px = r_apx;  qty = k_qb;  code = (k_qb == 32'd0) ? D_POS_LIMIT : D_FIRED;
        end else if (k_sell) begin
            side = "S";  px = r_bpx;  qty = k_qs;  code = (k_qs == 32'd0) ? D_POS_LIMIT : D_FIRED;
        end else             code = D_EDGE;
    end
    wire [255:0] order = {96'd0, qty, px, token, p_user, 14'd0, r_s, 8'd0, 8'd1, side, "O"};
    wire [255:0] q_used = {64'd0, r_aq, r_apx, r_bq, r_bpx, 16'd0, 14'd0, r_s, 16'd0, 6'd0, r_av, r_bv, "Q"};

    reg [3:0] last_code [0:3];
    initial for (i = 0; i < 4; i = i + 1) last_code[i] = 4'd0;
    always @(posedge clk) begin
        ev_v <= 1'b0;
        f2 <= f1;  f2_buy <= f_buy;  f2_s <= f_s;  f1 <= 1'b0;
        if (f1) f_p <= f_d * $signed({1'b0, f_q});
        if (f2) begin
            if (f2_buy) eb[f2_s] <= eb[f2_s] + f_p;
            else        es[f2_s] <= es[f2_s] + f_p;
        end
        if (o_valid & o_ready) o_valid <= 1'b0;
        if (l_valid & l_ready) l_valid <= 1'b0;
        case (st)
            ST_IDLE:
                if (pr_valid) begin
                    // a per-symbol parameter write re-evaluates that symbol, a global one (kill, user,
                    // rate, ack timeout) every symbol in ascending order, as the model; the values are
                    // read from the shell's copies, which are already updated
                    if (pr_sym < 8'd4 && pr_id >= 8'd1 && pr_id <= 8'd5) begin
                        from_pw <= 1'b1;  pw_all <= 1'b0;  pw_sym <= pr_sym[1:0];  st <= ST_EVAL;
                    end else if (pr_id >= 8'd16 && pr_id <= 8'd19) begin
                        from_pw <= 1'b1;  pw_all <= 1'b1;  pw_sym <= 2'd0;  st <= ST_EVAL;
                    end
                end else if (s_valid) begin
                    from_pw <= 1'b0;
                    m <= s_msg;  tg <= s_tag;  fl <= s_flags;
                    if (s_flags[0]) last_dep <= s_dep;
                    st <= ST_EVAL;
                end
            ST_EVAL: begin
                if (~from_pw & fl[0] & fl[1] & (fl[3] | fl[4])) known <= 4'd0;
                if (is_q & ~from_pw) begin
                    known[s] <= 1'b1;  bv[s] <= m[8];  av[s] <= m[9];
                    bpx[s] <= m[95:64];  bqty[s] <= m[127:96];  apx[s] <= m[159:128];  aqty[s] <= m[191:160];
                end
                if (is_e & ~from_pw) begin
                    pos[s] <= (m[15:8] == "B") ? pos[s] + $signed(m[159:128]) : pos[s] - $signed(m[159:128]);
                    f1 <= 1'b1;  f_buy <= m[15:8] == "B";  f_s <= s;  f_q <= m[159:128];
                    f_d <= (m[15:8] == "B") ? $signed({1'b0, fv}) - $signed({1'b0, m[127:96]})
                                            : $signed({1'b0, m[127:96]}) - $signed({1'b0, fv});
                    l_valid <= 1'b1;
                    // peer_ip = new position, peer_port = symbol, aux = fill qty (as the model)
                    l_rec <= lrec(64'd0, K_STATE, S_POSITION, tg[15:0],
                                  (m[15:8] == "B") ? pos[s] + m[159:128] : pos[s] - m[159:128],
                                  {14'd0, s}, m[159:128], m);
                    st <= ST_OUT;
                end else if (from_pw | is_q) begin
                    r_bv <= t_bv;  r_av <= t_av;  r_bpx <= t_bpx;  r_bq <= t_bq;  r_apx <= t_apx;  r_aq <= t_aq;
                    r_known <= t_known;  r_dis <= !p_en[s] || clip == 32'd0;  r_kill <= p_kill;
                    r_fv <= fv;  r_edg <= edg;  r_clip <= clip;  r_rb <= room_b;  r_rs <= room_s;  r_s <= s;
                    st <= ST_EV2;
                end else st <= ST_IDLE;
            end
            ST_EV2: begin
                k_buy  <= r_av && ({1'b0, r_apx} + {1'b0, r_edg} <= {1'b0, r_fv});
                k_sell <= r_bv && ({1'b0, r_bpx} >= {1'b0, r_fv} + {1'b0, r_edg});
                k_qb   <= min3(r_aq, r_clip, r_rb);
                k_qs   <= min3(r_bq, r_clip, r_rs);
                st <= ST_EV3;
            end
            ST_EV3: begin
                begin
                    // a decision is logged when it fires or its reason differs from the last
                    // one logged for this symbol; every evaluation is counted (ev_v / ev_code)
                    ev_v <= 1'b1;  ev_code <= code[3:0];
                    l_valid <= (code == D_FIRED) || (code[3:0] != last_code[r_s]);
                    last_code[r_s] <= code[3:0];
                    // peer_ip = fv, peer_port = side << 8 | symbol (fired / position limit) or symbol,
                    // aux = qty, msg = the order (fired), 0 (top unknown) or the top used
                    l_rec <= lrec(64'd0, K_DECISION, code, from_pw ? 16'd0 : tg[15:0], r_fv,
                                  (code == D_FIRED || code == D_POS_LIMIT) ? {side, 6'd0, r_s} : {14'd0, r_s},
                                  qty, code == D_FIRED ? order : code == D_UNKNOWN ? 256'd0 : q_used);
                    if (code == D_FIRED) begin
                        o_valid <= 1'b1;  o_msg <= order;
                        o_aux <= tg[95:64];  o_auxv <= ~from_pw;  o_dep <= last_dep;
                        token <= token + 1'b1;
                    end
                    st <= ST_OUT;
                end
            end
            ST_OUT: if (~(o_valid & ~o_ready) & ~(l_valid & ~l_ready)) begin
                if (from_pw & pw_all & (pw_sym != 2'd3)) begin pw_sym <= pw_sym + 1'b1;  st <= ST_EVAL; end
                else st <= ST_IDLE;
            end
            default: st <= ST_IDLE;
        endcase
        if (rst) begin
            st <= ST_IDLE;  o_valid <= 1'b0;  l_valid <= 1'b0;  known <= 4'd0;  pw_all <= 1'b0;  f1 <= 1'b0;  f2 <= 1'b0;
            token <= 32'd1;  last_dep <= 9'd0;
            for (i = 0; i < 4; i = i + 1) begin pos[i] <= 0; eb[i] <= 0; es[i] <= 0; end
        end
    end
endmodule
`default_nettype wire
