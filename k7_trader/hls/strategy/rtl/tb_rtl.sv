// tb_rtl.sv - checks the DEPLOYED ap_ctrl_none RTL of the strategy core (work/hls/syn/verilog) against the golden
// model's expected outputs. The vectors come from the C TB (ST_VEC=file ./run.sh csim): per event the input (param
// beat or input word) with now_ns / now_ms, then the expected orders, log records, evaluation counts per code and
// status outputs. Co-sim only covers the ap_ctrl_hs variant, so this is the deployed check.
//
// Two modes:
// - default ("isolated"): each event alone (set now_*, offer the beat until taken, collect every output beat for WIN
//   cycles), compared event by event.
// - +stress: back-to-back events (the next beat is offered the cycle after the previous one is taken), random
//   backpressure on orders and log TREADY (seeded, ~30 % low), and a param beat with the following input word
//   offered in the same cycle (the core takes the param first, which is the vector order). Outputs are compared as
//   whole streams (every order and every log record in order), the ev counts per code in total, the status outputs
//   at the end. This is where cross-event stale values would show.
`timescale 1ns/1ps
module tb_rtl;
  localparam WIN = 120;
  reg clk = 0, rst_n = 0;
  always #3.1 clk = ~clk;
  reg  [399:0] in_d = 0; reg in_v = 0; wire in_rd;
  reg  [47:0]  prm_d = 0; reg prm_v = 0; wire prm_r;
  wire [295:0] ord_d; wire ord_v; wire [511:0] log_d; wire log_v; wire [7:0] ev_d; wire ev_v;
  reg  ord_r = 1, log_r = 1;
  reg  [63:0]  now_ns = 0, now_ms = 0;
  wire [127:0] pos; wire [255:0] eb, es; wire [31:0] nto, nlate, nunm;
  strategy dut (
    .ap_clk(clk), .ap_rst_n(rst_n),
    .in_r_dout(in_d), .in_r_empty_n(in_v), .in_r_read(in_rd),
    .prm_dout(prm_d), .prm_empty_n(prm_v), .prm_read(prm_r),
    .orders_TDATA(ord_d), .orders_TVALID(ord_v), .orders_TREADY(ord_r),
    .log_TDATA(log_d), .log_TVALID(log_v), .log_TREADY(log_r),
    .ev_TDATA(ev_d), .ev_TVALID(ev_v), .ev_TREADY(1'b1),
    .now_ns(now_ns), .now_ms(now_ms),
    .pos_o(pos), .eb_o(eb), .es_o(es), .n_timeouts(nto), .n_late(nlate), .n_unmatched(nunm));

  // ---- the whole vector file, in memory ----
  localparam MAXE = 40000, MAXO = 8000, MAXL = 120000;
  reg         e_isp [0:MAXE-1];
  reg [63:0]  e_ns  [0:MAXE-1], e_ms [0:MAXE-1];
  reg [399:0] e_w   [0:MAXE-1];
  integer     e_o0 [0:MAXE-1], e_no [0:MAXE-1], e_l0 [0:MAXE-1], e_nl [0:MAXE-1];
  integer     e_ev [0:MAXE-1][1:8];
  reg [288:0] xo [0:MAXO-1]; reg [511:0] xl [0:MAXL-1];
  reg [127:0] s_pos [0:MAXE-1]; reg [255:0] s_eb [0:MAXE-1], s_es [0:MAXE-1];
  reg [31:0]  s_nto [0:MAXE-1], s_nlate [0:MAXE-1], s_nunm [0:MAXE-1];
  integer ne = 0, nxo = 0, nxl = 0;
  reg [31:0] tok0 = 0; reg tok0_v = 0;

  // ---- collected output beats (handshake = TVALID & TREADY) ----
  reg [288:0] go [0:MAXO-1]; reg [511:0] gl [0:MAXL-1];
  integer ngo = 0, ngl = 0; integer ev_got [0:15];
  always @(posedge clk) if (rst_n) begin
    if (ord_v && ord_r) begin if (ngo < MAXO) go[ngo] = ord_d[288:0]; ngo = ngo + 1; end
    if (log_v && log_r) begin if (ngl < MAXL) gl[ngl] = log_d; ngl = ngl + 1; end
    if (ev_v) ev_got[ev_d[3:0]] = ev_got[ev_d[3:0]] + 1;
  end

  integer stress = 0, seed = 1, dbg = 0, dcyc = 0;
  always @(posedge clk) if (dbg && dcyc < 4000) begin  // +dbg: the first handshakes, cycle by cycle
    dcyc = dcyc + 1;
    if (prm_v || in_v || in_rd || prm_r)
      $display("%t prm_v %b prm_r %b in_v %b in_rd %b", $time, prm_v, prm_r, in_v, in_rd);
  end
  integer nobp = 0, nosim = 0, longbp = 0, bp_left = 0, bp_hold = 0;
  always @(negedge clk) if (stress && !nobp) begin  // random backpressure on orders and log
    if (longbp) begin
      // +longbp: orders TREADY held low for long stretches (50..800 cycles), and log TREADY too (independently)
      if (bp_left == 0) begin bp_left = 50 + $urandom(seed) % 750; seed = seed + 1; bp_hold = ($urandom(seed) % 2); seed = seed + 1; end
      bp_left = bp_left - 1;
      ord_r = !bp_hold;
      log_r = ($urandom(seed) % 100) >= (bp_hold ? 90 : 20); seed = seed + 1;
    end else begin
      ord_r = ($urandom(seed) % 10) >= 3; seed = seed + 1;
      log_r = ($urandom(seed) % 10) >= 3; seed = seed + 1;
    end
  end

  // ---- latency (isolated mode only; reported, not checked) ----
  // lat: cycles from the read handshake edge of an input that fires to the edge that raises orders_TVALID.
  // occ: cycles from the read handshake edge to the edge where the FSM is back in its idle state 1 (state 2 reads,
  // so back-to-back events are occ + 1 cycles apart), per class: 0 param, 1 'Q' that fires, 2 'Q' that does not,
  // 3 other MD ('A'/'X'/'E'...), 4 OE response.
  realtime t_rd; integer lat_pend = 0, occ_pend = 0, cls = 0, x;
  integer l_n = 0, l_min = 1 << 30, l_max = 0, l_sum = 0;
  integer o_n [0:4], o_min [0:4], o_max [0:4], o_sum [0:4];
  initial for (x = 0; x < 5; x = x + 1) begin o_n[x] = 0; o_min[x] = 1 << 30; o_max[x] = 0; o_sum[x] = 0; end
  always @(negedge clk) if (!stress) begin
    if (lat_pend && ord_v) begin
      x = $rtoi(($realtime - 3.1 - t_rd) / 6.2 + 0.5); lat_pend = 0;
      l_n = l_n + 1; l_sum = l_sum + x; if (x < l_min) l_min = x; if (x > l_max) l_max = x;
    end
    if (occ_pend && dut.ap_CS_fsm[0]) begin
      x = $rtoi(($realtime - 3.1 - t_rd) / 6.2 + 0.5); occ_pend = 0;
      o_n[cls] = o_n[cls] + 1; o_sum[cls] = o_sum[cls] + x; if (x < o_min[cls]) o_min[cls] = x; if (x > o_max[cls]) o_max[cls] = x;
    end
  end
  task report_latency;
    begin
      if (l_n) $display("LAT read->order TVALID: n %0d min %0d max %0d mean %0.2f cycles", l_n, l_min, l_max, 1.0 * l_sum / l_n);
      for (x = 0; x < 5; x = x + 1) if (o_n[x])
        $display("OCC %s: n %0d min %0d max %0d mean %0.2f cycles", x == 0 ? "param   " : x == 1 ? "Q fires " :
                 x == 2 ? "Q no fire" : x == 3 ? "other MD" : "OE resp ", o_n[x], o_min[x], o_max[x], 1.0 * o_sum[x] / o_n[x]);
    end
  endtask

  integer fd, r, i, k, e, errors = 0;
  reg [8*64-1:0] vecfile;
  reg [8*2-1:0] tok;
  reg [63:0] tns, tms; reg [399:0] w; reg [47:0] p;
  reg [288:0] o; reg [511:0] l; integer c [1:8];
  integer ev_exp [1:8]; integer o_base, l_base;

  task load_vectors;
    begin
      if (!$value$plusargs("vec=%s", vecfile)) vecfile = "vectors.txt";
      fd = $fopen(vecfile, "r");
      if (fd == 0) begin $display("FAIL: no vectors.txt"); $finish; end
      while (!$feof(fd)) begin
        r = $fscanf(fd, " %s", tok);
        if (r != 1) break;
        if (tok == "N") begin r = $fscanf(fd, " %h", tok0); tok0_v = 1; continue; end   // ST_TOK0: preset next_token
        e_isp[ne] = tok == "P";
        r = $fscanf(fd, " %h %h %h", tns, tms, w);
        e_ns[ne] = tns; e_ms[ne] = tms; e_w[ne] = w;
        e_o0[ne] = nxo; e_l0[ne] = nxl; e_no[ne] = 0; e_nl[ne] = 0;
        for (k = 1; k <= 8; k = k + 1) e_ev[ne][k] = 0;
        forever begin
          r = $fscanf(fd, " %s", tok);
          if (tok == "X") break;
          else if (tok == "O") begin r = $fscanf(fd, " %h", o); xo[nxo] = o; nxo = nxo + 1; e_no[ne] = e_no[ne] + 1; end
          else if (tok == "L") begin r = $fscanf(fd, " %h", l); xl[nxl] = l; nxl = nxl + 1; e_nl[ne] = e_nl[ne] + 1; end
          else if (tok == "V") begin r = $fscanf(fd, " %h %h %h %h %h %h %h %h", c[1], c[2], c[3], c[4], c[5], c[6], c[7], c[8]);
            for (k = 1; k <= 8; k = k + 1) e_ev[ne][k] = c[k]; end
          else if (tok == "S") r = $fscanf(fd, " %h %h %h %h %h %h", s_pos[ne], s_eb[ne], s_es[ne], s_nto[ne], s_nlate[ne], s_nunm[ne]);
        end
        ne = ne + 1;
        if (ne >= MAXE) break;
      end
      // the arrays are fixed-size: entries past a cap would be dropped and then compare as X !== X (equal), so a
      // run that outgrows them must fail rather than pass unchecked (raise MAXE / MAXO / MAXL with ST_N)
      if (ne >= MAXE || nxo > MAXO || nxl > MAXL) begin
        $display("FAIL: vectors exceed the TB arrays (events %0d/%0d, orders %0d/%0d, logs %0d/%0d)", ne, MAXE, nxo, MAXO,
                 nxl, MAXL);
        $finish;
      end
    end
  endtask

  task check_caps;  // the DUT side: more beats than the arrays hold cannot be checked either
    if (ngo > MAXO || ngl > MAXL) begin
      $display("FAIL: DUT output exceeds the TB arrays (orders %0d/%0d, logs %0d/%0d)", ngo, MAXO, ngl, MAXL);
      $finish;
    end
  endtask

  task check_status(input integer ei);
    if (pos !== s_pos[ei] || eb !== s_eb[ei] || es !== s_es[ei] || nto !== s_nto[ei] || nlate !== s_nlate[ei] ||
        nunm !== s_nunm[ei]) begin
      $display("MISMATCH after event %0d: status outputs pos %h/%h", ei, pos, s_pos[ei]); errors = errors + 1;
    end
  endtask

  initial begin
    stress = $test$plusargs("stress");
    dbg = $test$plusargs("dbg");
    nobp = $test$plusargs("nobp"); longbp = $test$plusargs("longbp"); nosim = $test$plusargs("nosim");  // debugging aids: switch one stressor off
    if ($value$plusargs("seed=%d", seed)) ;
    load_vectors;
    for (k = 0; k < 16; k = k + 1) ev_got[k] = 0;
    repeat (10) @(posedge clk); rst_n = 1; repeat (10) @(posedge clk);
    // ST_TOK0 vectors: the core's next order token, as the C TB set it in the core and the model
`ifdef HAND
    if (tok0_v) dut.core.next_token = tok0;
