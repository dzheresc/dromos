// tb_sbs.sv - side by side: the HLS strategy core (deployed ap_ctrl_none csynth RTL, module `strategy`) and the
// hand-written RTL core (tr_strat_core) on ONE event stream. Each core takes the stream at its own pace (its own
// queue, the next event offered as soon as the previous one is taken: line pace), with its own random
// backpressure on orders and log. Compared: every order (all 298 bits, dep included), every log record (dgram id
// masked: the HLS core leaves it 0), every ev code in order, and the status ports at sync points.
//
// Time: each event carries its own now_ns / now_ms (a monotone timeline, mostly a few hundred ns per event, with
// jumps across ms boundaries); a core's now inputs are set one cycle before the event is offered and held until it
// is taken, so both cores see the same time for the same event (the HLS core samples now in its poll state, the
// RTL core one cycle before its take: both see the event's own time).
//
// Stream (generated online; responses follow the HLS core's orders, both cores get the same events):
//   random MD 'Q' around the fv +- edge boundaries (both sides, flags), other MD ('A','X','E'), gaps / epochs on
//   first messages, parameter writes (all ids, clamps, bad ids, sym >= 4, global writes), own-order responses
//   ('A', partial / final 'E', 'C', 'J') with random delays (some past the ack timeout: late), unmatched tokens,
//   symbols >= 4. Phases: 0 random; 1 a parameter write between back-to-back 'Q's of one symbol; 2 the rate limit
//   across ms boundaries (rate 1..3, 'Q's on both sides of a boundary); 3 token wrap (both cores' next_token set
//   to 0xFFFFFFF0 first); 4 long order / log backpressure (TREADY low 50..800 cycles).
// Plusargs: +n=<events per phase> (default 4000), +seed=<n>, +ph=<mask> (default all).
//
// Why time is per event: the HLS core takes an event 1-2 cycles after it is offered (its 2-state poll loop), the
// RTL core in the offer cycle, so with a free-running clock the two cores see different now values for the same
// event, and a decision at a ms or ack-timeout boundary can legitimately differ. The bit-exact runs therefore set
// each event's own now one cycle before the offer and hold it until the take (both cores sample now one cycle
// before their take, so both see it). +freeclk=<ns per cycle> is the informational alternative: both cores on one
// free-running clock (now += that many ns per cycle), everything compared, nothing gated; it prints how many
// evaluations differ in a time-derived decision (rate, outstanding / disabled after a timeout) and how many differ
// otherwise, and the order / log stream lengths.
`timescale 1ns/1ps
module tb_sbs;
  reg clk = 0, rst_n = 0;
  always #3.1 clk = ~clk;

  // ---------------- the two cores ----------------
  reg  [408:0] h_in = 0, r_in = 0;  reg h_inv = 0, r_inv = 0;  wire h_inr, r_inr;
  reg  [47:0]  h_pd = 0, r_pd = 0;  reg h_pv = 0, r_pv = 0;    wire h_pr, r_pr;
  reg  [63:0]  h_ns = 0, h_ms = 0, r_ns = 0, r_ms = 0;
  reg  h_or = 1, h_lr = 1, r_or = 1, r_lr = 1;
  wire [303:0] h_od; wire h_ov; wire [511:0] h_ld; wire h_lv; wire [7:0] h_ed; wire h_ev;
  wire [127:0] h_pos; wire [255:0] h_eb, h_es; wire [31:0] h_nto, h_nla, h_nun;
  strategy dut_h (.ap_clk(clk), .ap_rst_n(rst_n),
    .in_r_dout(h_in), .in_r_empty_n(h_inv), .in_r_read(h_inr), .prm_dout(h_pd), .prm_empty_n(h_pv), .prm_read(h_pr),
    .orders_TDATA(h_od), .orders_TVALID(h_ov), .orders_TREADY(h_or), .log_TDATA(h_ld), .log_TVALID(h_lv),
    .log_TREADY(h_lr), .ev_TDATA(h_ed), .ev_TVALID(h_ev), .ev_TREADY(1'b1), .now_ns(h_ns), .now_ms(h_ms),
    .pos_o(h_pos), .eb_o(h_eb), .es_o(h_es), .n_timeouts(h_nto), .n_late(h_nla), .n_unmatched(h_nun));
  wire r_sr, r_prr;  wire [297:0] r_od; wire r_ov; wire [511:0] r_ld; wire r_lv; wire [3:0] r_ec; wire r_ev; wire r_idle;
  wire [127:0] r_pos; wire [255:0] r_eb, r_es; wire [31:0] r_nto, r_nla, r_nun;
  tr_strat_core dut_r (.clk(clk), .rst(~rst_n),
    .s_valid(r_inv), .s_ready(r_sr), .s_msg(r_in[255:0]), .s_tag(r_in[383:256]), .s_flags(r_in[399:384]),
    .s_dep(r_in[408:400]), .pr_valid(r_pv), .pr_ready(r_prr), .pr_id(r_pd[7:0]), .pr_sym(r_pd[15:8]),
    .pr_value(r_pd[47:16]), .o_valid(r_ov), .o_ready(r_or), .o_word(r_od), .l_valid(r_lv), .l_ready(r_lr),
    .l_rec(r_ld), .ev_v(r_ev), .ev_code(r_ec), .now_ns(r_ns), .now_ms(r_ms),
    .pos_o(r_pos), .eb_o(r_eb), .es_o(r_es), .n_timeouts(r_nto), .n_late(r_nla), .n_unmatched(r_nun), .idle(r_idle));
  assign r_inr = r_sr & r_inv;
  assign r_pr  = r_prr & r_pv;

  integer freeclk = 0;  bit [63:0] fc_ns = 64'd5_000_000;
  // ---------------- event queues ----------------
  typedef struct { bit isp; bit [408:0] w; bit [47:0] p; bit [63:0] ns, ms; } ev_t;
  ev_t qh[$], qr[$];
  integer n_ev = 0;
  task automatic push_ev(input bit isp, input bit [408:0] w, input bit [47:0] p, input bit [63:0] ns);
    ev_t e; e.isp = isp; e.w = w; e.p = p; e.ns = ns; e.ms = ns / 64'd1000000;
    qh.push_back(e); qr.push_back(e); n_ev++;
  endtask
  // drivers: now set one cycle before the offer, held until the take
  integer h_taken = 0, r_taken = 0;
  initial forever begin
    @(posedge clk);
    if (rst_n && qh.size() && !h_inv && !h_pv) begin
      if (!freeclk) begin h_ns <= qh[0].ns; h_ms <= qh[0].ms; end
      @(posedge clk);
      if (qh[0].isp) begin h_pd <= qh[0].p; h_pv <= 1; end else begin h_in <= qh[0].w; h_inv <= 1; end
      @(posedge clk); while (!(qh[0].isp ? h_pr : h_inr)) @(posedge clk);
      h_pv <= 0; h_inv <= 0; void'(qh.pop_front()); h_taken++;
    end
  end
  initial forever begin
    @(posedge clk);
    if (rst_n && qr.size() && !r_inv && !r_pv) begin
      if (!freeclk) begin r_ns <= qr[0].ns; r_ms <= qr[0].ms; end
      @(posedge clk);
      if (qr[0].isp) begin r_pd <= qr[0].p; r_pv <= 1; end else begin r_in <= qr[0].w; r_inv <= 1; end
      @(posedge clk); while (!(qr[0].isp ? r_pr : r_inr)) @(posedge clk);
      r_pv <= 0; r_inv <= 0; void'(qr.pop_front()); r_taken++;
    end
  end

  // ---------------- backpressure ----------------
  always @(posedge clk) if (freeclk) begin
    fc_ns = fc_ns + freeclk;
    h_ns <= fc_ns; r_ns <= fc_ns; h_ms <= fc_ns / 64'd1000000; r_ms <= fc_ns / 64'd1000000;
  end
  bit lr_hold = 0, resp_hold = 0;
  integer seed = 1, longbp = 0, bl_h = 0, bl_r = 0, bh_h = 0, bh_r = 0;
  always @(negedge clk) begin
    if (longbp) begin
      if (bl_h == 0) begin bl_h = 50 + $urandom(seed) % 750; seed++; bh_h = $urandom(seed) % 2; seed++; end
      if (bl_r == 0) begin bl_r = 50 + $urandom(seed) % 750; seed++; bh_r = $urandom(seed) % 2; seed++; end
      bl_h--; bl_r--;
      h_or = !bh_h; r_or = !bh_r;
      h_lr = ($urandom(seed) % 10) >= 3; seed++; r_lr = ($urandom(seed) % 10) >= 5; seed++;
    end else begin
      h_or = ($urandom(seed) % 10) >= 3; seed++; r_or = ($urandom(seed) % 10) >= 3; seed++;
      h_lr = ($urandom(seed) % 10) >= 3; seed++; r_lr = ($urandom(seed) % 10) >= 3; seed++;
    end
    if (lr_hold) r_lr = 0;
    if (lr_hold) r_or = 1;
  end

  // ---------------- output capture and compare ----------------
  bit [297:0] ho[$], ro[$];  bit [511:0] hl[$], rl[$];  bit [3:0] he[$], re[$];
  integer fc_time = 0, fc_other = 0, fc_casc = 0, fc_ord = 0, fc_log = 0;
  integer n_o = 0, n_l = 0, n_e = 0, errors = 0, n_hi = 0, n_wrapped = 0;
  integer hist [0:15];
  initial for (int k = 0; k < 16; k++) hist[k] = 0;
  always @(posedge clk) if (rst_n) begin
    if (h_ov && h_or) ho.push_back(h_od[297:0]);
    if (r_ov && r_or) ro.push_back(r_od);
    if (h_lv && h_lr) hl.push_back(h_ld);
    if (r_lv && r_lr) rl.push_back({r_ld[511:128], 16'd0, r_ld[111:0]});
    if (h_ev) he.push_back(h_ed[3:0]);
    if (r_ev) re.push_back(r_ec);
  end
  always @(posedge clk) begin
    while (ho.size() && ro.size()) begin
      if (ho[0] !== ro[0] && freeclk) fc_ord++;
      else if (ho[0] !== ro[0]) begin errors++; if (errors < 10) $display("MISMATCH order %0d hls %h rtl %h", n_o, ho[0], ro[0]); end
      if (ho[0][95:64] >= 32'hFFFF_FFF0) n_hi++;
      if (n_hi > 0 && ho[0][95:64] < 32'h10) n_wrapped++;
      void'(ho.pop_front()); void'(ro.pop_front()); n_o++;
    end
    while (hl.size() && rl.size()) begin
      if (hl[0] !== rl[0] && freeclk) fc_log++;
      else if (hl[0] !== rl[0]) begin errors++; if (errors < 10) $display("MISMATCH log %0d\n  hls %h\n  rtl %h", n_l, hl[0], rl[0]); end
      void'(hl.pop_front()); void'(rl.pop_front()); n_l++;
    end
    while (he.size() && re.size()) begin
      if (he[0] !== re[0]) begin
        if (freeclk) begin
          if (he[0] == 4 || re[0] == 4 || he[0] == 5 || re[0] == 5 || he[0] == 7 || re[0] == 7) fc_time++;
          else if (fc_time > 0) fc_casc++;          // after a time-derived difference: a knock-on (state already differs)
          else begin fc_other++; $display("FREECLK other difference at ev %0d: hls %0d rtl %0d (before any time-derived one)", n_e, he[0], re[0]); end
        end else begin errors++; if (errors < 10) $display("MISMATCH ev %0d hls %0d rtl %0d", n_e, he[0], re[0]); end
      end
      hist[he[0]]++;
      void'(he.pop_front()); void'(re.pop_front()); n_e++;
    end
  end
  // the RTL core's log FIFO never takes a 17th record (S2; MUT_LCNT9 must trip it)
  always @(posedge clk) if (rst_n && dut_r.lp_v && (dut_r.lwp - dut_r.lrp) > 5'd15) begin
    errors++; $display("MISMATCH rtl log FIFO overflow: lwp %0d lrp %0d", dut_r.lwp, dut_r.lrp);
  end
  // the RTL core's time sample is now_ns / now_ms of the cycle BEFORE its take (the HLS core's convention: it reads
  // now in its poll state, the cycle before it reads the input). White-box: with the per-event time held this is
  // invisible in the outputs, so check the latch itself (MUT_NOW_LATE must trip it).
  bit [63:0] r_ns_q = 0, r_ms_q = 0;  bit r_take_q = 0;
  always @(posedge clk) begin
    if (r_take_q && (dut_r.now_l !== r_ns_q || dut_r.ms_l !== r_ms_q)) begin
      errors++; $display("MISMATCH rtl now latch %0d / %0d, want the cycle before the take %0d / %0d", dut_r.now_l, dut_r.ms_l, r_ns_q, r_ms_q);
    end
    r_take_q <= rst_n && ((r_inv && r_sr) || (r_pv && r_prr));
    if (!((r_inv && r_sr) || (r_pv && r_prr))) begin r_ns_q <= r_ns; r_ms_q <= r_ms; end
  end
  // the HLS core's orders, for the responses
  typedef struct { bit [31:0] tok; bit [15:0] sym; bit [7:0] side; bit [31:0] q, px; integer due; } ord_t;
  ord_t pend[$];
  integer gen_i = 0;   // events generated so far (the clock of the response scheduler)
  always @(posedge clk) if (rst_n && h_ov && h_or && !resp_hold) begin
    ord_t o; o.tok = h_od[95:64]; o.sym = h_od[47:32]; o.side = h_od[15:8]; o.q = h_od[159:128]; o.px = h_od[127:96];
    o.due = gen_i + ($urandom(seed) % 8 == 0 ? 40 + $urandom(seed+1) % 200 : $urandom(seed+2) % 12); seed += 3;
    pend.push_back(o);
  end

  // sync point: both queues empty, both cores idle, outputs drained -> status ports equal
  task automatic sync(input string where);
    begin
      while (qh.size() || qr.size() || h_inv || h_pv || r_inv || r_pv) @(posedge clk);
      repeat (200) @(posedge clk);
      if (freeclk) ;
      else if (h_pos !== r_pos || h_eb !== r_eb || h_es !== r_es || h_nto !== r_nto || h_nla !== r_nla || h_nun !== r_nun) begin
        errors++;
        $display("MISMATCH status at %s: pos %h/%h eb %h/%h es %h/%h n %0d/%0d %0d/%0d %0d/%0d", where, h_pos, r_pos,
                 h_eb, r_eb, h_es, r_es, h_nto, r_nto, h_nla, r_nla, h_nun, r_nun);
      end
      if (freeclk) begin
        $display("FREECLK at %s: left over orders %0d/%0d logs %0d/%0d ev %0d/%0d (hls/rtl)", where, ho.size(), ro.size(),
                 hl.size(), rl.size(), he.size(), re.size());
        ho.delete(); ro.delete(); hl.delete(); rl.delete(); he.delete(); re.delete();
      end else if (ho.size() || ro.size() || hl.size() || rl.size() || he.size() || re.size()) begin
        errors++;
        $display("MISMATCH counts at %s: orders %0d/%0d logs %0d/%0d ev %0d/%0d left over (hls/rtl)", where,
                 ho.size(), ro.size(), hl.size(), rl.size(), he.size(), re.size());
      end
    end
  endtask

  // ---------------- stream generator ----------------
  bit [63:0] now = 64'd5_000_000;
  bit [31:0] fv [0:3], edg [0:3];
  bit [15:0] dg = 0;
  bit [7:0]  md_seq_epoch = 1;
  function automatic bit [408:0] in_word(input bit [255:0] m, input bit md, input bit first, input bit gap, input bit ep, input bit [8:0] dep);
    bit [15:0] fl; fl = {md_seq_epoch, 3'd0, ep, gap, 1'b1, first, md};
    in_word = {dep, fl, now, 32'h0A140002, 16'd9100, dg, m};
  endfunction
  function automatic bit [255:0] q_msg(input bit [15:0] sym, input bit [7:0] fl, input bit [31:0] bpx, bq, apx, aq);
    q_msg = {now, aq, apx, bq, bpx, 16'd0, sym, 16'd0, fl, "Q"};
  endfunction
  task automatic adv(input integer lo, input integer hi); now += lo + $urandom(seed) % (hi - lo + 1); seed++; endtask
  task automatic param(input bit [7:0] id, input bit [7:0] sym, input bit [31:0] v);
    adv(10, 400); push_ev(1, 0, {v, sym, id}, now); gen_i++;
    if (id == 1 && sym < 4) fv[sym] = v; if (id == 2 && sym < 4) edg[sym] = v;
  endtask
  task automatic md(input bit [255:0] m, input bit gap = 0, input bit ep = 0);
    adv(20, 400); dg++; push_ev(0, in_word(m, 1, 1, gap, ep, {1'b1, dg[7:0]}), 0, now); gen_i++;
  endtask
  task automatic oe(input bit [255:0] m);
    adv(20, 600); dg++; push_ev(0, in_word(m, 0, 1, 0, 0, 9'd0), 0, now); gen_i++;
  endtask
  // a 'Q' for symbol s near its fv +- edge boundaries
  task automatic rand_q(input integer s);
    bit [31:0] lo, hi, apx, bpx; bit [7:0] fl;
    lo = fv[s] - edg[s]; hi = fv[s] + edg[s];
    apx = lo + ($urandom(seed) % 5) - 2; seed++;
    bpx = hi + ($urandom(seed) % 5) - 2; seed++;
    if ($urandom(seed) % 4 == 0) apx = lo + 10 + $urandom(seed) % 20; seed++;
    if ($urandom(seed) % 4 == 0) bpx = hi - 10 - $urandom(seed) % 20; seed++;
    fl = $urandom(seed) % 4; seed++;
    if ($urandom(seed) % 8) fl = 8'd3; seed++;
    md(q_msg(s, fl, bpx, ($urandom(seed) % 4 == 0) ? 0 : 1 + $urandom(seed) % 40, apx, ($urandom(seed+1) % 4 == 0) ? 0 : 1 + $urandom(seed+1) % 40));
    seed += 2;
  endtask
  task automatic rand_param();
    integer r; r = $urandom(seed) % 20; seed++;
    case (r)
      0, 1:   param(1, $urandom(seed) % 4, 10090 + $urandom(seed+1) % 20);
      2:      param(2, $urandom(seed) % 4, $urandom(seed+1) % 8);
      3:      param(3, $urandom(seed) % 4, ($urandom(seed+1) % 6 == 0) ? 32'hFFFF_FFF0 : $urandom(seed+1) % 30);
      4:      param(4, $urandom(seed) % 4, ($urandom(seed+1) % 6 == 0) ? 32'hF000_0000 : $urandom(seed+1) % 60);
      5, 6:   param(5, $urandom(seed) % 4, ($urandom(seed+1) % 5 == 0) ? 32'h100 : ($urandom(seed+1) % 5 != 1));
      7:      param(16, 0, ($urandom(seed) % 4 == 0) ? 7 : 0);
      13, 14: param(16, 0, 0);
      8:      param(17, 0, $urandom(seed) % 3 == 0 ? 32'h12345 : 100 + $urandom(seed) % 3);
      9:      param(18, 0, ($urandom(seed) % 4 == 0) ? $urandom(seed) % 4 : 400);
      10:     param(19, 0, $urandom(seed) % 6);
      11:     param($urandom(seed) % 3 == 0 ? 6 : 20 + $urandom(seed) % 200, $urandom(seed+1) % 3, 99);   // bad id
      12:     param(1 + $urandom(seed) % 5, 4 + $urandom(seed+1) % 200, 5);                                // sym >= 4
      default: param(5, $urandom(seed) % 4, 1);
    endcase
    seed += 2;
  endtask
  // responses due by now (from the HLS core's orders), plus some noise
  task automatic responses();
    integer k;
    for (k = 0; k < pend.size(); k++) if (pend[k].due <= gen_i) begin
      ord_t o; integer r; bit [31:0] f, lv;
      o = pend[k]; pend.delete(k); k--;
      r = $urandom(seed) % 10; seed++;
      if (r < 5) begin            // 'A' then fills
        oe({64'd0, 32'd0, o.q, o.px, o.tok, 16'd100, o.sym, 16'd0, 8'd0, "A"});
        f = 1 + $urandom(seed) % o.q; seed++;
        lv = o.q - f;
        oe({o.q - f, 32'd0, 32'd5, f, o.px - 1 + $urandom(seed) % 3, o.tok, 16'd100, o.sym, 16'd0, o.side, "E"}); seed++;
        if (lv != 0) begin
          if ($urandom(seed) % 2) oe({32'd0, 32'd0, 32'd6, lv, o.px, o.tok, 16'd100, o.sym, 16'd0, o.side, "E"});
          else oe({64'd0, 32'd0, lv, o.px, o.tok, 16'd100, o.sym, 16'd0, "I", "C"});
          seed++;
        end
      end else if (r < 8) begin   // 'A', 'C'
        oe({64'd0, 32'd0, o.q, o.px, o.tok, 16'd100, o.sym, 16'd0, 8'd0, "A"});
        oe({64'd0, 32'd0, o.q, o.px, o.tok, 16'd100, o.sym, 16'd0, "I", "C"});
      end else if (r < 9) oe({64'd0, 32'd0, 32'd0, 32'd0, o.tok, 16'd100, o.sym, 16'd0, "Q", "J"});
      else begin                  // full fill at once, then a duplicate (unmatched / late)
        oe({32'd0, 32'd0, 32'd7, o.q, o.px, o.tok, 16'd100, o.sym, 16'd0, o.side, "E"});
        oe({32'd0, 32'd0, 32'd7, o.q, o.px, o.tok, 16'd100, o.sym, 16'd0, o.side, "E"});
      end
    end
  endtask
  task automatic noise();
    integer r; r = $urandom(seed) % 12; seed++;
    case (r)
      0: md({now, 128'd0, 16'd0, 16'($urandom(seed) % 4), 16'd0, 8'd0, "A"});
      1: md({now, 128'd0, 16'd0, 16'($urandom(seed) % 4), 16'd0, 8'd0, "X"});
      2: md({now, 128'd0, 16'd0, 16'($urandom(seed) % 4), 16'd0, 8'd0, "E"});
      3: md(q_msg(4 + $urandom(seed) % 3, 3, 1, 1, 1, 1));                                     // 'Q' sym >= 4
      4: md(q_msg($urandom(seed) % 4, 3, 10000, 5, 10300, 5), 1, 0);                           // gap
      5: md(q_msg($urandom(seed) % 4, 3, 10000, 5, 10300, 5), 0, 1);                           // epoch
      6: md({now, 128'd0, 16'd0, 16'd1, 16'd0, 8'd0, "A"}, 1, 1);                             // gap + epoch, not a 'Q'
      7: oe({32'd0, 32'd0, 32'd3, 32'd3, 32'd10100, 32'($urandom(seed)), 16'd100, 16'($urandom(seed+1) % 4), 16'd0, "B", "E"});  // unmatched fill
      8: oe({64'd0, 64'd0, 32'($urandom(seed)), 16'd100, 16'($urandom(seed+1) % 4), 16'd0, 8'd0, "A"});   // unmatched 'A'
      9: oe({64'd0, 64'd0, 32'd1, 16'd100, 16'(4 + $urandom(seed) % 9), 16'd0, 8'd0, "C"});              // sym >= 4
      10: oe({64'd0, 64'd0, 32'd1, 16'd100, 16'($urandom(seed) % 4), 16'd0, 8'd0, "Z"});                 // unknown type
      default: md({now, 128'd0, 16'd0, 16'($urandom(seed) % 4), 16'd0, 8'd0, "A"});
    endcase
    seed += 2;
  endtask
  task automatic setup();
    integer s;
    for (s = 0; s < 4; s++) begin
      param(1, s, 10100); param(2, s, 5); param(3, s, 10 + 5 * s); param(4, s, 40 + 20 * s); param(5, s, 1);
    end
    param(18, 0, 400); param(19, 0, 5);   // rate 400 per ms (phase 2 sets 1..3), ack timeout 5 us
  endtask

  integer N = 4000, ph = 127, i, s, pnum, k;
  initial begin
    if ($value$plusargs("seed=%d", seed)) ;
    if ($value$plusargs("n=%d", N)) ;
    if ($value$plusargs("ph=%d", ph)) ;
    if ($value$plusargs("freeclk=%d", freeclk)) ;
    for (s = 0; s < 4; s++) begin fv[s] = 0; edg[s] = 0; end
    repeat (10) @(posedge clk); rst_n = 1; repeat (10) @(posedge clk);
    setup();
    for (pnum = 0; pnum < 5; pnum++) if (ph[pnum]) begin
      longbp = pnum == 4;
      if (pnum == 3) begin        // token wrap: both cores' next_token near 2^32 (both idle)
        sync("before token wrap");
        dut_h.next_token = 32'hFFFF_FFF0;  dut_r.next_token = 32'hFFFF_FFF0;
      end
      for (i = 0; i < N; i++) begin
        // keep the queues short so responses come back within their delay (line pace, not a long backlog)
        while (qh.size() > 8 || qr.size() > 8) @(posedge clk);
        responses();
        case (pnum)
          1: begin   // a parameter write between back-to-back 'Q's of one symbol
               s = $urandom(seed) % 4; seed++;
               rand_q(s);
               case ($urandom(seed) % 6) 0: param(1, s, 10095 + $urandom(seed+1) % 10); 1: param(2, s, $urandom(seed+1) % 8);
                 2: param(3, s, $urandom(seed+1) % 20); 3: param(4, s, $urandom(seed+1) % 50); 4: param(5, s, $urandom(seed+1) % 2);
                 default: case ($urandom(seed+1) % 4) 0: param(16, 0, $urandom(seed+2) % 4 == 0); 1: param(17, 0, 100);
                                 2: param(18, 0, 400); default: param(19, 0, 1 + $urandom(seed+2) % 3); endcase endcase
               seed += 3;
               rand_q(s);
             end
          2: begin   // rate limit across ms boundaries: time right before / after a boundary
               if (i % 50 == 0) param(18, 0, 1 + $urandom(seed) % 3);
               if ($urandom(seed) % 3 == 0) begin bit [63:0] t; t = (now / 64'd1000000 + 1) * 64'd1000000 - 1 - $urandom(seed+1) % 300; if (t > now) now = t; end
               seed += 2;
               rand_q($urandom(seed) % 4); seed++;
             end
          default: begin
               if ($urandom(seed) % 10 < 6) rand_q($urandom(seed+1) % 4);
               else if ($urandom(seed+1) % 3 == 0) rand_param(); else noise();
               seed += 2;
             end
        endcase
        if ($urandom(seed) % 200 == 0) adv(1000000, 3000000); seed++;   // idle gaps (timeouts, new windows)
      end
      // drain the outstanding responses
      gen_i += 1000; responses();
      if (pnum == 2) param(18, 0, 400);
      sync($sformatf("end of phase %0d", pnum));
      $display("PHASE %0d: %0d events so far, orders %0d, log records %0d, evaluations %0d compared, errors %0d",
               pnum, n_ev, n_o, n_l, n_e, errors);
    end
    if (ph[5]) begin
      longbp = 0;                     // (not inherited from phase 4)
      // ---- phase 5 (S1): reset both cores mid-stream, with state everywhere: orders outstanding (responses still
      //      pending), tops known, positions / room / the rate window non-zero. After it, the parameters come back
      //      (as the shell's replay) but ENABLE only for symbols 0 and 1; 2 and 3 are enabled later. Everything is
      //      compared throughout (MUT_RST_KNOWN, MUT_RST_EN must fail here) ----
      for (k = 0; k < 4; k++) begin
        for (i = 0; i < N / 4; i++) begin
          while (qh.size() > 8 || qr.size() > 8) @(posedge clk);
          responses();
          if ($urandom(seed) % 10 < 7) rand_q($urandom(seed+1) % 4); else if ($urandom(seed+1) % 3 == 0) rand_param(); else noise();
          if ($urandom(seed+2) % 40 == 0) param(5, $urandom(seed+3) % 4, 1);   // timed-out latches do not pile up
          seed += 4;
        end
        begin : w_ord
          integer tries; tries = 0;
          while (pend.size() == 0 && tries < 2000) begin
            rand_q($urandom(seed) % 4); seed++; tries++;
            while (qh.size() || qr.size()) @(posedge clk); repeat (20) @(posedge clk);
          end
          if (pend.size() == 0) $display("RESET %0d: no order outstanding after %0d tries (reset anyway)", k, tries);
        end
        while (qh.size() || qr.size() || h_inv || h_pv || r_inv || r_pv) @(posedge clk);
        repeat (20) @(posedge clk);
        // both cores' order registers empty and the same number of orders out of each (a reset must not clear an order
        // one core has already handed out and the other still holds)
        begin : w_empty   // bounded: with a mutant the two order counts may never match (it already counted errors)
          integer w; w = 0;
          while ((h_ov || r_ov || ho.size() != ro.size() || hl.size() != rl.size()) && w < 20000) begin @(posedge clk); w++; end
        end
        repeat (50) @(posedge clk);
        $display("RESET %0d: %0d responses pending, known rtl %b, pos %h", k, pend.size(), dut_r.known, r_pos);
        rst_n = 0; repeat (5) @(posedge clk); rst_n = 1; repeat (10) @(posedge clk);
        for (s = 0; s < 4; s++) begin param(1, s, fv[s]); param(2, s, edg[s]); param(3, s, 10 + 5 * s); param(4, s, 40 + 20 * s); end
        param(18, 0, 400); param(19, 0, 20);
        param(5, 0, 1); param(5, 1, 1);
        for (i = 0; i < N / 4; i++) begin
          while (qh.size() > 8 || qr.size() > 8) @(posedge clk);
          responses();
          if ($urandom(seed) % 10 < 7) rand_q($urandom(seed+1) % 4); else if ($urandom(seed+1) % 3 == 0) rand_param(); else noise();
          if ($urandom(seed+2) % 40 == 0) param(5, $urandom(seed+3) % 4, 1);   // timed-out latches do not pile up
          seed += 4;
          if (i == N / 8) begin param(5, 2, 1); param(5, 3, 1); end
        end
      end
      gen_i += 1000; responses();
      sync("end of phase 5 (resets)");
      $display("PHASE 5: %0d events so far, orders %0d, log records %0d, evaluations %0d compared, errors %0d",
               n_ev, n_o, n_l, n_e, errors);
    end
    if (ph[6]) begin
      longbp = 0;
      // ---- phase 6 (S2): the RTL core's log FIFO at its limit. 4 orders outstanding (responses withheld), the RTL
      //      log TREADY held low while one-record events (bad parameter ids) fill it to `lfill` records, then a global
      //      parameter write past the ack timeout: 4 timeout records + S_PARAM + 4 changed decisions = 9 records.
      //      lfill 7: it fits exactly (16); lfill 8: the core must wait for the log to drain (MUT_LCNT9 overflows) ----
      for (k = 7; k <= 8; k++) begin : p6
        bit [63:0] t0;
        sync($sformatf("phase 6 setup, fill %0d", k));
        resp_hold = 1;
        // every top unknown first (an MD gap): the parameter writes below must not fire on old tops
        md({now, 128'd0, 16'd0, 16'd0, 16'd0, 8'd0, "A"}, 1, 0);
        now += 3000000;                                         // anything still outstanding times out here
        md({now, 128'd0, 16'd0, 16'd0, 16'd0, 8'd0, "A"});
        for (s = 0; s < 4; s++) begin param(1, s, 10100); param(2, s, 5); param(3, s, 50); param(4, s, 100000); param(5, s, 1); end
        param(16, 0, 0); param(18, 0, 400); param(19, 0, 2);   // ack 2 us; ENABLE above cleared the timed-out latches
        for (s = 0; s < 4; s++) begin
          bit [255:0] q;  q = q_msg(s, 3, 10000, 5, 10090, 5);  // ask 10090 <= fv - edge: buys
          dg++; now += 30; push_ev(0, in_word(q, 1, 1, 0, 0, {1'b1, dg[7:0]}), 0, now); gen_i++;
        end
        t0 = now;
        while (qh.size() || qr.size() || h_inv || h_pv || r_inv || r_pv) @(posedge clk);
        repeat (100) @(posedge clk);
        lr_hold = 1;
        while (dut_r.lcnt < k) begin                           // one record each: bad parameter id
          now += 10; push_ev(1, 0, {32'd7, 8'd0, 8'd99}, now); gen_i++;
          while (qr.size() || r_inv || r_pv || !dut_r.idle) @(posedge clk);
          repeat (3) @(posedge clk);
        end
        $display("PHASE 6 fill %0d: rtl lcnt %0d with the log held, outstanding %b, last decisions %0d %0d %0d %0d; global write at t0 + 5 us",
                 k, dut_r.lcnt, dut_r.o_act, dut_r.last_dec[0], dut_r.last_dec[1], dut_r.last_dec[2], dut_r.last_dec[3]);
        now = t0 + 5000; push_ev(1, 0, {32'd1, 8'd0, 8'd16}, now); gen_i++;   // KILL = 1 (global): all 4 re-evaluated
        repeat (200) @(posedge clk);
        $display("PHASE 6 fill %0d: rtl lcnt %0d after the global write (max 16), taken %0d", k, dut_r.lcnt, dut_r.st != 0 || qr.size() == 0);
        lr_hold = 0;
        param(16, 0, 0);
        while (qh.size() || qr.size() || h_inv || h_pv || r_inv || r_pv) @(posedge clk);
        repeat (300) @(posedge clk);
        resp_hold = 0;
      end
      sync("end of phase 6 (log FIFO limit)");
      $display("PHASE 6: %0d events so far, orders %0d, log records %0d, evaluations %0d compared, errors %0d",
               n_ev, n_o, n_l, n_e, errors);
    end
    $display("decisions: fired %0d edge %0d pos %0d rate %0d outst %0d kill %0d disabled %0d unknown %0d; tokens >= 0xFFFFFFF0: %0d, after the wrap: %0d",
             hist[1], hist[2], hist[3], hist[4], hist[5], hist[6], hist[7], hist[8], n_hi, n_wrapped);
    if (freeclk)
      $display("FREECLK (informational, %0d ns per cycle): %0d evaluations compared, %0d differ in a time-derived decision (rate / outstanding / disabled), %0d differ otherwise after one of those (knock-on), %0d differ otherwise before any; %0d order and %0d log records differ of %0d / %0d compared",
               freeclk, n_e, fc_time, fc_casc, fc_other, fc_ord, fc_log, n_o, n_l);
    // freeclk: the stream differences are informational; the white-box checks (now latch, log FIFO) still count
    if (freeclk) begin
      if (errors == 0) $display("PASS: freeclk run, white-box checks (now latch, log FIFO) clean");
      else $display("FAIL: %0d white-box errors in the freeclk run", errors);
    end
    else if (errors == 0 && n_o > 0) $display("PASS: side by side, %0d events, %0d orders, %0d log records, %0d evaluations", n_ev, n_o, n_l, n_e);
    else $display("FAIL: %0d errors", errors);
    $finish;
  end
  initial begin #400ms; $display("FAIL: timeout"); $finish; end
endmodule
