// fuzz_strategy.cpp - randomized streams against tr::Strategy, checked after every call.
//   fuzz_strategy [-n events] [-seed s] [-shrink 0|1]
// -shrink 1 lets max_pos writes go below the current position (otherwise max_pos only grows, so |pos| <= max_pos
// must hold at all times).
// A shadow trader written from architecture.md predicts every decision record (code, side, qty) and every order
// (side, price, qty, user, token) exactly. Invariants on top of that:
//  - |pos| <= max_pos at all times (no shrink); with shrink, a buy never ends above +max_pos and a sell never below
//    -max_pos
//  - never more than one outstanding order per symbol; nothing fires on an unknown top, under kill, or disabled
//  - orders per 1 ms window <= rate; every evaluation is counted; a 0x10 record is written exactly when the order
//    fires or the reason changed for that symbol (dedup)
//  - position and realised edge equal the shadow's, computed from every fill it generated (matched or not)
//  - order timeouts (ack_timeout_us, incl. 0 = never) and late responses: answers can be slow or lost
//  - R3's case, generated on purpose: a gap datagram with a 'Q' for one symbol, then a param write for another
//    (or a global write) with an fv that has edge against the stale pre-gap top: it must log "top unknown"
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <random>
#include <string>
#include <vector>

#include "strategy.h"

using namespace tr;

namespace {

const int NS = tp::kNumSymbols;

struct Shadow {
  uint32_t fv[NS] = {}, edge[NS] = {}, clip[NS] = {}, maxpos[NS] = {};
  bool en[NS] = {}, kill = false;
  uint16_t user = 100;
  uint32_t rate = 1, ack_us = 1000;
  bool tdis[NS] = {};  // disabled by a timeout until the next enable write
  bool known[NS] = {};
  tp::MdTop top[NS] = {};
  int64_t pos[NS] = {}, eb[NS] = {}, es[NS] = {};
  struct O { bool on = false; uint32_t token = 0, qty = 0, fv = 0; uint8_t side = 0; uint64_t sent = 0; } o[NS], late[NS];
  uint64_t n_timeout = 0, late_qty = 0;
  uint16_t last_logged[NS] = {};  // reason of the last 0x10 record per symbol
  // Every 'E' moves the position: side and fv from its order if it has one, else the 'E' side and the current fv;
  // an 'E' without a B/S side moves nothing.
  void apply_fill(int s, const O* ord, const tp::Executed& e) {
    const uint8_t side = ord ? ord->side : e.side;
    const int64_t f = ord ? ord->fv : fv[s], q = e.qty, px = e.price;
    if (side == 'B') { pos[s] += q; eb[s] += (f - px) * q; }
    else if (side == 'S') { pos[s] -= q; es[s] += (px - f) * q; }
  }
  uint32_t count[9] = {};         // every evaluation by reason
  // at the start of every input: an order older than ack_us without a final answer is dropped, its symbol disabled
  void timeouts(uint64_t now) {
    if (!ack_us) return;
    for (int s = 0; s < NS; s++)
      if (o[s].on && now - o[s].sent > uint64_t(ack_us) * 1000) { late[s] = o[s]; o[s].on = false; tdis[s] = true; n_timeout++; }
  }
  uint64_t win = ~0ull;
  uint32_t used = 0, token = 1;

