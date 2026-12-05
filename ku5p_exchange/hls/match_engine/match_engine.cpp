// match_engine.cpp - ku5p_exchange matching engine (Vitis HLS 2024.2). See README.md.
// One call = one input message processed to completion (ap_ctrl_none: the hardware restarts the
// body immediately, blocking on the input stream). Version 0: functional, no throughput tuning.
#include "me_types.h"

using namespace me;

// ---- latency options (ME_FAST, default 1; build with -DME_FAST=0 for the v0 schedule) ----------------------
// With ME_FAST (hls-profile, 2026-12-04; in handshake -> 'A' 24 -> 4 cycles passive, 16 -> 4 IOC):
// - every helper is inlined (no sub-FSM call / return states);
// - an 'O''s 'A' is written at once, with `last` computed up front (no other OE word follows iff the order does
//   not cross and is not IOC), instead of waiting in the one-deep output buffer for the next OE word;
// - the slot the next allocation takes and its generation are kept in registers (pf_s / pf_g), so the 'A' needs
//   no free-list or order-table read.
// The output streams are identical word for word either way (C-sim / co-sim against the golden model).
#ifndef ME_FAST
#define ME_FAST 1
#endif
#if ME_FAST
#define XINL _Pragma("HLS INLINE")
#else
#define XINL
#endif

typedef ap_uint<14> slot_t;
typedef ap_uint<12> poff_t;
typedef ap_uint<34> lqty_t;  // level total: 16384 x (2^20-1) fits in 34 bits

// ---- packed records -------------------------------------------------------------------------
// level: [13:0] head, [27:14] tail, [61:28] total qty
struct Lvl { slot_t head, tail; lqty_t qty; };
static Lvl lvl_unpack(ap_uint<62> w) { Lvl l; l.head = w(13, 0); l.tail = w(27, 14); l.qty = w(61, 28); return l; }
static ap_uint<62> lvl_pack(const Lvl& l) { ap_uint<62> w; w(13, 0) = l.head; w(27, 14) = l.tail; w(61, 28) = l.qty; return w; }

// order: [19:0] leaves, [35:20] user, [67:36] token, [85:68] gen, [97:86] poff, [98] side,
//        [100:99] sym, [101] valid, [105:102] session
struct Ord {
  ap_uint<20> leaves; ap_uint<16> user; ap_uint<32> token; ap_uint<18> gen; poff_t poff;
  ap_uint<1> side; ap_uint<2> sym; ap_uint<1> valid; ap_uint<4> sess;
};
static Ord ord_unpack(ap_uint<106> w) {
  Ord o;
  o.leaves = w(19, 0); o.user = w(35, 20); o.token = w(67, 36); o.gen = w(85, 68); o.poff = w(97, 86);
  o.side = w[98]; o.sym = w(100, 99); o.valid = w[101]; o.sess = w(105, 102);
  return o;
}
static ap_uint<106> ord_pack(const Ord& o) {
  ap_uint<106> w;
  w(19, 0) = o.leaves; w(35, 20) = o.user; w(67, 36) = o.token; w(85, 68) = o.gen; w(97, 86) = o.poff;
  w[98] = o.side; w(100, 99) = o.sym; w[101] = o.valid; w(105, 102) = o.sess;
  return w;
}

// ---- state ----------------------------------------------------------------------------------
// (this engine's books and slots only: NLBOOK / NLSLOT, see me_types.h; slot_t holds a LOCAL slot)
static ap_uint<62> lvl_mem[NLBOOK * NLVL];  // valid only where the bitmap bit is set
static ap_uint<106> ord_mem[NLSLOT];
static slot_t nxt_mem[NLSLOT];
static slot_t prv_mem[NLSLOT];
static slot_t free_stack[NLSLOT];
static ap_uint<64> bm_mem[NLBOOK * 64];     // level non-empty bits
static ap_uint<64> summ[NLBOOK];            // bit w: bm word w != 0
static poff_t best[NLBOOK];
static bool best_ok[NLBOOK];
static ap_uint<32> band_base[NSYM] = {DEFAULT_BASE, DEFAULT_BASE, DEFAULT_BASE, DEFAULT_BASE};
static bool halted[NSYM];
static ap_uint<15> sp;          // free stack depth
static ap_uint<15> hwm;         // next never-used slot
static ap_uint<32> match_id;    // fills of this engine in this epoch (k); the id on the wire is mid(match_id)
static bool full_logged;
#if ME_FAST
// the slot the next allocation will take (top of the free stack, else hwm) and its
// current generation, refreshed at the end of every message that can change them. Power-up: slot 0, gen 0
// (sp = hwm = 0 and the order table is zero), so it is always valid.
static slot_t pf_s;
static ap_uint<18> pf_g;
static void pf_refresh() {
  XINL
  slot_t n = sp != 0 ? free_stack[sp - 1] : slot_t(hwm(13, 0));
  pf_s = n;
  pf_g = ord_unpack(ord_mem[n]).gen;
}
#endif

