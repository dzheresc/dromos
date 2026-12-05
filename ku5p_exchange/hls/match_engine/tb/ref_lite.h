// ref_lite.h - small independent reference of the matching rules, written straight from
// protocol.md with std containers. It produces the exact output words the engine must produce
// (including the sideband bits), so the TB can compare bit-exactly. It is a stopgap and a second
// opinion: the golden model is verif's ku5p_exchange/model (see model_adapter.h).
#pragma once
#include <cstdint>
#include <list>
#include <map>
#include <vector>
#include "../me_types.h"

namespace ref_lite {
using namespace me;

struct Ord {
  bool valid = false;
  uint32_t gen = 0;
  int sym = 0, side = 0;  // side 0 = buy (bid), 1 = sell (ask)
  uint32_t poff = 0, leaves = 0, user = 0, token = 0;
  int sess = 0;
};

struct Out {
  std::vector<oe_word> oe;
  std::vector<md_word> md;
  std::vector<log_word> log;
};

class Engine {
 public:
  Ord ord[NSLOT];
  std::vector<int> fstack;
  int hwm = 0;
  std::map<uint32_t, std::list<int>> lv[NBOOK];  // poff -> FIFO of slots
  std::map<uint32_t, uint64_t> lq[NBOOK];        // poff -> total qty
  uint32_t base[NSYM] = {DEFAULT_BASE, DEFAULT_BASE, DEFAULT_BASE, DEFAULT_BASE};
  bool halted[NSYM] = {false, false, false, false};
  uint32_t match_id = 0;
  bool full_logged = false;

  int resting() const { return hwm - (int)fstack.size(); }  // live slots between messages

  void process(const in_word& iw, uint64_t ts, Out& o) {
    oe_.clear(); md_.clear();
    msg_t m = iw(255, 0);
    int src = iw(257, 256), sess = iw(261, 258), lane = iw(265, 262);
    dgram_ = iw(281, 266);
    unsigned type = fld<0, 1>(m);
    if (src == SRC_CTRL) ctrl(m, type, lane, ts, o);
    else oe_msg(m, type, sess, lane, ts, o);
    for (size_t i = 0; i < oe_.size(); i++) {
      if (i + 1 == oe_.size()) oe_[i][260] = 1;
      o.oe.push_back(oe_[i]);
    }
    for (size_t i = 0; i < md_.size(); i++) {
      if (i + 1 == md_.size()) md_[i][256] = 1;
      o.md.push_back(md_[i]);
    }
  }

 private:
  std::vector<oe_word> oe_;
  std::vector<md_word> md_;
  unsigned dgram_ = 0;

  void oe(msg_t m, int sess, bool epoch = false) {
    oe_word w = 0; w(255, 0) = m; w(259, 256) = sess; w[261] = epoch; w(277, 262) = dgram_;
    if (NENG > 1) w[278] = clr_ && !epoch;
    oe_.push_back(w);
  }
  void md(msg_t m, bool snap = false, bool epoch = false) {
    md_word w = 0; w(255, 0) = m; w[257] = snap; w[258] = epoch;
    if (NENG > 1) w[259] = clr_ && !epoch;
    md_.push_back(w);
  }
  void log(Out& o, uint64_t ts, unsigned kind, int lane, unsigned code, uint32_t w0, uint32_t w1,
           uint32_t aux, msg_t m) {
    log_word r = 0;
    r(63, 0) = ts; r(71, 64) = 1; r(79, 72) = kind; r(87, 80) = lane; r(111, 96) = code;
    r(191, 160) = w0; r(207, 192) = w1; r(255, 224) = aux; r(511, 256) = m;
    o.log.push_back(r);
  }
  static int book(int sym, int side) { return sym * 2 + side; }
  // per-symbol engines (me_types.h NENG / ENG): slot = local slot, the ref carries slot * NENG + ENG
  static uint32_t ref_of(uint32_t gen, int slot) { return (gen << 14) | (uint32_t)(slot * NENG + ENG); }
  static bool owns(unsigned sym) { return sym < (unsigned)NSYM && sym % NENG == (unsigned)ENG; }
  uint32_t mid_now() const { return (match_id - 1) * NENG + 1 + ENG; }
  bool clr_ = false;  // CLEAR outputs (tagged for ex_earb when NENG > 1)
  static unsigned side_c(int side) { return side ? 'S' : 'B'; }

