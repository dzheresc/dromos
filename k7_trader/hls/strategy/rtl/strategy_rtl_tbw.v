// Test wrapper: the RTL strategy core (k7_trader/rtl/tr_strat_core.v) behind the HLS core's port names, as module
// `strategy`, so tb_rtl.sv (and any bench written against the HLS RTL) runs on it unchanged. Not for synthesis.
// - in / prm: ap_fifo (dout, empty_n, read); orders / log / ev: axis.
// - log records: dgram id cleared (the HLS core leaves it 0; tr_strat_core writes the event's id there).
// - ap_CS_fsm[0]: the core is idle (tb_rtl's OCC measure reads the HLS FSM's idle state bit).
`default_nettype none
module strategy (
    input  wire         ap_clk, ap_rst_n,
    input  wire [408:0] in_r_dout,
    input  wire         in_r_empty_n,
    output wire         in_r_read,
    input  wire [47:0]  prm_dout,
    input  wire         prm_empty_n,
    output wire         prm_read,
    output wire [303:0] orders_TDATA,
    output wire         orders_TVALID,
    input  wire         orders_TREADY,
    output wire [511:0] log_TDATA,
    output wire         log_TVALID,
    input  wire         log_TREADY,
    output wire [7:0]   ev_TDATA,
    output wire         ev_TVALID,
    input  wire         ev_TREADY,
    input  wire [63:0]  now_ns, now_ms,
    output wire [127:0] pos_o,
    output wire [255:0] eb_o, es_o,
    output wire [31:0]  n_timeouts, n_late, n_unmatched
);
    wire s_rdy, p_rdy;
    wire [297:0] ow;  wire [511:0] lg;  wire [3:0] evc;  wire idle;
    tr_strat_core core (
        .clk(ap_clk), .rst(~ap_rst_n),
        .s_valid(in_r_empty_n), .s_ready(s_rdy), .s_msg(in_r_dout[255:0]), .s_tag(in_r_dout[383:256]),
        .s_flags(in_r_dout[399:384]), .s_dep(in_r_dout[408:400]),
        .pr_valid(prm_empty_n), .pr_ready(p_rdy), .pr_id(prm_dout[7:0]), .pr_sym(prm_dout[15:8]),
        .pr_value(prm_dout[47:16]),
        .o_valid(orders_TVALID), .o_ready(orders_TREADY), .o_word(ow),
        .l_valid(log_TVALID), .l_ready(log_TREADY), .l_rec(lg),
        .ev_v(ev_TVALID), .ev_code(evc), .now_ns(now_ns), .now_ms(now_ms),
        .pos_o(pos_o), .eb_o(eb_o), .es_o(es_o), .n_timeouts(n_timeouts), .n_late(n_late), .n_unmatched(n_unmatched),
        .idle(idle));
    assign orders_TDATA = {6'd0, ow};
    assign log_TDATA = {lg[511:128], 16'd0, lg[111:0]};
    assign ev_TDATA = {4'd0, evc};
    wire [0:0] ap_CS_fsm = idle;
    // ap_fifo read strobes: only with data (the core's ready is not gated by valid)
    assign in_r_read = s_rdy & in_r_empty_n;
    assign prm_read  = p_rdy & prm_empty_n;
endmodule
`default_nettype wire
