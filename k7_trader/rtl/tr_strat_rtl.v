`timescale 1ns / 1ps
// The hand-written RTL strategy core (tr_strat_core.v) behind the same ports as tr_strat_hls / tr_strat_stub
// (tr_shell HLS_CORE = 2). Bit-exact with the HLS core. The core itself writes each log record's dgram id (the
// id of the input that caused it, 0 for a parameter write), which tr_strat_hls adds outside the HLS core.
`default_nettype none
module tr_strat_rtl (
    input  wire         clk, rst,
    input  wire         s_valid,
    output wire         s_ready,
    input  wire [255:0] s_msg,
    input  wire [127:0] s_tag,
    input  wire [15:0]  s_flags,
    input  wire [8:0]   s_dep,
    output wire         o_valid,
    input  wire         o_ready,
    output wire [255:0] o_msg,
    output wire [31:0]  o_aux,
    output wire         o_auxv,
    output wire [8:0]   o_dep,
    output wire         l_valid,
    input  wire         l_ready,
    output wire [511:0] l_rec,
    output wire         ev_v,
    output wire [3:0]   ev_code,
    input  wire [127:0] p_fv, p_edge, p_clip, p_maxpos,     // (unused: the core keeps its own copy)
    input  wire [3:0]   p_en,
    input  wire         p_kill,
    input  wire [15:0]  p_user,
    input  wire [31:0]  p_rate,
    input  wire [31:0]  p_ack_to,
    input  wire         pr_valid,
    output wire         pr_ready,
    input  wire [7:0]   pr_id, pr_sym,
    input  wire [31:0]  pr_value,
    input  wire [63:0]  now_ns, now_ms,
    output wire [127:0] pos_o,
    output wire [255:0] eb_o, es_o,
    output wire [31:0]  n_timeouts, n_late, n_unmatched
);
    wire [297:0] ow;
    wire [511:0] lg;
    tr_strat_core core (
        .clk(clk), .rst(rst),
        .s_valid(s_valid), .s_ready(s_ready), .s_msg(s_msg), .s_tag(s_tag), .s_flags(s_flags), .s_dep(s_dep),
        .pr_valid(pr_valid), .pr_ready(pr_ready), .pr_id(pr_id), .pr_sym(pr_sym), .pr_value(pr_value),
        .o_valid(o_valid), .o_ready(o_ready), .o_word(ow),
        .l_valid(l_valid), .l_ready(l_ready), .l_rec(lg),
        .ev_v(ev_v), .ev_code(ev_code), .now_ns(now_ns), .now_ms(now_ms),
        .pos_o(pos_o), .eb_o(eb_o), .es_o(es_o), .n_timeouts(n_timeouts), .n_late(n_late), .n_unmatched(n_unmatched),
        .idle());
    assign o_msg  = ow[255:0];
    assign o_aux  = ow[287:256];
    assign o_auxv = ow[288];
    assign o_dep  = ow[297:289];
    assign l_rec  = lg;
endmodule
`default_nettype wire