  struct Expect { uint16_t code; uint8_t side; uint32_t qty, price; };
  // What one evaluation of symbol s must do (and apply it to the shadow state when it fires).
  Expect eval(int s, uint64_t now) {
    if (!known[s]) return {kDecTopUnknown, 0, 0, 0};
    if (kill) return {kDecKill, 0, 0, 0};
    if (!en[s] || clip[s] == 0 || tdis[s]) return {kDecDisabled, 0, 0, 0};
    if (o[s].on) return {kDecOutstanding, 0, 0, 0};
    const tp::MdTop& t = top[s];
    bool ask_ok = (t.flags & 2) != 0, bid_ok = (t.flags & 1) != 0;
    bool b = ask_ok && (int64_t)t.ask_px + (int64_t)edge[s] <= (int64_t)fv[s];
    bool sl = bid_ok && (int64_t)t.bid_px - (int64_t)edge[s] >= (int64_t)fv[s];
    if (!b && !sl) return {kDecEdgeNotMet, 0, 0, 0};
    uint8_t side = b ? 'B' : 'S';
    int64_t avail = b ? t.ask_qty : t.bid_qty;
    int64_t lim = b ? (int64_t)maxpos[s] - pos[s] : (int64_t)maxpos[s] + pos[s];
    int64_t q = std::min<int64_t>(std::min<int64_t>(avail, clip[s]), lim);
    if (q < 1) return {kDecPositionLimit, side, 0, 0};
    if (now / 1000000 != win) { win = now / 1000000; used = 0; }
    if (used >= rate) return {kDecRateLimit, side, (uint32_t)q, 0};
    used++;
    o[s].on = true; o[s].token = token++; o[s].qty = (uint32_t)q; o[s].fv = fv[s]; o[s].side = side; o[s].sent = now;
    if (token == 0) token = 1;
    return {kDecFired, side, (uint32_t)q, b ? t.ask_px : t.bid_px};
  }
};

struct Fuzz {
  std::mt19937_64 rng;
  bool shrink;
  Strategy st;
  Shadow sh;
  Output out;
  uint64_t now = 1000000000ull, step = 0;
  uint32_t mid[NS];
  struct Resp { uint64_t at; tp::Msg m; };
  std::deque<Resp> pending[NS];  // exchange responses to the outstanding order, in order
  uint64_t n_fired = 0, n_fill = 0, n_j = 0, n_gap = 0, n_epoch = 0, n_par = 0, max_abs_pos = 0;
  std::map<int, uint64_t> by_code;
  std::map<uint64_t, uint32_t> per_window;  // orders per 1 ms window
  bool failed = false;

  Fuzz(uint64_t seed, bool shr) : rng(seed), shrink(shr) { for (auto& m : mid) m = 10000 + 2048; }
  uint64_t r(uint64_t n) { return rng() % n; }
  bool chance(uint32_t per_mille) { return r(1000) < per_mille; }
  bool fail(const char* fmt, ...) __attribute__((format(printf, 2, 3))) {
    va_list ap;
    va_start(ap, fmt);
    std::printf("FAIL event %llu: ", (unsigned long long)step);
    std::vprintf(fmt, ap);
    std::printf("\n");
    va_end(ap);
    failed = true;
    return false;
  }

