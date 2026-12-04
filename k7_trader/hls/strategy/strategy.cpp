// strategy.cpp - k7_trader fair-value strategy core (Vitis HLS 2024.2). See README.md.
// One call = one event: a parameter write (prm, served first) or one input message (in). ap_ctrl_none: the
// hardware restarts the body at once and waits until one of the two streams has data.
// Rules: architecture.md "Strategy core: interface and exact rules"; bit-exact against k7_trader/model.
#include "st_types.h"

using namespace st;

// ---- state ---------------------------------------------------------------------------------------------
// Per-symbol state as statics (registers). The global parameters (kill, user, rate, ack) are copied into a local
// per event and used from there: read as statics, HLS 2024.2 hoisted their loads above the same event's param store
// in the ap_ctrl_none RTL (a USER write, then a fire with the old user). Checked by the ap_ctrl_none RTL test
// (rtl/, ./run.sh rtl), which also caught the other stale-state cases this structure avoids.
static ap_uint<32> p_fv[NSYM], p_edge[NSYM];
static ap_int<35> p_lo[NSYM], p_hi[NSYM];  // fv - edge, fv + edge: computed at the write, off the 'Q' path
static ap_uint<20> p_clip[NSYM];
static ap_uint<31> p_maxpos[NSYM];
static bool p_enable[NSYM];
static bool kill_sw;
static ap_uint<16> user_id = 100;
static ap_uint<32> rate = 1;
static ap_uint<64> ack_ns = 1000000;  // ack_timeout_us * 1000 (reset 1000 us); 0 = no timeout
static bool tdis[NSYM];               // timed out: disabled until the next enable write
// last 'Q' per symbol, as the fields the core uses: flags 8, bid px/qty, ask px/qty (4 x 32), ts 64 = 200 bits
// (not the whole 256-bit message: narrower, and less fanout on its load enable). The 0x10 record's msg is rebuilt
// from these; a 'Q''s reserved bytes are 0 on the wire (protocol.md), so the rebuilt message equals the received one.
static ap_uint<200> top[NSYM];
static bool known[NSYM];
// position and realised edge of buys / sells per symbol, 64-bit two's complement. Separate per-symbol registers,
// written only at the single fill site (see the OE path), so each has its own load enable; the status ports are
// their concatenation.
static ap_int<64> pos64[NSYM], eb[NSYM], es[NSYM];
// max_pos - pos (buy room) and max_pos + pos (sell room), kept up to date at every max_pos write and fill, so
// the 'Q' path has no 64-bit add
static ap_int<64> room_b[NSYM], room_s[NSYM];
static ap_uint<4> last_dec[NSYM];     // reason of the last 0x10 record written (dedup), 0 = none
// outstanding order
static bool o_act[NSYM];
static ap_uint<32> o_tok[NSYM], o_filled[NSYM], o_fv[NSYM];
static ap_uint<1> o_sell[NSYM];
static ap_uint<64> o_sent[NSYM];
// last timed-out order (its late responses still count)
static bool l_act[NSYM];
static ap_uint<32> l_tok[NSYM], l_fv[NSYM];
static ap_uint<1> l_sell[NSYM];
// rate window (index = now_ms, as in the model's floor(now / 1 ms); reset: none) and token
static bool win_ok;
static ap_uint<64> window;
static ap_uint<32> in_window;
static ap_uint<32> next_token = 1;
static ap_uint<32> cnt_timeouts, cnt_late, cnt_unmatched;
// FCS speculation: the dep tag of the last MD input taken (in_word [408:400]); every order carries it
static ap_uint<9> last_dep;


struct Glob { bool kill; ap_uint<16> user; ap_uint<32> rate; ap_uint<64> ack_ns; };

static void log_put(hls::stream<log_word>& lg, ap_uint<8> kind, ap_uint<16> code, ap_uint<32> w20,
                    ap_uint<16> w24, ap_uint<32> aux, msg_t m) {
#pragma HLS INLINE
  log_word r = 0;
  r(79, 72) = kind; r(111, 96) = code;
  r(191, 160) = w20; r(207, 192) = w24; r(255, 224) = aux; r(511, 256) = m;
  lg.write(r);
}