// ---- helpers --------------------------------------------------------------------------------
static ap_uint<6> hi_bit(ap_uint<64> x) {
  XINL
  ap_uint<6> r = 0;
  for (int i = 0; i < 64; i++) {
#pragma HLS UNROLL
    if (x[i]) r = i;
  }
  return r;
}
static ap_uint<6> lo_bit(ap_uint<64> x) {
  XINL
  ap_uint<6> r = 0;
  for (int i = 63; i >= 0; i--) {
#pragma HLS UNROLL
    if (x[i]) r = i;
  }
  return r;
}

static ap_uint<15> lidx(ap_uint<3> b, poff_t p) { return (ap_uint<15>(b) << 12) | p; }
// local book index of (global symbol, side)
static ap_uint<3> bk(ap_uint<2> sym, ap_uint<1> side) { return (ap_uint<3>(sym / NENG) << 1) | side; }
// does this engine own the (valid) symbol
static bool owns(ap_uint<16> sym16) { return sym16 < NSYM && (NENG == 1 || sym16 % NENG == ENG); }
// match id on the wire for this engine's k-th fill
static ap_uint<32> mid(ap_uint<32> k) { return (k - 1) * NENG + 1 + ENG; }

static void bm_set(ap_uint<3> b, poff_t p) {
  XINL
  ap_uint<9> wi = (ap_uint<9>(b) << 6) | p(11, 6);
  ap_uint<64> w = bm_mem[wi];
  w[p(5, 0)] = 1;
  bm_mem[wi] = w;
  ap_uint<64> s = summ[b];
  s[p(11, 6)] = 1;
  summ[b] = s;
  // new non-empty level: best = max (bids) / min (asks)
  if (!best_ok[b] || (b[0] == 0 ? p > best[b] : p < best[b])) { best[b] = p; best_ok[b] = true; }
}

// Clear a level's bit; if it was the best, find the next best from the bitmap.
static void bm_clear(ap_uint<3> b, poff_t p) {
  XINL
  ap_uint<9> wi = (ap_uint<9>(b) << 6) | p(11, 6);
  ap_uint<64> w = bm_mem[wi];
  w[p(5, 0)] = 0;
  bm_mem[wi] = w;
  ap_uint<64> s = summ[b];
  if (w == 0) s[p(11, 6)] = 0;
  summ[b] = s;
  if (best[b] == p) {
    if (s == 0) {
      best_ok[b] = false;
    } else {
      ap_uint<6> wn = b[0] == 0 ? hi_bit(s) : lo_bit(s);
      ap_uint<64> ww = bm_mem[(ap_uint<9>(b) << 6) | wn];
      ap_uint<6> bn = b[0] == 0 ? hi_bit(ww) : lo_bit(ww);
      best[b] = (poff_t(wn) << 6) | bn;
    }
  }
}