  // Compare the decisions and orders of one call with the shadow's expectations for symbols `syms`.
  bool check_call(const std::vector<int>& syms) {
    std::vector<const tp::LogRecord*> dec;
    for (auto& r : out.log) if (r.kind == tp::kLogDecision) dec.push_back(&r);
    size_t oi = 0, di = 0;
    for (size_t i = 0; i < syms.size(); i++) {
      const int s = syms[i];
      const uint32_t fv_now = sh.fv[s];
      Shadow::Expect e = sh.eval(s, now);
      by_code[e.code]++;
      sh.count[e.code]++;
      // dedup: a record only when it fires or the reason changed for this symbol
      if (e.code == kDecFired || e.code != sh.last_logged[s]) {
        sh.last_logged[s] = e.code;
        if (di >= dec.size()) return fail("symbol %d: decision %u not logged", s, e.code);
        const tp::LogRecord& d = *dec[di++];
        const unsigned dside = d.peer_port >> 8;
        if (d.code != e.code || (d.peer_port & 0xFF) != s || dside != e.side || d.aux != e.qty || d.peer_ip != fv_now ||
            d.rsvd0 != 0)
          return fail("symbol %d: decision %u side %c qty %u, want %u side %c qty %u", s, d.code, dside ? dside : '-',
                      d.aux, e.code, e.side ? e.side : '-', e.qty);
      }
      if (e.code != kDecFired) continue;
      if (oi >= out.orders.size()) return fail("fired without an order");
      const auto& o = out.orders[oi++].enter;
      if (o.type != 'O' || o.tif != tp::kIoc || o.symbol != s || o.side != e.side || o.qty != e.qty ||
          o.price != e.price || o.user != sh.user || o.token != sh.o[s].token)
        return fail("order fields (sym %d %c %u@%u tok %u)", s, o.side, o.qty, o.price, o.token);
      // invariants at fire time
      if (!sh.known[s] || sh.kill || !sh.en[s]) return fail("fired while unknown / kill / disabled");
      const int64_t after = sh.pos[s] + (o.side == 'B' ? int64_t(o.qty) : -int64_t(o.qty));
      // a buy never ends above +max_pos, a sell never below -max_pos (a reducing order may leave |pos| > max_pos
      // after max_pos was lowered; that's what -shrink exercises)
      if (o.side == 'B' ? after > int64_t(sh.maxpos[s]) : after < -int64_t(sh.maxpos[s])) return fail("order can breach max_pos");
      // fills outside any live order (late / unmatched) can leave |pos| past max_pos: that slack only
      if (!shrink && (after > int64_t(sh.maxpos[s]) + int64_t(sh.late_qty) || after < -int64_t(sh.maxpos[s]) - int64_t(sh.late_qty)))
        return fail("order outside max_pos");
      if (++per_window[now / 1000000] > sh.rate) return fail("rate limit exceeded");
      n_fired++;
      schedule(s, o);
    }
    if (oi != out.orders.size()) return fail("orders without a fired decision");
    if (di != dec.size()) return fail("%zu decision records, want %zu (dedup)", dec.size(), di);
    for (int c = 1; c <= 8; c++)
      if (st.stats().decisions[c] != sh.count[c]) return fail("decision counter %d: model %u shadow %u", c, st.stats().decisions[c], sh.count[c]);
    for (int s = 0; s < NS; s++) {
      if (st.position(s) != sh.pos[s]) return fail("position %d: model %lld shadow %lld", s, (long long)st.position(s), (long long)sh.pos[s]);
      if (st.outstanding(s).active != sh.o[s].on) return fail("outstanding %d differs", s);
      // a late fill (after a timeout) can push |pos| past max_pos once the operator re-enabled: allowed by the spec
      const int64_t slack = int64_t(sh.late_qty);
      if (!shrink && (sh.pos[s] > int64_t(sh.maxpos[s]) + slack || sh.pos[s] < -int64_t(sh.maxpos[s]) - slack))
        return fail("|pos| > max_pos");
      if (st.edge_buy(s) != sh.eb[s] || st.edge_sell(s) != sh.es[s]) return fail("realised edge %d differs", s);
      uint64_t ap = uint64_t(sh.pos[s] < 0 ? -sh.pos[s] : sh.pos[s]);
      if (ap > max_abs_pos) max_abs_pos = ap;
    }
    return true;
  }

  // The exchange's answer to an order: 'J' (5%), or 'A', 0..3 partial fills (never better than the order price)
  // and a 'C' for the rest unless fully filled. Delivered later, in order.
  void schedule(int s, const tp::Enter& o) {
    uint64_t t = now + 2000 + r(200000);
    if (chance(20)) t = now + 1000000 + r(5000000);  // slow: past the default timeout
    if (chance(10)) return;                           // lost: never answered
    tp::Msg m{};
    if (chance(50)) {
      m.rejected.type = 'J'; m.rejected.reason = "PHF"[r(3)]; m.rejected.symbol = o.symbol; m.rejected.token = o.token;
      pending[s].push_back({t, m});
      return;
    }
    m.accepted.type = 'A'; m.accepted.symbol = o.symbol; m.accepted.token = o.token; m.accepted.qty = o.qty;
    m.accepted.order_ref = uint32_t(rng());
    pending[s].push_back({t, m});
    uint32_t left = o.qty;
    int nf = int(r(4));
    for (int i = 0; i < nf && left; i++) {
      uint32_t q = (i == nf - 1 && chance(500)) ? left : uint32_t(1 + r(left));
      left -= q;
      tp::Msg e{};
      e.executed.type = 'E'; e.executed.side = o.side; e.executed.liquidity = 'R'; e.executed.symbol = o.symbol;
      e.executed.token = o.token; e.executed.qty = q; e.executed.leaves = left;
      e.executed.price = o.side == 'B' ? o.price - uint32_t(r(3)) : o.price + uint32_t(r(3));
      pending[s].push_back({t += r(1000), e});
    }
    if (left) {
      tp::Msg c{};
      c.canceled.type = 'C'; c.canceled.reason = 'I'; c.canceled.symbol = o.symbol; c.canceled.token = o.token;
      c.canceled.qty = left;
      pending[s].push_back({t + r(1000), c});
    }
  }

