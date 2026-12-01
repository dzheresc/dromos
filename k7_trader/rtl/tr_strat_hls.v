// The HLS strategy core (hls/strategy, Vitis HLS 2024.2, `strategy`) behind the same ports as
// tr_strat_stub. Generated Verilog: hls/strategy/work/hls/syn/verilog (hls/strategy/run.sh csynth).
// Packing (hls/strategy/README.md): in = {dep, flags, tag, msg} (409), prm = {value, sym, id} (48), both ap_fifo
// (read only while empty_n, so a prm and an in beat in the same cycle go prm first),
// orders = {dep, auxv, aux, msg} (298 in 304), log 512, ev = axis (8 bits, code in [3:0], TREADY tied high).
// The core leaves dgram_id 0 in its log records; the wrapper fills in the dgram id of the input
// message it is processing (the last one it accepted; 0 after a parameter write).
`default_nettype none
module tr_strat_hls (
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
    wire [303:0] ord;
    wire [511:0] lg;
    wire [7:0]   ev_d;
    reg  [15:0]  cur_dg = 16'd0;
    always @(posedge clk) begin
        if (pr_valid & pr_ready) cur_dg <= 16'd0;
        else if (s_valid & s_ready) cur_dg <= s_tag[15:0];
        if (rst) cur_dg <= 16'd0;
    end
    strategy core (
        .ap_clk(clk), .ap_rst_n(~rst),
        .in_r_dout({s_dep, s_flags, s_tag, s_msg}), .in_r_empty_n(s_valid), .in_r_read(s_ready),
        .prm_dout({pr_value, pr_sym, pr_id}), .prm_empty_n(pr_valid), .prm_read(pr_ready),
        .orders_TDATA(ord), .orders_TVALID(o_valid), .orders_TREADY(o_ready),
        .log_TDATA(lg), .log_TVALID(l_valid), .log_TREADY(l_ready),
        .ev_TDATA(ev_d), .ev_TVALID(ev_v), .ev_TREADY(1'b1),
        .now_ns(now_ns), .now_ms(now_ms),
        .pos_o(pos_o), .eb_o(eb_o), .es_o(es_o),
        .n_timeouts(n_timeouts), .n_late(n_late), .n_unmatched(n_unmatched)
    );
    assign o_msg  = ord[255:0];
    assign o_aux  = ord[287:256];
    assign o_auxv = ord[288];
    assign o_dep  = ord[297:289];
    assign ev_code = ev_d[3:0];
    assign l_rec  = {lg[511:128], cur_dg, lg[111:0]};
endmodule
`default_nettype wire