struct Top { ap_uint<8> flags; ap_uint<32> bpx, bqty, apx, aqty; };
static ap_uint<32> sat32(lqty_t q) { return q > lqty_t(0xFFFFFFFFu) ? ap_uint<32>(0xFFFFFFFFu) : ap_uint<32>(q); }
static Top get_top(ap_uint<2> sym) {
  XINL
  Top t; t.flags = 0; t.bpx = 0; t.bqty = 0; t.apx = 0; t.aqty = 0;
  ap_uint<3> bb = bk(sym, 0), ab = bb | 1;
  if (best_ok[bb]) {
    t.flags[0] = 1; t.bpx = band_base[sym] + best[bb];
    t.bqty = sat32(lvl_unpack(lvl_mem[lidx(bb, best[bb])]).qty);
  }
  if (best_ok[ab]) {
    t.flags[1] = 1; t.apx = band_base[sym] + best[ab];
    t.aqty = sat32(lvl_unpack(lvl_mem[lidx(ab, best[ab])]).qty);
  }
  return t;
}
static bool top_eq(const Top& a, const Top& b) {
  return a.flags == b.flags && a.bpx == b.bpx && a.bqty == b.bqty && a.apx == b.apx && a.aqty == b.aqty;
}
static msg_t q_msg(ap_uint<2> sym, const Top& t, ap_uint<64> ts) {
  msg_t m = 0;
  setf<0, 1>(m, 'Q'); setf<1, 1>(m, t.flags); setf<4, 2>(m, sym);
  setf<8, 4>(m, t.bpx); setf<12, 4>(m, t.bqty); setf<16, 4>(m, t.apx); setf<20, 4>(m, t.aqty);
  setf<24, 8>(m, ts);
  return m;
}

// s = local slot; the ref carries the global slot s * NENG + ENG
static ap_uint<32> make_ref(ap_uint<18> gen, slot_t s) {
  return (ap_uint<32>(gen) << 14) | (ap_uint<14>(s * NENG) | ap_uint<14>(ENG));
}
static ap_uint<8> side_char(ap_uint<1> side) { return side == 0 ? 'B' : 'S'; }

// Output with a one-deep hold, so the last word of an input message gets last = 1.
struct Out {
  ap_uint<16> dgram;  // input's dgram_id, copied onto every OE output
  bool oe_have, md_have;
  bool clr;           // CLEAR outputs: tagged for ex_earb (NENG > 1)
  oe_word oe_pend;
  md_word md_pend;
};
static void oe_put(hls::stream<oe_word>& s, Out& o, msg_t m, ap_uint<4> sess, bool epoch) {
  XINL
  if (o.oe_have) s.write(o.oe_pend);
  oe_word w = 0;
  w(255, 0) = m; w(259, 256) = sess; w[261] = epoch; w(277, 262) = o.dgram;
  if (NENG > 1) w[278] = o.clr && !epoch;
  o.oe_pend = w; o.oe_have = true;
}
static void md_put(hls::stream<md_word>& s, Out& o, msg_t m, bool snap, bool epoch) {
  XINL
  if (o.md_have) s.write(o.md_pend);
  md_word w = 0;
  w(255, 0) = m; w[257] = snap; w[258] = epoch;
  if (NENG > 1) w[259] = o.clr && !epoch;
  o.md_pend = w; o.md_have = true;
}
static void out_flush(hls::stream<oe_word>& oe, hls::stream<md_word>& md, Out& o) {
  XINL
  if (o.oe_have) { o.oe_pend[260] = 1; oe.write(o.oe_pend); }
  if (o.md_have) { o.md_pend[256] = 1; md.write(o.md_pend); }
}

static void log_put(hls::stream<log_word>& s, ap_uint<64> ts, ap_uint<8> kind, ap_uint<4> lane,
                    ap_uint<16> code, ap_uint<32> w0, ap_uint<16> w1, ap_uint<32> aux, msg_t m) {
  XINL
  log_word r = 0;
  r(63, 0) = ts; r(71, 64) = 1; r(79, 72) = kind; r(87, 80) = lane; r(111, 96) = code;
  r(191, 160) = w0; r(207, 192) = w1; r(255, 224) = aux; r(511, 256) = m;
  s.write(r);
}

static void slot_free(slot_t s) {
  XINL
  free_stack[sp] = s;
  sp++;
  full_logged = false;
}

// Remove a resting order from its level (any position).
static void unlink(slot_t s, const Ord& o) {
  XINL
  ap_uint<3> b = bk(o.sym, o.side);
  ap_uint<15> li = lidx(b, o.poff);
  Lvl l = lvl_unpack(lvl_mem[li]);
  bool is_h = l.head == s, is_t = l.tail == s;
  if (is_h && is_t) {
    bm_clear(b, o.poff);
  } else {
    slot_t n = nxt_mem[s], p = prv_mem[s];
    if (is_h) l.head = n; else nxt_mem[p] = n;
    if (is_t) l.tail = p; else prv_mem[n] = p;
    l.qty -= o.leaves;
    lvl_mem[li] = lvl_pack(l);
  }
}