  void deliver(int s) {
    tp::Msg m = pending[s].front().m;
    pending[s].pop_front();
    // shadow: timeouts first, then the response applies to the live order or the timed-out one with its token
    sh.timeouts(now);
    uint32_t tok;
    std::memcpy(&tok, m.raw + 8, 4);
    Shadow::O* o = sh.o[s].on && sh.o[s].token == tok ? &sh.o[s] : sh.late[s].on && sh.late[s].token == tok ? &sh.late[s] : nullptr;
    const bool late = o == &sh.late[s];
    if (m.type == 'E') {
      sh.apply_fill(s, o, m.executed);  // position from every fill, matched or not
      n_fill++;
      if (late || !o) sh.late_qty += m.executed.qty;
      if (o && m.executed.leaves == 0) o->on = false;
    } else if (o && (m.type == 'C' || m.type == 'J')) {
      o->on = false;
      n_j += m.type == 'J';
    }
    st.on_oe(m, now, out);
    check_call({});
  }

  tp::Msg make_q(int s) {
    if (chance(300)) mid[s] += uint32_t(r(5)) - 2;
    tp::Msg m{};
    auto& q = m.md_top;
    q.type = 'Q';
    q.symbol = uint16_t(s);
    bool bid = !chance(50), ask = !chance(50);
    uint32_t sp = 1 + uint32_t(r(4));
    q.flags = uint8_t((bid ? 1 : 0) | (ask ? 2 : 0));
    if (bid) { q.bid_px = mid[s] - uint32_t(r(sp + 1)); q.bid_qty = 1 + uint32_t(r(chance(100) ? 5000 : 40)); }
    if (ask) { q.ask_px = mid[s] + uint32_t(r(sp + 1)) + 1; q.ask_qty = 1 + uint32_t(r(chance(100) ? 5000 : 40)); }
    return m;
  }

  void param() {
    n_par++;
    uint8_t id;
    uint16_t s = uint16_t(r(NS));
    uint32_t v;
    uint64_t k = r(100);
    if (k < 35) { id = kPFv; v = mid[s] + uint32_t(r(41)) - 20; }
    else if (k < 50) { id = kPEdge; v = uint32_t(r(6)); }
    else if (k < 62) { id = kPClip; v = chance(30) ? 0 : chance(10) ? 0xFFFFFFFFu : uint32_t(1 + r(30)); }
    else if (k < 74) {
      id = kPMaxPos;
      v = uint32_t(r(200));
      if (!shrink && v < sh.maxpos[s]) v = sh.maxpos[s];
    }
    else if (k < 84) { id = kPEnable; v = chance(950) ? 1 : 0; }
    else if (k < 88) { id = kPKill; v = sh.kill ? 0 : (chance(100) ? 1 : 0); }
    else if (k < 94) { id = kPRate; v = uint32_t("\x00\x01\x01\x02\x03\x05\x64"[r(7)]); }
    else if (k < 96) { id = kPUser; v = 100 + uint32_t(r(10)); }
    else if (k < 97) { id = kPAckTimeout; v = uint32_t("\x00\x01\x04\x14"[r(4)]) * 50 * (chance(500) ? 1 : 100); }
    else { id = uint8_t(chance(500) ? 6 + r(10) : 200); v = 1; s = uint16_t(r(8)); }  // bad id
    if (chance(20)) s = uint16_t(NS + r(4));                                            // bad symbol
    apply_param(id, s, v);
  }