`else
    if (tok0_v) dut.next_token = tok0;
`endif
    if (!stress) begin
      // ---- isolated: event by event ----
      for (e = 0; e < ne; e = e + 1) begin
        now_ns = e_ns[e]; now_ms = e_ms[e];
        repeat (3) @(posedge clk);
        o_base = ngo; l_base = ngl; for (k = 1; k <= 8; k = k + 1) ev_exp[k] = ev_got[k];
        @(negedge clk);
        if (e_isp[e]) begin prm_d = e_w[e][47:0]; prm_v = 1; end else begin in_d = e_w[e]; in_v = 1; end
        @(posedge clk);
        while (!(e_isp[e] ? prm_r : in_rd)) @(posedge clk);
        t_rd = $realtime; occ_pend = 1; lat_pend = !e_isp[e] && e_no[e] > 0;
        cls = e_isp[e] ? 0 : !e_w[e][384] ? 4 : e_w[e][7:0] != "Q" ? 3 : e_no[e] > 0 ? 1 : 2;
        @(negedge clk); prm_v = 0; in_v = 0;
        repeat (WIN) @(posedge clk);
        if (ngo - o_base != e_no[e] || ngl - l_base != e_nl[e]) begin
          $display("MISMATCH event %0d (%s): orders %0d/%0d logs %0d/%0d (dut/model)", e, e_isp[e] ? "param" : "input",
                   ngo - o_base, e_no[e], ngl - l_base, e_nl[e]);
          errors = errors + 1;
        end else begin
          for (i = 0; i < e_no[e]; i = i + 1) if (go[o_base + i] !== xo[e_o0[e] + i]) begin
            $display("MISMATCH event %0d: order %0d dut %h model %h", e, i, go[o_base + i], xo[e_o0[e] + i]);
            errors = errors + 1; end
          for (i = 0; i < e_nl[e]; i = i + 1) if (gl[l_base + i] !== xl[e_l0[e] + i]) begin
            $display("MISMATCH event %0d: log %0d\n  dut   %h\n  model %h", e, i, gl[l_base + i][255:0], xl[e_l0[e] + i][255:0]);
            errors = errors + 1; end
        end
        for (k = 1; k <= 8; k = k + 1) if (ev_got[k] - ev_exp[k] != e_ev[e][k]) begin
          $display("MISMATCH event %0d: ev code %0d x%0d, model x%0d", e, k, ev_got[k] - ev_exp[k], e_ev[e][k]);
          errors = errors + 1; end
        check_status(e);
        check_caps;
        if (errors) begin $display("input: %s %h", e_isp[e] ? "P" : "I", e_w[e]); $display("FAIL (%0d errors)", errors); $finish; end
      end
      report_latency;
      $display("PASS: %0d events, ap_ctrl_none RTL == model (isolated)", ne);
    end else begin
      // ---- stress: back to back, backpressure, param + input offered together ----
      e = 0;
      @(negedge clk);
      while (e < ne) begin
        // offer event e (and, if e is a param and e+1 an input word, e+1 in the same cycle). The core latches
        // now_* when it starts an event, so they change only while it is idle: a new time waits WIN cycles.
        if (e_ns[e] !== now_ns || e_ms[e] !== now_ms) begin
          repeat (WIN) @(posedge clk); @(negedge clk);
          now_ns = e_ns[e]; now_ms = e_ms[e];
          repeat (2) @(negedge clk);
        end
        if (e_isp[e]) begin
          prm_d = e_w[e][47:0]; prm_v = 1;
          if (!nosim && e + 1 < ne && !e_isp[e + 1] && e_ns[e + 1] === e_ns[e] && e_ms[e + 1] === e_ms[e]) begin
            in_d = e_w[e + 1]; in_v = 1;
          end
          @(posedge clk); while (!prm_r) @(posedge clk);
          @(negedge clk); prm_v = 0;
          e = e + 1;
          if (in_v) begin  // the input word waited alongside; it is next (same now: only offered together then)
            @(posedge clk); while (!in_rd) @(posedge clk);
            @(negedge clk); in_v = 0;
            e = e + 1;
          end
        end else begin
          in_d = e_w[e]; in_v = 1;
          @(posedge clk); while (!in_rd) @(posedge clk);
          @(negedge clk); in_v = 0;
          e = e + 1;
        end
      end
      // drain
      ord_r = 1; log_r = 1; stress = 0;
      repeat (400) @(posedge clk);
      check_caps;
      if (ngo != nxo || ngl != nxl) begin
        $display("MISMATCH stream: orders %0d/%0d logs %0d/%0d (dut/model)", ngo, nxo, ngl, nxl); errors = errors + 1;
      end
      for (i = 0; i < nxo && i < ngo; i = i + 1) if (go[i] !== xo[i]) begin
        if (errors < 10) $display("MISMATCH order %0d dut %h model %h", i, go[i], xo[i]); errors = errors + 1; end
      for (i = 0; i < nxl && i < ngl; i = i + 1) if (gl[i] !== xl[i]) begin
        if (errors < 10) $display("MISMATCH log %0d\n  dut   %h\n  model %h", i, gl[i][255:0], xl[i][255:0]); errors = errors + 1; end
      for (k = 1; k <= 8; k = k + 1) begin
        ev_exp[k] = 0;
        for (i = 0; i < ne; i = i + 1) ev_exp[k] = ev_exp[k] + e_ev[i][k];
        if (ev_got[k] != ev_exp[k]) begin $display("MISMATCH ev code %0d x%0d, model x%0d", k, ev_got[k], ev_exp[k]); errors = errors + 1; end
      end
      check_status(ne - 1);
      if (errors) begin $display("FAIL (%0d errors)", errors); $finish; end
      $display("PASS: %0d events, ap_ctrl_none RTL == model (stress: back to back, backpressure, prm + in together)", ne);
    end
    $finish;
  end
endmodule