// ---- top ------------------------------------------------------------------------------------
void match_engine(hls::stream<in_word>& in, hls::stream<oe_word>& oe_out,
                  hls::stream<md_word>& md_out, hls::stream<log_word>& log_out,
                  ap_uint<64> now_ns) {
// Co-sim does not take ap_ctrl_none with a scalar input; the co-sim build (hls_config_cosim.cfg)
// uses ap_ctrl_hs, everything else identical.
#ifdef ME_CTRL_HS
#pragma HLS INTERFACE mode=ap_ctrl_hs port=return
#else
#pragma HLS INTERFACE mode=ap_ctrl_none port=return
#endif
#pragma HLS INTERFACE mode=axis port=in
#pragma HLS INTERFACE mode=axis register_mode=both port=oe_out   // register_mode: see me_types.h (symeng)
#pragma HLS INTERFACE mode=axis register_mode=both port=md_out
#pragma HLS INTERFACE mode=axis register_mode=both port=log_out
#pragma HLS INTERFACE mode=ap_none port=now_ns
#pragma HLS BIND_STORAGE variable=lvl_mem type=ram_2p impl=uram
#pragma HLS BIND_STORAGE variable=ord_mem type=ram_2p impl=uram
#pragma HLS BIND_STORAGE variable=nxt_mem type=ram_2p impl=bram
#pragma HLS BIND_STORAGE variable=prv_mem type=ram_2p impl=bram
#pragma HLS BIND_STORAGE variable=free_stack type=ram_2p impl=bram
#pragma HLS BIND_STORAGE variable=bm_mem type=ram_2p impl=lutram
#pragma HLS ARRAY_PARTITION variable=summ type=complete
#pragma HLS ARRAY_PARTITION variable=best type=complete
#pragma HLS ARRAY_PARTITION variable=best_ok type=complete
#pragma HLS ARRAY_PARTITION variable=band_base type=complete
#pragma HLS ARRAY_PARTITION variable=halted type=complete

  in_word iw = in.read();
  msg_t m = iw(255, 0);
  ap_uint<2> src = iw(257, 256);
  ap_uint<4> sess = iw(261, 258);
  ap_uint<4> lane = iw(265, 262);
  ap_uint<64> ts = now_ns;  // latched once: every output of this input carries this ts
  ap_uint<8> type = fld<0, 1>(m);
  Out out; out.dgram = iw(281, 266); out.oe_have = false; out.md_have = false; out.clr = false; out.oe_pend = 0; out.md_pend = 0;

  if (src == SRC_CTRL) {
    if (type == CTL_CLEAR) {
      bool had[NLSYM];
      for (int s = 0; s < NLSYM; s++) had[s] = false;
      ap_uint<15> n = 0;
      out.clr = true;
    clear_books:
      for (int b = 0; b < NLBOOK; b++) {
      clear_level:
        while (best_ok[b]) {
          ap_uint<15> li = lidx(b, best[b]);
          Lvl l = lvl_unpack(lvl_mem[li]);
          slot_t h = l.head;
          Ord o = ord_unpack(ord_mem[h]);
          ap_uint<32> ref = make_ref(o.gen, h);
          msg_t c = 0;
          setf<0, 1>(c, 'C'); setf<1, 1>(c, 'K'); setf<4, 2>(c, o.sym); setf<6, 2>(c, o.user);
          setf<8, 4>(c, o.token); setf<16, 4>(c, o.leaves); setf<20, 4>(c, ref); setf<24, 8>(c, ts);
          oe_put(oe_out, out, c, o.sess, false);
          msg_t x = 0;
          setf<0, 1>(x, 'X'); setf<1, 1>(x, side_char(o.side)); setf<4, 2>(x, o.sym);
          setf<8, 4>(x, ref); setf<12, 4>(x, o.leaves); setf<24, 8>(x, ts);
          md_put(md_out, out, x, false, false);
          o.valid = 0;
          ord_mem[h] = ord_pack(o);
          if (h == l.tail) {
            bm_clear(b, best[b]);
          } else {
            l.head = nxt_mem[h];
            l.qty -= o.leaves;
            lvl_mem[li] = lvl_pack(l);
          }
          had[b >> 1] = true;
          n++;
        }
      }
    clear_q:
      for (int s = 0; s < NLSYM; s++) {
        if (had[s]) md_put(md_out, out, q_msg(s * NENG + ENG, get_top(s * NENG + ENG), ts), false, false);
      }
      oe_put(oe_out, out, 0, 0, true);
      md_put(md_out, out, 0, false, true);
      sp = 0; hwm = 0; match_id = 0; full_logged = false;
#if ME_FAST
      pf_refresh();
#endif
      log_put(log_out, ts, LOG_STATE, lane, EV_CLEAR_DONE, 1, 0, n, m);
    } else if (type == CTL_BAND) {
      ap_uint<16> sym = fld<4, 2>(m);
      ap_uint<32> base = fld<12, 4>(m);
      // applied only while both books are empty and the band fits in u32 (base + 4095 <= 2^32-1)
      if (owns(sym) && !best_ok[bk(sym, 0)] && !best_ok[bk(sym, 1)] &&
          base <= ap_uint<32>(0xFFFFFFFFu - (NLVL - 1))) {
        band_base[sym] = base;
        log_put(log_out, ts, LOG_STATE, lane, EV_BAND_SET, base, sym, 0, m);
      } else {
        log_put(log_out, ts, LOG_ERROR, lane, EV_BAND_IGNORED, base, sym, 0, m);
      }
    } else if (type == CTL_HALT) {
      ap_uint<16> sym = fld<4, 2>(m);
      bool h = fld<1, 1>(m) != 0;
      if (sym < NSYM) {
        halted[sym] = h;
        log_put(log_out, ts, LOG_STATE, lane, EV_HALT, h ? 1 : 0, sym, 0, m);
      } else {
        log_put(log_out, ts, LOG_ERROR, lane, EV_BAD_CTRL, type, sym, 0, m);
      }
    } else if (type == CTL_SNAP) {
    snap_q:
      for (int s = 0; s < NLSYM; s++) md_put(md_out, out, q_msg(s * NENG + ENG, get_top(s * NENG + ENG), ts), true, false);
    } else {
      log_put(log_out, ts, LOG_ERROR, lane, EV_BAD_CTRL, type, fld<4, 2>(m), 0, m);
    }
    out_flush(oe_out, md_out, out);
    return;
  }

  // ---- order entry ----
  ap_uint<16> sym16 = fld<4, 2>(m);
  ap_uint<16> user = fld<6, 2>(m);
  ap_uint<32> token = fld<8, 4>(m);
  ap_uint<2> sym = sym16(1, 0);
  ap_uint<8> rej = 0;

  if (type == 'O') {
    ap_uint<8> side_c = fld<1, 1>(m), tif = fld<2, 1>(m);
    ap_uint<32> price = fld<12, 4>(m), qty = fld<16, 4>(m);
    ap_uint<32> d = price - band_base[sym];
    bool full = sp == 0 && hwm == NLSLOT;
    if (!owns(sym16)) rej = 'S';
    else if ((side_c != 'B' && side_c != 'S') || tif > 1) rej = 'D';
    else if (qty == 0 || qty > MAXQTY) rej = 'Q';
    else if (halted[sym]) rej = 'H';
    else if (d >= NLVL) rej = 'P';
    else if (full) rej = 'F';

    if (rej == 'F' && !full_logged) {
      log_put(log_out, ts, LOG_STATE, lane, EV_BOOK_FULL, 0, sym16, NLSLOT, m);
      full_logged = true;
    }
    if (rej == 0) {
      // allocate a slot: LIFO free list, else the next never-used slot
      slot_t s;
      ap_uint<18> gen;
#if ME_FAST
      s = pf_s;
      if (sp != 0) sp--; else hwm++;
      ap_uint<18> g = pf_g;
#else
      if (sp != 0) {
        sp--;
        s = free_stack[sp];
      } else {
        s = hwm(13, 0);
        hwm++;
      }
      // +1 on every allocation, never reset (CLEAR keeps it): the order table powers up as 0
      // (URAM is zero after configuration), so the first allocation of a slot gets gen 1.
      ap_uint<18> g = ord_unpack(ord_mem[s]).gen;
#endif
      gen = g == GENMAX ? ap_uint<18>(1) : ap_uint<18>(g + 1);
      ap_uint<32> ref = make_ref(gen, s);
      ap_uint<1> side = side_c == 'S';
      poff_t poff = d(11, 0);
      Top before = get_top(sym);

      msg_t a = 0;
      setf<0, 1>(a, 'A'); setf<1, 1>(a, side_c); setf<2, 1>(a, tif); setf<4, 2>(a, sym16);
      setf<6, 2>(a, user); setf<8, 4>(a, token); setf<12, 4>(a, price); setf<16, 4>(a, qty);
      setf<20, 4>(a, ref); setf<24, 8>(a, ts);
      ap_uint<20> leaves = qty(19, 0);
      ap_uint<3> opp = bk(sym, side ^ 1);
#if ME_FAST
      {
        bool cross = best_ok[opp] && (side == 0 ? best[opp] <= poff : best[opp] >= poff);
        oe_word w = 0;
        w(255, 0) = a; w(259, 256) = sess; w[260] = !cross && tif != 1; w(277, 262) = out.dgram;
#ifdef ME_MUT_LAST
        w[260] = !cross;  // mutant (verification only): ignores IOC
#endif
#ifdef ME_MUT_DG
        w(277, 262) = 0;  // mutant (verification only): 'A' without the input's dgram_id
#endif
        oe_out.write(w);
      }
#else
      oe_put(oe_out, out, a, sess, false);
#endif
    match_loop:
      while (leaves != 0 && best_ok[opp] && (side == 0 ? best[opp] <= poff : best[opp] >= poff)) {
        poff_t bp = best[opp];
        ap_uint<15> li = lidx(opp, bp);
        Lvl l = lvl_unpack(lvl_mem[li]);
        slot_t h = l.head;
        Ord o = ord_unpack(ord_mem[h]);
        ap_uint<20> q = leaves < o.leaves ? leaves : o.leaves;
        match_id++;
        ap_uint<32> px = band_base[sym] + bp;
        ap_uint<32> rref = make_ref(o.gen, h);
        o.leaves -= q;
        leaves -= q;
        l.qty -= q;

        msg_t er = 0;
        setf<0, 1>(er, 'E'); setf<1, 1>(er, side_char(o.side)); setf<2, 1>(er, 'A'); setf<4, 2>(er, sym16);
        setf<6, 2>(er, o.user); setf<8, 4>(er, o.token); setf<12, 4>(er, px); setf<16, 4>(er, q);
        setf<20, 4>(er, rref); setf<24, 4>(er, mid(match_id)); setf<28, 4>(er, o.leaves);
        oe_put(oe_out, out, er, o.sess, false);
        msg_t ea = 0;
        setf<0, 1>(ea, 'E'); setf<1, 1>(ea, side_c); setf<2, 1>(ea, 'R'); setf<4, 2>(ea, sym16);
        setf<6, 2>(ea, user); setf<8, 4>(ea, token); setf<12, 4>(ea, px); setf<16, 4>(ea, q);
        setf<20, 4>(ea, ref); setf<24, 4>(ea, mid(match_id)); setf<28, 4>(ea, leaves);
        oe_put(oe_out, out, ea, sess, false);
        msg_t me = 0;
        setf<0, 1>(me, 'E'); setf<1, 1>(me, side_char(o.side)); setf<4, 2>(me, sym16);
        setf<8, 4>(me, rref); setf<12, 4>(me, px); setf<16, 4>(me, q); setf<20, 4>(me, mid(match_id));
        setf<24, 8>(me, ts);
        md_put(md_out, out, me, false, false);

        if (o.leaves == 0) {
          o.valid = 0;
          ord_mem[h] = ord_pack(o);
          slot_free(h);
          if (h == l.tail) {
            bm_clear(opp, bp);
          } else {
            // prv_mem[new head] still names the freed slot: harmless, a head's prv is never read
            // (unlink() reads prv only for a non-head slot; CLEAR walks nxt only). Don't "fix" unlink.
            l.head = nxt_mem[h];
            lvl_mem[li] = lvl_pack(l);
          }
        } else {
          ord_mem[h] = ord_pack(o);
          lvl_mem[li] = lvl_pack(l);
        }
      }

      Ord no;
      no.leaves = leaves; no.user = user; no.token = token; no.gen = gen; no.poff = poff;
      no.side = side; no.sym = sym; no.valid = 0; no.sess = sess;
      if (leaves != 0 && tif == 1) {
        msg_t c = 0;
        setf<0, 1>(c, 'C'); setf<1, 1>(c, 'I'); setf<4, 2>(c, sym16); setf<6, 2>(c, user);
        setf<8, 4>(c, token); setf<16, 4>(c, leaves); setf<20, 4>(c, ref); setf<24, 8>(c, ts);
        oe_put(oe_out, out, c, sess, false);
        ord_mem[s] = ord_pack(no);
        slot_free(s);
      } else if (leaves != 0) {
        // rest at the tail of its level
        ap_uint<3> own = bk(sym, side);
        ap_uint<15> li = lidx(own, poff);
        ap_uint<9> wi = (ap_uint<9>(own) << 6) | poff(11, 6);
        bool nonempty = bm_mem[wi][poff(5, 0)];
        Lvl l;
        if (nonempty) {
          l = lvl_unpack(lvl_mem[li]);
          nxt_mem[l.tail] = s;
          prv_mem[s] = l.tail;
          l.tail = s;
          l.qty += leaves;
        } else {
          l.head = s; l.tail = s; l.qty = leaves;
          bm_set(own, poff);
        }
        lvl_mem[li] = lvl_pack(l);
        no.valid = 1;
        ord_mem[s] = ord_pack(no);
        msg_t ma = 0;
        setf<0, 1>(ma, 'A'); setf<1, 1>(ma, side_c); setf<4, 2>(ma, sym16); setf<8, 4>(ma, ref);
        setf<12, 4>(ma, price); setf<16, 4>(ma, leaves); setf<24, 8>(ma, ts);
        md_put(md_out, out, ma, false, false);
      } else {
        ord_mem[s] = ord_pack(no);
        slot_free(s);
      }
      Top after = get_top(sym);
      if (!top_eq(before, after)) md_put(md_out, out, q_msg(sym, after, ts), false, false);
    }
  } else if (type == 'X') {
    ap_uint<32> ref = fld<16, 4>(m);
    ap_uint<14> gs = ref(13, 0);             // global slot: local * NENG + engine
    slot_t s = gs / NENG;
    bool foreign = NENG > 1 && gs % NENG != ENG;
    Ord o = ord_unpack(ord_mem[s]);
    if (!owns(sym16)) rej = 'S';
    else if (foreign || !o.valid || o.gen != ref(31, 14) || o.sym != sym) rej = 'R';
    else if (o.user != user) rej = 'W';
    if (rej == 0) {
      Top before = get_top(sym);
      msg_t c = 0;
      setf<0, 1>(c, 'C'); setf<1, 1>(c, 'U'); setf<4, 2>(c, sym16); setf<6, 2>(c, user);
      setf<8, 4>(c, token); setf<16, 4>(c, o.leaves); setf<20, 4>(c, ref); setf<24, 8>(c, ts);
      oe_put(oe_out, out, c, sess, false);
      msg_t x = 0;
      setf<0, 1>(x, 'X'); setf<1, 1>(x, side_char(o.side)); setf<4, 2>(x, sym16);
      setf<8, 4>(x, ref); setf<12, 4>(x, o.leaves); setf<24, 8>(x, ts);
      md_put(md_out, out, x, false, false);
      unlink(s, o);
      o.valid = 0;
      ord_mem[s] = ord_pack(o);
      slot_free(s);
      Top after = get_top(sym);
      if (!top_eq(before, after)) md_put(md_out, out, q_msg(sym, after, ts), false, false);
    }
  } else {
    rej = 'T';
  }

  if (rej != 0) {
    msg_t j = 0;
    setf<0, 1>(j, 'J'); setf<1, 1>(j, rej); setf<2, 1>(j, type); setf<4, 2>(j, sym16);
    setf<6, 2>(j, user); setf<8, 4>(j, token); setf<24, 8>(j, ts);
    oe_put(oe_out, out, j, sess, false);
  }
  out_flush(oe_out, md_out, out);
#if ME_FAST
#ifdef ME_MUT_PF
  if (rej == 0 && type == 'O') pf_refresh();  // mutant (verification only): a cancel leaves the prefetch stale
#else
  if (rej == 0 && (type == 'O' || type == 'X')) pf_refresh();
#endif
#endif
}