  // A gap makes every top unknown; the gapped datagram refreshes only symbol a. A parameter write for b (with an fv
  // that has edge against b's stale pre-gap top, so a wrong implementation would fire) must log "top unknown" for b.
  // 30% of the time it is a global write instead (all symbols evaluated, only a's top is known).
  uint64_t n_gap_param = 0;
  void gap_param() {
    const int a = int(r(NS)), b = (a + 1 + int(r(NS - 1))) % NS;
    sh.timeouts(now);
    for (bool& kn : sh.known) kn = false;
    n_gap++;
    tp::Msg q = make_q(a);
    sh.top[a] = q.md_top;
    sh.known[a] = true;
    MdFlags f;
    f.gap = true;
    st.on_md(q, f, now, out);
    if (!check_call({a})) return;
    n_gap_param++;
    const tp::MdTop& old = sh.top[b];  // b's top from before the gap
    const uint32_t v = (old.flags & 2) ? old.ask_px + 5 : (old.flags & 1) ? old.bid_px - 5 : mid[b];
    if (chance(300)) apply_param(kPRate, 0, sh.rate ? sh.rate : 2);
    else apply_param(kPFv, uint16_t(b), v);
  }

  void apply_param(uint8_t id, uint16_t s, uint32_t v) {
    // shadow
    const bool per = id >= kPFv && id <= kPEnable, glob = id == kPKill || id == kPUser || id == kPRate || id == kPAckTimeout;
    std::vector<int> syms;
    sh.timeouts(now);
    if (per && s < NS) {
      switch (id) {
        case kPFv: sh.fv[s] = v; break;
        case kPEdge: sh.edge[s] = v; break;
        case kPClip: sh.clip[s] = std::min<uint32_t>(v, tp::kMaxQty); break;
        case kPMaxPos: sh.maxpos[s] = std::min<uint32_t>(v, 0x7FFFFFFF); break;
        case kPEnable: sh.en[s] = v != 0; sh.tdis[s] = false; break;
      }
      syms = {s};
    } else if (glob) {
      if (id == kPKill) sh.kill = v != 0;
      if (id == kPUser) sh.user = uint16_t(v);
      if (id == kPRate) sh.rate = v;
      if (id == kPAckTimeout) sh.ack_us = v;
      syms = {0, 1, 2, 3};
    }
    st.on_param(id, s, v, now, out);
    check_call(syms);
  }

