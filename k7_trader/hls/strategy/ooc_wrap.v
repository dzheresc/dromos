// ooc_wrap.v - OOC timing stand-in around the strategy core: a flop on every core port. It models the shell's
// ap_none level registers and data flops, not its combinational handshakes (empty_n -> read, TREADY; README
// "v0.3 interface"), which only the full shell build times. Only for timing (the handshakes are not functionally
// correct); its own ports are false paths in ooc_impl.tcl.
module ooc_wrap (
  input  wire          clk, rst_n,
  input  wire [399:0]  i_in_d,  input wire i_in_v,  output reg o_in_r,
  input  wire [47:0]   i_prm_d, input wire i_prm_v, output reg o_prm_r,
  output reg  [295:0]  o_ord_d, output reg o_ord_v, input wire i_ord_r,
  output reg  [511:0]  o_log_d, output reg o_log_v, input wire i_log_r,
  output reg  [7:0]    o_ev_d,  output reg o_ev_v,  input wire i_ev_r,
  input  wire [63:0]   i_now_ns, i_now_ms,
  output reg  [127:0]  o_pos, output reg [255:0] o_eb, o_es,
  output reg  [31:0]   o_nto, o_nlate, o_nunm
);
  reg [399:0] in_d; reg in_v; reg [47:0] prm_d; reg prm_v; reg ord_r, log_r, ev_r, rst_q;
  reg [63:0] now_ns, now_ms;
  wire in_r, prm_r, ord_v, log_v, ev_v;
  wire [295:0] ord_d; wire [511:0] log_d; wire [7:0] ev_d;
  wire [127:0] pos; wire [255:0] eb, es; wire [31:0] nto, nlate, nunm;
  always @(posedge clk) begin
    in_d <= i_in_d; in_v <= i_in_v; prm_d <= i_prm_d; prm_v <= i_prm_v;
    ord_r <= i_ord_r; log_r <= i_log_r; ev_r <= i_ev_r; rst_q <= rst_n;
    now_ns <= i_now_ns; now_ms <= i_now_ms;
    o_in_r <= in_r; o_prm_r <= prm_r;
    o_ord_d <= ord_d; o_ord_v <= ord_v; o_log_d <= log_d; o_log_v <= log_v; o_ev_d <= ev_d; o_ev_v <= ev_v;
    o_pos <= pos; o_eb <= eb; o_es <= es; o_nto <= nto; o_nlate <= nlate; o_nunm <= nunm;
  end
  strategy core (
    .ap_clk(clk), .ap_rst_n(rst_q),
    .in_r_dout(in_d), .in_r_empty_n(in_v), .in_r_read(in_r),
    .prm_dout(prm_d), .prm_empty_n(prm_v), .prm_read(prm_r),
    .orders_TDATA(ord_d), .orders_TVALID(ord_v), .orders_TREADY(ord_r),
    .log_TDATA(log_d), .log_TVALID(log_v), .log_TREADY(log_r),
    .ev_TDATA(ev_d), .ev_TVALID(ev_v), .ev_TREADY(ev_r),
    .now_ns(now_ns), .now_ms(now_ms),
    .pos_o(pos), .eb_o(eb), .es_o(es), .n_timeouts(nto), .n_late(nlate), .n_unmatched(nunm));
endmodule