  msg_t top_msg(int sym, uint64_t ts) {
    msg_t q = 0;
    unsigned flags = 0;
    uint32_t bpx = 0, bq = 0, apx = 0, aq = 0;
    auto& bl = lq[book(sym, 0)];
    auto& al = lq[book(sym, 1)];
    if (!bl.empty()) { flags |= 1; auto it = bl.rbegin(); bpx = base[sym] + it->first; bq = it->second > 0xFFFFFFFFull ? 0xFFFFFFFFu : (uint32_t)it->second; }
    if (!al.empty()) { flags |= 2; auto it = al.begin(); apx = base[sym] + it->first; aq = it->second > 0xFFFFFFFFull ? 0xFFFFFFFFu : (uint32_t)it->second; }
    setf<0, 1>(q, 'Q'); setf<1, 1>(q, flags); setf<4, 2>(q, sym);
    setf<8, 4>(q, bpx); setf<12, 4>(q, bq); setf<16, 4>(q, apx); setf<20, 4>(q, aq); setf<24, 8>(q, ts);
    return q;
  }
  static bool same_top(const msg_t& a, const msg_t& b) { return a(191, 0) == b(191, 0); }  // ignore ts

  void remove_from_level(int b, uint32_t poff, int slot, uint32_t qty) {
    auto& l = lv[b][poff];
    l.remove(slot);
    if (l.empty()) { lv[b].erase(poff); lq[b].erase(poff); }
    else lq[b][poff] -= qty;
  }

  void ctrl(msg_t m, unsigned type, int lane, uint64_t ts, Out& o) {
    if (type == CTL_CLEAR) {
      bool had[NSYM] = {};
      uint32_t n = 0;
      clr_ = true;
      for (int b = 0; b < NBOOK; b++) {
        if (!owns(b >> 1)) continue;
        int side = b & 1;
        while (!lv[b].empty()) {
          auto it = side == 0 ? std::prev(lv[b].end()) : lv[b].begin();
          int s = it->second.front();
          Ord& r = ord[s];
          uint32_t ref = ref_of(r.gen, s);
          msg_t c = 0;
          setf<0, 1>(c, 'C'); setf<1, 1>(c, 'K'); setf<4, 2>(c, r.sym); setf<6, 2>(c, r.user);
          setf<8, 4>(c, r.token); setf<16, 4>(c, r.leaves); setf<20, 4>(c, ref); setf<24, 8>(c, ts);
          oe(c, r.sess);
          msg_t x = 0;
          setf<0, 1>(x, 'X'); setf<1, 1>(x, side_c(r.side)); setf<4, 2>(x, r.sym);
          setf<8, 4>(x, ref); setf<12, 4>(x, r.leaves); setf<24, 8>(x, ts);
          md(x);
          remove_from_level(b, r.poff, s, r.leaves);
          r.valid = false;
          had[b >> 1] = true;
          n++;
        }
      }
      for (int s = 0; s < NSYM; s++)
        if (had[s]) md(top_msg(s, ts));
      oe(0, 0, true);
      md(0, false, true);
      clr_ = false;
      for (auto& r : ord) r.valid = false;
      fstack.clear(); hwm = 0; match_id = 0; full_logged = false;
      log(o, ts, LOG_STATE, lane, EV_CLEAR_DONE, 1, 0, n, m);
    } else if (type == CTL_BAND) {
      unsigned sym = fld<4, 2>(m);
      uint32_t b = fld<12, 4>(m);
      if (owns(sym) && lv[book(sym, 0)].empty() && lv[book(sym, 1)].empty() &&
          b <= 0xFFFFFFFFu - (NLVL - 1)) {
        base[sym] = b;
        log(o, ts, LOG_STATE, lane, EV_BAND_SET, b, sym, 0, m);
      } else {
        log(o, ts, LOG_ERROR, lane, EV_BAND_IGNORED, b, sym, 0, m);
      }
    } else if (type == CTL_HALT) {
      unsigned sym = fld<4, 2>(m);
      bool h = fld<1, 1>(m) != 0;
      if (sym < NSYM) { halted[sym] = h; log(o, ts, LOG_STATE, lane, EV_HALT, h, sym, 0, m); }
      else log(o, ts, LOG_ERROR, lane, EV_BAD_CTRL, type, sym, 0, m);
    } else if (type == CTL_SNAP) {
      for (int s = 0; s < NSYM; s++) if (owns(s)) md(top_msg(s, ts), true);
    } else {
      log(o, ts, LOG_ERROR, lane, EV_BAD_CTRL, type, (unsigned)fld<4, 2>(m), 0, m);
    }
  }