  bool run(uint64_t n) {
    for (int s = 0; s < NS; s++) {  // a sane start: enabled with some edge
      st.on_param(kPRate, 0, 2, now, out); sh.rate = 2;
      st.on_param(kPMaxPos, uint16_t(s), 50, now, out); sh.maxpos[s] = 50;
      st.on_param(kPClip, uint16_t(s), 10, now, out); sh.clip[s] = 10;
      st.on_param(kPFv, uint16_t(s), mid[s], now, out); sh.fv[s] = mid[s];
      st.on_param(kPEdge, uint16_t(s), 1, now, out); sh.edge[s] = 1;
      st.on_param(kPEnable, uint16_t(s), 1, now, out); sh.en[s] = true;
    }
    // the setup writes above evaluated tops that were all unknown: each symbol logged "top unknown" once
    for (int c = 1; c <= 8; c++) sh.count[c] = st.stats().decisions[c];
    for (auto& l : sh.last_logged) l = kDecTopUnknown;
    for (step = 1; step <= n && !failed; step++) {
      now += chance(20) ? 1000000 + r(5000000) : 1 + r(300000);
      for (int s = 0; s < NS && !failed; s++)
        while (!pending[s].empty() && pending[s].front().at <= now && !failed) deliver(s);
      if (failed) break;
      uint64_t k = r(1000);
      if (k < 20) { param(); continue; }
      if (k < 25) {  // R3's case: a gap datagram with a 'Q' for symbol a, then a param write for another symbol b
        gap_param();
        continue;
      }
      bool reenabled = false;  // the operator re-enables a timed-out symbol soon (keeps "disabled" from dominating)
      for (uint16_t s = 0; s < NS && !reenabled; s++)
        if (sh.tdis[s] && chance(20)) { apply_param(kPEnable, s, 1); reenabled = true; }
      if (reenabled) continue;
      if (k < 28) {  // an unmatched response: an 'E' (moves the position) or another type
        tp::Msg m{};
        m.executed.type = chance(700) ? 'E' : "ACJ"[r(3)];
        m.executed.symbol = uint16_t(r(NS + 1));
        m.executed.token = uint32_t(rng());
        m.executed.side = chance(50) ? 0 : (r(2) ? 'B' : 'S');
        m.executed.qty = uint32_t(1 + r(3));
        m.executed.price = mid[m.executed.symbol % NS] + uint32_t(r(5)) - 2;
        sh.timeouts(now);
        if (m.type == 'E' && m.executed.symbol < NS) {
          sh.apply_fill(m.executed.symbol, nullptr, m.executed);
          sh.late_qty += m.executed.qty;
        }
        st.on_oe(m, now, out);
        check_call({});
        continue;
      }
      sh.timeouts(now);
      MdFlags f;
      f.gap = chance(3);
      f.epoch_change = chance(1);
      f.snapshot = chance(300);
      if (f.gap || f.epoch_change) { for (bool& kn : sh.known) kn = false; n_gap += f.gap; n_epoch += f.epoch_change; }
      if (k < 60) {  // another MD message type: logged, not evaluated
        tp::Msg m{};
        m.type = "AEX"[r(3)];
        st.on_md(m, f, now, out);
        check_call({});
        continue;
      }
      int s = int(r(NS));
      tp::Msg q = make_q(s);
      sh.top[s] = q.md_top;
      sh.known[s] = true;
      st.on_md(q, f, now, out);
      check_call({s});
    }
    return !failed;
  }
};

}  // namespace

int main(int argc, char** argv) {
  uint64_t n = 2000000, seed = 1;
  bool shrink = false;
  for (int i = 1; i + 1 < argc; i += 2) {
    if (!std::strcmp(argv[i], "-n")) n = std::strtoull(argv[i + 1], nullptr, 0);
    else if (!std::strcmp(argv[i], "-seed")) seed = std::strtoull(argv[i + 1], nullptr, 0);
    else if (!std::strcmp(argv[i], "-shrink")) shrink = std::atoi(argv[i + 1]) != 0;
    else { std::fprintf(stderr, "usage: fuzz_strategy [-n N] [-seed S] [-shrink 0|1]\n"); return 2; }
  }
  Fuzz f(seed, shrink);
  bool ok = f.run(n);
  static const char* names[] = {"", "fired", "edge", "poslim", "rate", "outst", "kill", "disabled", "unknown"};
  std::string d;
  for (auto& kv : f.by_code) d += std::string(names[kv.first]) + "=" + std::to_string(kv.second) + " ";
  std::printf("%s seed %llu shrink %d: %llu events; orders %llu, fills %llu, rejects %llu, gaps %llu, epochs %llu, "
              "param writes %llu, gap+param %llu, timeouts %llu, late qty %llu, max |pos| %llu; decisions %s\n",
              ok ? "PASS" : "FAIL", (unsigned long long)seed, shrink, (unsigned long long)(ok ? n : f.step),
              (unsigned long long)f.n_fired, (unsigned long long)f.n_fill, (unsigned long long)f.n_j,
              (unsigned long long)f.n_gap, (unsigned long long)f.n_epoch, (unsigned long long)f.n_par,
              (unsigned long long)f.n_gap_param,
              (unsigned long long)f.sh.n_timeout, (unsigned long long)f.sh.late_qty, (unsigned long long)f.max_abs_pos, d.c_str());
  return ok ? 0 : 1;
}