// The 4 compares run in parallel; the rare hits are handled (and logged in symbol order) after.
static void check_timeouts(const Glob& g, hls::stream<log_word>& lg, ap_uint<64> now) {
#pragma HLS INLINE
  ap_uint<NSYM> hit = 0;
  for (int s = 0; s < NSYM; s++) {
#pragma HLS UNROLL
    hit[s] = g.ack_ns != 0 && o_act[s] && ap_uint<64>(now - o_sent[s]) > g.ack_ns;
  }
  if (hit == 0) return;
  for (int s = 0; s < NSYM; s++) {
#pragma HLS UNROLL
    if (hit[s]) {
      cnt_timeouts++;
      log_put(lg, K_ERR, E_TIMEOUT, o_tok[s], s, o_filled[s], 0);
      l_act[s] = true; l_tok[s] = o_tok[s]; l_sell[s] = o_sell[s]; l_fv[s] = o_fv[s];
      o_act[s] = false;
      tdis[s] = true;
    }
  }
}

// One evaluation of symbol s against its last known top: one ev beat, a 0x10 record when it fires or the
// reason changed since the last record for s, and maybe one order.
// For a 'Q' (auxv), tq is its new top: stored here, in the evaluation, and used directly.
static void evaluate(const Glob& g, int s, ap_uint<64> now, ap_uint<64> now_ms, ap_uint<32> aux, bool auxv,
                     ap_uint<200> tq, ap_uint<9> dep, hls::stream<ord_word>& orders, hls::stream<log_word>& lg,
                     hls::stream<ev_word>& ev) {
#pragma HLS INLINE
  ap_uint<32> fv = p_fv[s];
  ap_uint<200> tp = auxv ? tq : top[s];
  top[s] = tp;
  ap_uint<8> flags = tp(7, 0);
  ap_uint<32> bid_px = tp(39, 8), bid_qty = tp(71, 40), ask_px = tp(103, 72), ask_qty = tp(135, 104);
  msg_t t = 0;  // the 'Q' as received
  setf<0, 1>(t, 'Q'); setf<1, 1>(t, flags); setf<4, 2>(t, s);
  setf<8, 4>(t, bid_px); setf<12, 4>(t, bid_qty); setf<16, 4>(t, ask_px); setf<20, 4>(t, ask_qty);
  setf<24, 8>(t, tp(199, 136));
  // all candidate results in parallel; the first failing check wins
  ap_int<35> lo = p_lo[s], hi = p_hi[s];
  bool buy = flags[1] && ap_int<35>(ask_px) <= lo;
  bool sell = flags[0] && ap_int<35>(bid_px) >= hi;
  ap_int<64> q = buy ? ap_int<64>(ask_qty) : ap_int<64>(bid_qty);
  if (ap_int<64>(p_clip[s]) < q) q = p_clip[s];
  ap_int<64> room = buy ? room_b[s] : room_s[s];
  if (room < q) q = room;
  bool new_win = !win_ok || now_ms != window;
  ap_uint<32> inw = new_win ? ap_uint<32>(0) : in_window;
  ap_uint<8> side_c = buy ? 'B' : 'S';

  ap_uint<4> code;
  if (!known[s]) code = D_UNKNOWN;
  else if (g.kill) code = D_KILL;
  else if (!p_enable[s] || p_clip[s] == 0 || tdis[s]) code = D_DISABLED;
  else if (o_act[s]) code = D_OUTST;
  else if (!buy && !sell) code = D_EDGE;
  else if (q <= 0) code = D_POS;
  else if (inw >= g.rate) code = D_RATE;
  else code = D_FIRED;

  // the model updates the window when the rate check is reached (position limit passed)
  if (code == D_RATE || code == D_FIRED) { win_ok = true; window = now_ms; in_window = inw; }
  ev.write(code);
  ap_uint<8> rec_side = (code == D_POS || code == D_RATE || code == D_FIRED) ? side_c : ap_uint<8>(0);
  ap_uint<32> rec_aux = (code == D_RATE || code == D_FIRED) ? ap_uint<32>(q(31, 0)) : ap_uint<32>(0);
  // the order is built unconditionally and the record's msg is a select (no per-branch copy of a 256-bit value)
  ap_uint<32> tok = next_token;
  msg_t o = 0;
  setf<0, 1>(o, 'O'); setf<1, 1>(o, side_c); setf<2, 1>(o, 1); setf<4, 2>(o, s); setf<6, 2>(o, g.user);
  setf<8, 4>(o, tok); setf<12, 4>(o, buy ? ask_px : bid_px); setf<16, 4>(o, q(31, 0));
  msg_t rec_msg = code == D_FIRED ? o : code == D_UNKNOWN ? msg_t(0) : t;
  if (code == D_FIRED) {
    in_window = inw + 1;
    next_token = next_token + 1 == 0 ? ap_uint<32>(1) : ap_uint<32>(next_token + 1);
    o_act[s] = true; o_tok[s] = tok; o_filled[s] = 0; o_sell[s] = !buy; o_sent[s] = now; o_fv[s] = fv;
    ord_word ow = 0;
    ow(255, 0) = o; ow(287, 256) = aux; ow[288] = auxv; ow(297, 289) = dep;
    orders.write(ow);  // the order first: the log record does not hold it up
  }
  if (code == D_FIRED || code != last_dec[s]) {
    last_dec[s] = code;
    log_put(lg, K_DEC, code, fv, (ap_uint<16>(rec_side) << 8) | s, rec_aux, rec_msg);
  }
}