  void oe_msg(msg_t m, unsigned type, int sess, int lane, uint64_t ts, Out& o) {
    unsigned sym16 = fld<4, 2>(m), user = fld<6, 2>(m);
    uint32_t token = fld<8, 4>(m);
    unsigned rej = 0;
    if (type == 'O') {
      unsigned sc = fld<1, 1>(m), tif = fld<2, 1>(m);
      uint32_t price = fld<12, 4>(m), qty = fld<16, 4>(m);
      bool full = fstack.empty() && hwm == NLSLOT;
      if (!owns(sym16)) rej = 'S';
      else if ((sc != 'B' && sc != 'S') || tif > 1) rej = 'D';
      else if (qty == 0 || qty > MAXQTY) rej = 'Q';
      else if (halted[sym16]) rej = 'H';
      else if (price < base[sym16] || price - base[sym16] >= (uint32_t)NLVL) rej = 'P';
      else if (full) rej = 'F';
      if (rej == 'F' && !full_logged) { log(o, ts, LOG_STATE, lane, EV_BOOK_FULL, 0, sym16, NLSLOT, m); full_logged = true; }
      if (!rej) enter(m, sym16, user, token, sc, tif, price, qty, sess, ts);
    } else if (type == 'X') {
      uint32_t ref = fld<16, 4>(m);
      int gs = ref & (NSLOT - 1);
      int s = gs / NENG;
      Ord& r = ord[s];
      if (!owns(sym16)) rej = 'S';
      else if (gs % NENG != ENG || !r.valid || r.gen != (ref >> 14) || r.sym != (int)sym16) rej = 'R';
      else if (r.user != user) rej = 'W';
      if (!rej) {
        msg_t before = top_msg(sym16, ts);
        msg_t c = 0;
        setf<0, 1>(c, 'C'); setf<1, 1>(c, 'U'); setf<4, 2>(c, sym16); setf<6, 2>(c, user);
        setf<8, 4>(c, token); setf<16, 4>(c, r.leaves); setf<20, 4>(c, ref); setf<24, 8>(c, ts);
        oe(c, sess);
        msg_t x = 0;
        setf<0, 1>(x, 'X'); setf<1, 1>(x, side_c(r.side)); setf<4, 2>(x, sym16);
        setf<8, 4>(x, ref); setf<12, 4>(x, r.leaves); setf<24, 8>(x, ts);
        md(x);
        remove_from_level(book(r.sym, r.side), r.poff, s, r.leaves);
        r.valid = false;
        free_slot(s);
        msg_t after = top_msg(sym16, ts);
        if (!same_top(before, after)) md(after);
      }
    } else {
      rej = 'T';
    }
    if (rej) {
      msg_t j = 0;
      setf<0, 1>(j, 'J'); setf<1, 1>(j, rej); setf<2, 1>(j, type); setf<4, 2>(j, sym16);
      setf<6, 2>(j, user); setf<8, 4>(j, token); setf<24, 8>(j, ts);
      oe(j, sess);
    }
  }

  void free_slot(int s) { fstack.push_back(s); full_logged = false; }