// OE response for symbol k = sym (< NSYM). It only decides: which records to write and whether (and how) the
// position moves. The caller writes the records and does the one fill (see the OE path in strategy()).
struct OeAct {
  bool pre_v; ap_uint<8> pre_kind; ap_uint<16> pre_code; ap_uint<32> pre_aux;  // record before the fill
  bool fill; bool sell; ap_uint<32> fv;                                        // the fill ('E')
  bool post_v;                                                                 // S_DONE after the fill
};
static OeAct oe_resp(int k, msg_t m, ap_uint<8> type, ap_uint<32> token) {
#pragma HLS INLINE
  OeAct a = {false, 0, 0, 0, false, false, 0, false};
  bool exec = type == 'E';
  bool live = o_act[k] && o_tok[k] == token;
  bool late = !live && l_act[k] && l_tok[k] == token;
  bool known_t = type == 'A' || exec || type == 'C' || type == 'J';
  ap_uint<32> q = fld<16, 4>(m);
  if (exec && !live && !late) {
    // a fill that belongs to no known order still moves the position (its own side, the current fv)
    ap_uint<8> es_c = fld<1, 1>(m);
    a.pre_v = true; a.pre_kind = K_ERR; a.pre_code = E_UNMATCHED_FILL; a.pre_aux = q;
    a.fill = es_c == 'B' || es_c == 'S'; a.sell = es_c == 'S'; a.fv = p_fv[k];
  } else if (late && known_t) {
    cnt_late++;
    a.pre_v = true; a.pre_kind = K_ERR; a.pre_code = E_LATE; a.pre_aux = exec ? q : ap_uint<32>(0);
    a.fill = exec; a.sell = l_sell[k]; a.fv = l_fv[k];
    if (type == 'C' || type == 'J' || (exec && fld<28, 4>(m) == 0)) l_act[k] = false;
  } else if (!live || !known_t) {
    cnt_unmatched++;
    a.pre_v = true; a.pre_kind = K_ERR; a.pre_code = E_UNMATCHED; a.pre_aux = 0;
  } else if (exec) {
    o_filled[k] += q;
    a.fill = true; a.sell = o_sell[k]; a.fv = o_fv[k];
    if (fld<28, 4>(m) == 0) { a.post_v = true; o_act[k] = false; }
  } else if (type == 'C' || type == 'J') {
    a.pre_v = true; a.pre_kind = K_STATE; a.pre_code = S_DONE; a.pre_aux = o_filled[k];
    o_act[k] = false;
  }
  return a;
}

void strategy(hls::stream<in_word>& in, hls::stream<prm_word>& prm, hls::stream<ord_word>& orders,
              hls::stream<log_word>& log, hls::stream<ev_word>& ev, ap_uint<64> now_ns, ap_uint<64> now_ms,
              ap_uint<128>* pos_o, ap_uint<256>* eb_o, ap_uint<256>* es_o, ap_uint<32>* n_timeouts,
              ap_uint<32>* n_late, ap_uint<32>* n_unmatched
#ifdef ST_CTRL_HS
              , bool cosim_prm
#endif
) {
// Co-sim does not take ap_ctrl_none with scalar ports; hls_config_cosim.cfg builds ap_ctrl_hs.
#ifdef ST_CTRL_HS
#pragma HLS INTERFACE mode=ap_ctrl_hs port=return
#else
#pragma HLS INTERFACE mode=ap_ctrl_none port=return
#endif
#pragma HLS INTERFACE mode=ap_fifo port=in
#pragma HLS INTERFACE mode=ap_fifo port=prm  // like in: both visible to the arbitration in the same cycle (prm first)
#pragma HLS INTERFACE mode=axis port=orders
#pragma HLS INTERFACE mode=axis port=log
#pragma HLS INTERFACE mode=axis port=ev  // registered (regslice); the shell ties ev_TREADY high
// The ap_none levels: plain (no INTERFACE register; that produced stale "_load_load" copies of state, see the
// state comment). now_ns / now_ms come from the shell's flops; the status outputs go to its snapshot flops.
#pragma HLS INTERFACE mode=ap_none port=now_ns
#pragma HLS INTERFACE mode=ap_none port=now_ms
#pragma HLS INTERFACE mode=ap_none port=pos_o
#pragma HLS INTERFACE mode=ap_none port=eb_o
#pragma HLS INTERFACE mode=ap_none port=es_o
#pragma HLS INTERFACE mode=ap_none port=n_timeouts
#pragma HLS INTERFACE mode=ap_none port=n_late
#pragma HLS INTERFACE mode=ap_none port=n_unmatched
#pragma HLS ARRAY_PARTITION variable=p_fv type=complete
#pragma HLS ARRAY_PARTITION variable=p_edge type=complete
#pragma HLS ARRAY_PARTITION variable=p_lo type=complete
#pragma HLS ARRAY_PARTITION variable=p_hi type=complete
#pragma HLS ARRAY_PARTITION variable=p_clip type=complete
#pragma HLS ARRAY_PARTITION variable=p_maxpos type=complete
#pragma HLS ARRAY_PARTITION variable=p_enable type=complete
#pragma HLS ARRAY_PARTITION variable=tdis type=complete
#pragma HLS ARRAY_PARTITION variable=top type=complete
#pragma HLS ARRAY_PARTITION variable=known type=complete
#pragma HLS ARRAY_PARTITION variable=room_b type=complete
#pragma HLS ARRAY_PARTITION variable=room_s type=complete
#pragma HLS ARRAY_PARTITION variable=pos64 type=complete
#pragma HLS ARRAY_PARTITION variable=eb type=complete
#pragma HLS ARRAY_PARTITION variable=es type=complete
#pragma HLS ARRAY_PARTITION variable=last_dec type=complete
#pragma HLS ARRAY_PARTITION variable=o_act type=complete
#pragma HLS ARRAY_PARTITION variable=o_tok type=complete
#pragma HLS ARRAY_PARTITION variable=o_filled type=complete
#pragma HLS ARRAY_PARTITION variable=o_fv type=complete
#pragma HLS ARRAY_PARTITION variable=o_sell type=complete
#pragma HLS ARRAY_PARTITION variable=o_sent type=complete
#pragma HLS ARRAY_PARTITION variable=l_act type=complete
#pragma HLS ARRAY_PARTITION variable=l_tok type=complete
#pragma HLS ARRAY_PARTITION variable=l_fv type=complete
#pragma HLS ARRAY_PARTITION variable=l_sell type=complete

  // Wait for an event; a parameter write goes first. The co-sim build (ap_ctrl_hs) is told which stream has
  // the event instead: the co-sim stream feed does not present data to a core that polls empty() before
  // reading (it hangs at transaction 0). Everything after the choice is the same code.
#ifdef ST_CTRL_HS
  bool take_prm = cosim_prm;
#else
  // no busy-wait loop: with ap_ctrl_none the body restarts every cycle anyway. (A while(empty) loop here made
  // HLS 2024.2 emit registered "_load_load" copies of the state in the decision state, which fed the next
  // event a one-event-stale value: R3's stale-top and MAX_POS bugs.)
#ifdef ST_X_POLL
  // hls-profile experiment: take the event in the polling state itself (read_nb), not one state later
  prm_word pw_nb; in_word iw_nb;
  bool take_prm = prm.read_nb(pw_nb);
  bool got_in = false;
  if (!take_prm) got_in = in.read_nb(iw_nb);
  if (!take_prm && !got_in) return;
#else
  bool has_prm = !prm.empty(), has_in = !in.empty();
  if (!has_prm && !has_in) return;
  bool take_prm = has_prm;
#endif
#endif
  ap_uint<64> now = now_ns, ms = now_ms;  // latched once per event
  Glob g = {kill_sw, user_id, rate, ack_ns};  // the globals, read once; a param write updates g and the statics
  // Evaluations requested by this event, done once at the end: one call site, a constant symbol index per
  // unrolled instance. Calling evaluate() from three branches with a variable symbol index made HLS keep
  // branch-local copies of the per-symbol state, which in the ap_ctrl_none RTL were stale or never loaded
  // (R3's integration: FIRED on a pre-gap top after a param write; FIRED past max_pos after a MAX_POS write).
  ap_uint<NSYM> evmask = 0;
  ap_uint<32> eaux = 0;
  bool eauxv = false;
  // An OE response is handled after the evaluations (it never requests one), so its records and fill are not on
  // the 'Q' path: HLS pads every arm of a branch to the length of the longest before the join.
  bool is_oe = false;
  msg_t m = 0;
  ap_uint<8> type = 0;
  ap_uint<16> sym = 0;
  ap_uint<2> s = 0;
  ap_uint<200> tq = 0;
  ap_uint<9> dep = last_dep;  // a parameter write fires on the tops of the last MD input: its dep
  if (take_prm) {
    // ---- parameter write ----
#ifdef ST_X_POLL
    prm_word pw = pw_nb;
#else
    prm_word pw = prm.read();
#endif
    ap_uint<8> id = pw(7, 0), sym = pw(15, 8);
    ap_uint<32> v = pw(47, 16);
    check_timeouts(g, log, now);
    bool per_sym = id >= P_FV && id <= P_ENABLE;
    bool global = id == P_KILL || id == P_USER || id == P_RATE || id == P_ACK;
    if ((!per_sym && !global) || (per_sym && sym >= NSYM)) {
      log_put(log, K_ERR, E_BAD_PARAM, id, sym, v, 0);
    } else {
      ap_uint<2> s = sym(1, 0);
      if (per_sym) {
        if (id == P_CLIP) v = v > MAXQTY ? ap_uint<32>(MAXQTY) : v;
        else if (id == P_MAXPOS) v = v > MAXPOS ? ap_uint<32>(MAXPOS) : v;
        else if (id == P_ENABLE) v = v != 0;
        for (int k = 0; k < NSYM; k++) {  // constant symbol index (see evmask)
#pragma HLS UNROLL
          if (k == s) {
            if (id == P_FV) p_fv[k] = v;
            if (id == P_EDGE) p_edge[k] = v;
            if (id == P_FV || id == P_EDGE) {
              ap_uint<32> f = id == P_FV ? v : p_fv[k], e = id == P_EDGE ? v : p_edge[k];
              p_lo[k] = ap_int<35>(f) - ap_int<35>(e);
              p_hi[k] = ap_int<35>(f) + ap_int<35>(e);
            }
            if (id == P_CLIP) p_clip[k] = v;
            if (id == P_MAXPOS) {
              p_maxpos[k] = v;
              room_b[k] = ap_int<64>(v) - pos64[k];
              room_s[k] = ap_int<64>(v) + pos64[k];
            }
            if (id == P_ENABLE) { p_enable[k] = v != 0; tdis[k] = false; }
          }
        }
      } else if (id == P_KILL) { v = v != 0; g.kill = v != 0; }
      else if (id == P_USER) { v = v(15, 0); g.user = v(15, 0); }
      else if (id == P_RATE) g.rate = v;
      else g.ack_ns = ap_uint<64>(v) * 1000;
      kill_sw = g.kill; user_id = g.user; rate = g.rate; ack_ns = g.ack_ns;
      log_put(log, K_STATE, S_PARAM, id, per_sym ? ap_uint<16>(sym) : ap_uint<16>(0), v, 0);
      evmask = per_sym ? ap_uint<NSYM>(ap_uint<NSYM>(1) << s) : ap_uint<NSYM>((1 << NSYM) - 1);
    }
  } else {
#ifdef ST_X_POLL
    in_word iw = iw_nb;
#else
    in_word iw = in.read();
#endif
    m = iw(255, 0);
    ap_uint<64> rx_ts = iw(383, 320);  // tag = {rx_ts[63:0], peer_ip, peer_port, dgram_id}, MSB first
    ap_uint<16> flags = iw(399, 384);
    type = fld<0, 1>(m);
    sym = fld<4, 2>(m);
    s = sym(1, 0);
    check_timeouts(g, log, now);
#ifdef ST_X_SKIP
    // hls-profile experiment: an MD message that is not a 'Q' and opens no gap / epoch only moves last_dep
    // (one exit: an ap_none port written on two paths is X between them in the RTL)
    if ((flags & IN_MD) && !(flags & (IN_GAP | IN_EPOCH)) && type != 'Q') {
      last_dep = iw(408, 400);
    } else
#endif
    if (flags & IN_MD) {
      // ---- market data ----
      dep = iw(408, 400);
      last_dep = dep;
      bool gap = flags & IN_GAP, ep = flags & IN_EPOCH;
      if (gap || ep) log_put(log, K_STATE, S_TOPS_UNKNOWN, 0, 0, (gap ? 1 : 0) | (ep ? 2 : 0), 0);
      // straight-line (no per-symbol branches: HLS gave each branch its own FSM state, all on the 'Q' path)
      // the new top itself is stored by the evaluation (evaluate(), auxv)
      bool isq = type == 'Q' && sym < NSYM;
      tq(7, 0) = fld<1, 1>(m); tq(135, 8) = m(191, 64); tq(199, 136) = fld<24, 8>(m);
      for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
        known[k] = (isq && k == s) || (known[k] && !gap && !ep);
      }
      evmask = isq ? ap_uint<NSYM>(ap_uint<NSYM>(1) << s) : ap_uint<NSYM>(0);
      eaux = rx_ts(31, 0);
      eauxv = isq;
    } else {
      is_oe = true;
    }
  }
  if (evmask != 0) {  // one check for an event without evaluations (an OE response), not one per symbol
    for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
      if (evmask[k]) evaluate(g, k, now, ms, eaux, eauxv, tq, dep, orders, log, ev);
    }
  }
  if (is_oe) {
    // ---- OE response ----
    // The branches only decide (oe_resp); the records and the fill are written once here, in a fixed order:
    // [error / late / done record] [fill: position record] [S_DONE when the fill ends the order]. One fill site,
    // so the position / edge registers have a single update and no per-branch copies.
    ap_uint<32> token = fld<8, 4>(m), q = fld<16, 4>(m), px = fld<12, 4>(m);
    OeAct a;
    if (sym >= NSYM) {
      cnt_unmatched++;
      a = {true, K_ERR, E_UNMATCHED, 0, false, false, 0, false};
    } else {
      a = oe_resp(s, m, type, token);
    }
    if (a.pre_v) log_put(log, a.pre_kind, a.pre_code, token, sym, a.pre_aux, m);
    // every 'E' moves position and realised edge (fv: the order's, or the current one for an unmatched 'E').
    // The sums are 64-bit two's complement and wrap (architecture.md "Position and edge"): d * q is 34 x 34
    // bits, truncated to 64, as the model's explicitly wrapping arithmetic. Straight-line selects, no per-symbol
    // branches (each branch would be an FSM state).
    ap_int<34> d = a.sell ? ap_int<34>(ap_int<34>(px) - ap_int<34>(a.fv))
                          : ap_int<34>(ap_int<34>(a.fv) - ap_int<34>(px));
    ap_int<64> e = ap_int<64>(d * ap_int<34>(q));
    ap_int<64> op = pos64[s];
    ap_int<64> np = a.sell ? ap_int<64>(op - q) : ap_int<64>(op + q);
    for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
      bool hit = a.fill && k == s;
      pos64[k] = hit ? np : pos64[k];
      room_b[k] = hit ? (a.sell ? ap_int<64>(room_b[k] + q) : ap_int<64>(room_b[k] - q)) : room_b[k];
      room_s[k] = hit ? (a.sell ? ap_int<64>(room_s[k] - q) : ap_int<64>(room_s[k] + q)) : room_s[k];
      es[k] = hit && a.sell ? ap_int<64>(es[k] + e) : es[k];
      eb[k] = hit && !a.sell ? ap_int<64>(eb[k] + e) : eb[k];
    }
    if (a.fill) log_put(log, K_STATE, S_POSITION, np(31, 0), sym, q, m);
    if (a.post_v) log_put(log, K_STATE, S_DONE, token, sym, o_filled[s], m);
    // 'A': nothing to record
  }
  ap_uint<128> po; ap_uint<256> bo, so;
  for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
    po(32 * k + 31, 32 * k) = pos64[k](31, 0);
    bo(64 * k + 63, 64 * k) = eb[k];
    so(64 * k + 63, 64 * k) = es[k];
  }
  *pos_o = po; *eb_o = bo; *es_o = so;
  *n_timeouts = cnt_timeouts; *n_late = cnt_late; *n_unmatched = cnt_unmatched;
}