  void enter(msg_t m, int sym, uint32_t user, uint32_t token, unsigned sc, unsigned tif,
             uint32_t price, uint32_t qty, int sess, uint64_t ts) {
    int s;
    uint32_t gen;
    if (!fstack.empty()) { s = fstack.back(); fstack.pop_back(); }
    else s = hwm++;
    gen = ord[s].gen == GENMAX ? 1 : ord[s].gen + 1;  // every allocation; CLEAR keeps generations
    uint32_t ref = ref_of(gen, s);
    int side = sc == 'S';
    uint32_t poff = price - base[sym];
    msg_t before = top_msg(sym, ts);

    msg_t a = 0;
    setf<0, 1>(a, 'A'); setf<1, 1>(a, sc); setf<2, 1>(a, tif); setf<4, 2>(a, sym); setf<6, 2>(a, user);
    setf<8, 4>(a, token); setf<12, 4>(a, price); setf<16, 4>(a, qty); setf<20, 4>(a, ref); setf<24, 8>(a, ts);
    oe(a, sess);

    uint32_t leaves = qty;
    int ob = book(sym, side ^ 1);
    while (leaves && !lv[ob].empty()) {
      auto it = side == 0 ? lv[ob].begin() : std::prev(lv[ob].end());
      uint32_t bp = it->first;
      if (side == 0 ? bp > poff : bp < poff) break;
      int h = it->second.front();
      Ord& r = ord[h];
      uint32_t q = leaves < r.leaves ? leaves : r.leaves;
      uint32_t px = base[sym] + bp;
      uint32_t rref = ref_of(r.gen, h);
      match_id++;
      r.leaves -= q; leaves -= q;
      msg_t er = 0;
      setf<0, 1>(er, 'E'); setf<1, 1>(er, side_c(r.side)); setf<2, 1>(er, 'A'); setf<4, 2>(er, sym);
      setf<6, 2>(er, r.user); setf<8, 4>(er, r.token); setf<12, 4>(er, px); setf<16, 4>(er, q);
      setf<20, 4>(er, rref); setf<24, 4>(er, mid_now()); setf<28, 4>(er, r.leaves);
      oe(er, r.sess);
      msg_t ea = 0;
      setf<0, 1>(ea, 'E'); setf<1, 1>(ea, sc); setf<2, 1>(ea, 'R'); setf<4, 2>(ea, sym);
      setf<6, 2>(ea, user); setf<8, 4>(ea, token); setf<12, 4>(ea, px); setf<16, 4>(ea, q);
      setf<20, 4>(ea, ref); setf<24, 4>(ea, mid_now()); setf<28, 4>(ea, leaves);
      oe(ea, sess);
      msg_t me = 0;
      setf<0, 1>(me, 'E'); setf<1, 1>(me, side_c(r.side)); setf<4, 2>(me, sym); setf<8, 4>(me, rref);
      setf<12, 4>(me, px); setf<16, 4>(me, q); setf<20, 4>(me, mid_now()); setf<24, 8>(me, ts);
      md(me);
      if (r.leaves == 0) {
        remove_from_level(ob, bp, h, q);
        r.valid = false;
        free_slot(h);
      } else {
        lq[ob][bp] -= q;
      }
    }
    Ord& n = ord[s];
    n.gen = gen; n.sym = sym; n.side = side; n.poff = poff; n.leaves = leaves;
    n.user = user; n.token = token; n.sess = sess; n.valid = false;
    if (leaves && tif == 1) {
      msg_t c = 0;
      setf<0, 1>(c, 'C'); setf<1, 1>(c, 'I'); setf<4, 2>(c, sym); setf<6, 2>(c, user);
      setf<8, 4>(c, token); setf<16, 4>(c, leaves); setf<20, 4>(c, ref); setf<24, 8>(c, ts);
      oe(c, sess);
      free_slot(s);
    } else if (leaves) {
      int b = book(sym, side);
      lv[b][poff].push_back(s);
      lq[b][poff] += leaves;
      n.valid = true;
      msg_t ma = 0;
      setf<0, 1>(ma, 'A'); setf<1, 1>(ma, sc); setf<4, 2>(ma, sym); setf<8, 4>(ma, ref);
      setf<12, 4>(ma, price); setf<16, 4>(ma, leaves); setf<24, 8>(ma, ts);
      md(ma);
    } else {
      free_slot(s);
    }
    msg_t after = top_msg(sym, ts);
    if (!same_top(before, after)) md(after);
  }
};

}  // namespace ref_lite
