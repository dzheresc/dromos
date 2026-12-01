// fuzz.cpp - randomized order streams against MatchEngine, with invariant checks after every message.
//   fuzz [-n messages] [-seed s] [-cap slots] [-full every]
// Invariants (stops at the first violation, prints the step, and exits 1):
//  - response shape: an 'O' gets 'A' or 'J' first; 'E's come in pairs (resting 'A' liquidity, then the
//    aggressor's 'R') with the same match id, price, qty and a matching MD 'E'; an IOC with leaves ends in 'C' 'I';
//    a 'J' is alone and has no MD; 'C' 'U' and 'J' go to the sender, 'E' 'A' to the resting order's session
//  - fills: at the resting price, within the aggressor's limit, best price first, oldest first within a price;
//    match ids consecutive from 1 in each epoch
//  - quantities conserved per order: qty = filled + canceled + leaves, in every 'E'/'C' and at the end
//  - refs: bit-exact against a shadow of the allocation rule (LIFO free list, high-water mark, generations)
//  - book never crossed; 'Q' sent exactly when the top changed, and last in the event's MD
//  - MD replay (MdBook) rebuilds the engine's book: every 'Q' matches it, the replica's top matches the engine's
//    after every message, and every `-full` messages (and after CLEAR) the replica, the ledger built from OE
//    responses, and engine.book() hold the same orders (ref, side, price, qty, owner) in the same priority order
#include <cstdarg>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <random>
#include <string>
#include <unordered_map>
#include <vector>

#include "match_engine.h"
#include "md_book.h"

using namespace tx;

namespace {

struct Ord {
  uint32_t qty, filled = 0, canceled = 0, price, token;
  uint16_t sym, user;
  uint8_t side, tif;
  Tag tag;
  uint64_t arrival;
  uint32_t leaves() const { return qty - filled - canceled; }
};

struct Fuzz {
  std::mt19937_64 rng;
  MatchEngine me;
  MdBook md;
  Output out;
  std::unordered_map<uint32_t, Ord> live;  // ledger built only from OE responses
  std::vector<uint32_t> live_refs;         // for picking cancel targets (lazily pruned)
  uint32_t mid[tp::kNumSymbols];
  uint32_t p_cancel = 300, p_aggr = 300;  // per mille, set per phase
  uint64_t n_phase[3] = {0, 0, 0};
  uint64_t step = 0, now = 0, arrival = 0;
  uint32_t next_match = 1;
  bool failed = false;
  // counters
  uint64_t n_acc = 0, n_fill = 0, n_cxl = 0, n_ioc = 0, n_kill = 0, n_clear = 0, n_band = 0, n_halt = 0, max_live = 0;
  std::map<char, uint64_t> rej;
  // shadow slot allocator, written from the spec ("Order refs, slots and match ids"): LIFO of released slots,
  // else the high-water mark; generation +1 per allocation, kGenMax -> 1, kept across CLEAR
  std::vector<uint32_t> sgen;
  std::vector<uint32_t> sfree;
  uint32_t shwm = 0;
  uint32_t shadow_alloc() {
    uint32_t sl;
    if (!sfree.empty()) { sl = sfree.back(); sfree.pop_back(); } else sl = shwm++;
    sgen[sl] = sgen[sl] >= tp::kGenMax ? 1 : sgen[sl] + 1;
    return tp::make_ref(sgen[sl], sl);
  }
  void shadow_release(uint32_t ref) { sfree.push_back(tp::ref_slot(ref)); }
  Tag tags[6];

  Fuzz(uint64_t seed, uint32_t cap) : rng(seed), me(cap), sgen(cap, 0) {
    for (int s = 0; s < tp::kNumSymbols; s++) mid[s] = tp::kDefaultBandBase + 2048;
    for (int i = 0; i < 6; i++) tags[i] = make_tag(uint8_t(i % 3), 0x0A1E0002 + i, uint16_t(9001 + i));
  }
  uint64_t r(uint64_t n) { return rng() % n; }
  bool chance(uint32_t per_million) { return r(1000000) < per_million; }

  bool fail(const char* fmt, ...) __attribute__((format(printf, 2, 3))) {
    va_list ap;
    va_start(ap, fmt);
    std::printf("FAIL step %llu: ", (unsigned long long)step);
    std::vprintf(fmt, ap);
    std::printf("\n");
    va_end(ap);
    failed = true;
    return false;
  }

  // ---- generator ----
  tp::Msg gen_enter() {
    tp::Msg m{};
    auto& o = m.enter;
    o.type = tp::kEnter;
    o.symbol = uint16_t(chance(2000) ? 4 + r(3) : r(tp::kNumSymbols));
    o.side = r(2) ? tp::kBuy : tp::kSell;
    if (chance(1000)) o.side = 'Z';
    o.tif = r(10) < 7 ? tp::kDay : tp::kIoc;
    if (chance(1000)) o.tif = 2;
    o.user = uint16_t(1 + r(8));
    o.token = uint32_t(rng());
    const uint16_t s = o.symbol < tp::kNumSymbols ? o.symbol : 0;
    // drifting mid, prices mostly within +-12 ticks of it; sometimes the band edges or outside the band
    if (r(16) == 0) mid[s] = std::min<uint32_t>(std::max<uint32_t>(mid[s] + uint32_t(r(5)) - 2, me.band_base(s) + 40),
                                                 me.band_base(s) + 4055);
    // aggressive: up to 10 ticks through the mid; passive: 1..40 ticks on its own side
    const int64_t dir = o.side == tp::kBuy ? 1 : -1;
    int64_t px = r(1000) < p_aggr ? int64_t(mid[s]) + dir * int64_t(r(11)) : int64_t(mid[s]) - dir * int64_t(1 + r(40));
    if (chance(3000)) px = me.band_base(s) + (r(2) ? 0 : 4095);
    if (chance(1000)) px = me.band_base(s) + (r(2) ? -1 : 4096);
    o.price = uint32_t(px);
    o.qty = uint32_t(1 + r(r(8) ? 50 : 2000));
    if (chance(1000)) o.qty = 0;
    if (chance(500)) o.qty = tp::kMaxQty + uint32_t(r(2));
    return m;
  }
  tp::Msg gen_cancel() {
    tp::Msg m{};
    auto& x = m.cancel;
    x.type = tp::kCancel;
    x.token = uint32_t(rng());
    while (!live_refs.empty()) {  // pick a live order (prune refs that are gone)
      size_t i = r(live_refs.size());
      auto it = live.find(live_refs[i]);
      if (it == live.end()) { live_refs[i] = live_refs.back(); live_refs.pop_back(); continue; }
      x.order_ref = it->first;
      x.symbol = it->second.sym;
      x.user = it->second.user;
      break;
    }
    uint64_t k = r(100);
    if (live_refs.empty() || k < 4) x.order_ref = uint32_t(k < 2 ? r(1u << 20) : rng());  // unknown / stale
    else if (k < 7) x.user = uint16_t(x.user + 1);                                       // not the owner
    else if (k < 9) x.symbol = uint16_t((x.symbol + 1) % (k == 8 ? tp::kNumSymbols : 7)); // wrong / bad symbol
    return m;
  }

  // ---- checks ----
  bool check_event(const tp::Msg& in, Tag tag, const tp::MdTop before[tp::kNumSymbols]) {
    const auto& oe = out.oe;
    const auto& mdv = out.md;
    for (auto& m : mdv) {
      std::string e = md.apply(m);
      if (!e.empty()) return fail("MD replica: %s", e.c_str());
    }
    size_t mi = 0;  // MD cursor (MD 'E' per fill, in order)
    if (in.type == tp::kEnter) {
      if (oe.empty()) return fail("'O' got no response");
      if (oe[0].dst != tag) return fail("first response to the wrong session");
      if (oe[0].msg.type == tp::kRejected) {
        rej[char(oe[0].msg.rejected.reason)]++;
        if (oe.size() != 1 || !mdv.empty()) return fail("'J' not alone");
        return expect_reject(in, oe[0].msg);
      }
      if (oe[0].msg.type != tp::kAccepted) return fail("first response '%c'", oe[0].msg.type);
      const auto& a = oe[0].msg.accepted;
      const auto& o = in.enter;
      if (!valid_enter(o)) return fail("accepted an invalid 'O'");
      if (a.order_ref == 0 || tp::ref_slot(a.order_ref) >= me.capacity()) return fail("bad ref %08x", a.order_ref);
      if (live.count(a.order_ref)) return fail("ref %08x already live", a.order_ref);
      const uint32_t want_ref = shadow_alloc();
      if (a.order_ref != want_ref) return fail("ref %08x, the allocation rule gives %08x", a.order_ref, want_ref);
      if (a.qty != o.qty || a.price != o.price || a.token != o.token || a.side != o.side || a.user != o.user ||
          a.symbol != o.symbol || a.tif != o.tif || a.ts != now)
        return fail("'A' fields");
      n_acc++;
      Ord ag{o.qty, 0, 0, o.price, o.token, o.symbol, o.user, o.side, o.tif, tag, ++arrival};
      const bool buy = o.side == tp::kBuy;
      size_t i = 1;
      uint32_t last_px = 0;
      uint64_t last_arr = 0;
      bool first = true;
      while (i < oe.size() && oe[i].msg.type == tp::kExecuted) {
        if (i + 1 >= oe.size()) return fail("unpaired 'E'");
        const auto& er = oe[i].msg.executed;
        const auto& ea = oe[i + 1].msg.executed;
        auto it = live.find(er.order_ref);
        if (it == live.end()) return fail("'E' for a resting ref %08x that is not live", er.order_ref);
        Ord& rs = it->second;
        if (er.liquidity != tp::kLiqAdded || ea.liquidity != tp::kLiqRemoved) return fail("'E' liquidity order");
        if (oe[i].dst != rs.tag || oe[i + 1].dst != tag) return fail("'E' routed to the wrong session");
        if (er.match_id != next_match || ea.match_id != next_match) return fail("match id %u, want %u", er.match_id, next_match);
        next_match++;
        if (er.qty == 0 || er.qty != ea.qty || er.price != ea.price || er.price != rs.price) return fail("'E' qty/price");
        if (rs.sym != o.symbol || rs.side == o.side) return fail("matched the wrong book");
        if (buy ? er.price > o.price : er.price < o.price) return fail("fill outside the limit");
        if (!first && (buy ? er.price < last_px : er.price > last_px)) return fail("fills not best price first");
        if (!first && er.price == last_px && rs.arrival < last_arr) return fail("fills not oldest first");
        first = false;
        last_px = er.price;
        last_arr = rs.arrival;
        rs.filled += er.qty;
        ag.filled += ea.qty;
        if (er.leaves != rs.leaves() || ea.leaves != ag.leaves()) return fail("'E' leaves");
        if (er.order_ref == 0 || ea.order_ref != a.order_ref || er.user != rs.user || er.token != rs.token ||
            ea.token != o.token || er.side != rs.side || ea.side != o.side)
          return fail("'E' ids");
        if (mi >= mdv.size() || mdv[mi].type != tp::kMdExec) return fail("missing MD 'E'");
        const auto& me_ = mdv[mi++].md_exec;
        if (me_.order_ref != er.order_ref || me_.qty != er.qty || me_.price != er.price || me_.match_id != er.match_id ||
            me_.side != rs.side)
          return fail("MD 'E' differs from the OE 'E'");
        if (rs.leaves() == 0) { shadow_release(er.order_ref); live.erase(it); }
        n_fill++;
        i += 2;
      }
      if (ag.leaves() && o.tif == tp::kIoc) {
        if (i >= oe.size() || oe[i].msg.type != tp::kCanceled || oe[i].msg.canceled.reason != tp::kCxlIoc ||
            oe[i].msg.canceled.qty != ag.leaves() || oe[i].dst != tag || oe[i].msg.canceled.token != o.token)
          return fail("IOC remainder 'C' missing or wrong");
        ag.canceled += oe[i].msg.canceled.qty;
        n_ioc++;
        i++;
      }
      if (i != oe.size()) return fail("extra OE responses");
      if (ag.leaves()) {
        if (mi >= mdv.size() || mdv[mi].type != tp::kMdAdd || mdv[mi].md_add.order_ref != a.order_ref ||
            mdv[mi].md_add.qty != ag.leaves() || mdv[mi].md_add.price != o.price)
          return fail("missing MD 'A'");
        mi++;
        live[a.order_ref] = ag;
        live_refs.push_back(a.order_ref);
      } else {
        if (ag.filled + ag.canceled != ag.qty) return fail("aggressor qty not conserved");
        shadow_release(a.order_ref);  // after the resting slots it emptied
      }
    } else if (in.type == tp::kCancel) {
      if (oe.size() != 1 || oe[0].dst != tag) return fail("'X' needs exactly one response to the sender");
      const auto& x = in.cancel;
      auto it = live.find(x.order_ref);
      const bool ok = x.symbol < tp::kNumSymbols && it != live.end() && it->second.sym == x.symbol &&
                      it->second.user == x.user;
      if (oe[0].msg.type == tp::kRejected) {
        rej[char(oe[0].msg.rejected.reason)]++;
        if (ok) return fail("valid 'X' rejected '%c'", oe[0].msg.rejected.reason);
        if (!mdv.empty()) return fail("'J' with MD");
        return expect_reject(in, oe[0].msg);
      }
      if (!ok) return fail("invalid 'X' accepted");
      const auto& c = oe[0].msg.canceled;
      if (c.type != tp::kCanceled || c.reason != tp::kCxlUser || c.qty != it->second.leaves() || c.token != x.token ||
          c.order_ref != x.order_ref)
        return fail("'C' 'U' fields");
      if (mdv.empty() || mdv[0].type != tp::kMdCancel || mdv[0].md_cancel.canceled != c.qty ||
          mdv[0].md_cancel.remaining != 0)
        return fail("MD 'X'");
      mi = 1;
      shadow_release(x.order_ref);
      live.erase(it);
      n_cxl++;
    } else {
      rej[char(oe.at(0).msg.rejected.reason)]++;
      if (oe.size() != 1 || oe[0].msg.type != tp::kRejected || oe[0].msg.rejected.reason != tp::kRejType)
        return fail("unknown type not rejected 'T'");
    }
    return check_q(mi, before);
  }

  bool valid_enter(const tp::Enter& o) {
    return o.symbol < tp::kNumSymbols && (o.side == tp::kBuy || o.side == tp::kSell) && o.tif <= tp::kIoc &&
           o.qty && o.qty <= tp::kMaxQty && !me.halted(o.symbol) && o.price >= me.band_base(o.symbol) &&
           o.price - me.band_base(o.symbol) < tp::kBandTicks;
  }
  // The reason must be the first failing check of the validation order.
  bool expect_reject(const tp::Msg& in, const tp::Msg& j) {
    char want = 0;
    if (in.type == tp::kEnter) {
      const auto& o = in.enter;
      if (o.symbol >= tp::kNumSymbols) want = 'S';
      else if ((o.side != tp::kBuy && o.side != tp::kSell) || o.tif > tp::kIoc) want = 'D';
      else if (!o.qty || o.qty > tp::kMaxQty) want = 'Q';
      else if (me.halted(o.symbol)) want = 'H';
      else if (o.price < me.band_base(o.symbol) || o.price - me.band_base(o.symbol) >= tp::kBandTicks) want = 'P';
      else if (live.size() >= me.capacity()) want = 'F';
    } else if (in.type == tp::kCancel) {
      const auto& x = in.cancel;
      auto it = live.find(x.order_ref);
      if (x.symbol >= tp::kNumSymbols) want = 'S';
      else if (it == live.end() || it->second.sym != x.symbol) want = 'R';
      else if (it->second.user != x.user) want = 'W';
    } else {
      want = 'T';
    }
    const auto& r = j.rejected;
    if (r.reason != want) return fail("reject '%c', want '%c'", r.reason, want ? want : '-');
    if (r.rej_type != in.type || std::memcmp(&r.symbol, in.raw + 4, 8) != 0 || r.ts != now)
      return fail("'J' fields not as received");
    return true;
  }

  bool check_q(size_t mi, const tp::MdTop before[tp::kNumSymbols]) {
    const auto& mdv = out.md;
    int nq = 0;
    for (uint16_t s = 0; s < tp::kNumSymbols; s++) {
      tp::MdTop t = me.top(s);
      tp::MdTop rt = md.top(s);
      if (t.flags != rt.flags || t.bid_px != rt.bid_px || t.bid_qty != rt.bid_qty || t.ask_px != rt.ask_px ||
          t.ask_qty != rt.ask_qty)
        return fail("replica top differs from the engine's, symbol %u", s);
      if ((t.flags & 3) == 3 && t.bid_px >= t.ask_px) return fail("book crossed, symbol %u: %u / %u", s, t.bid_px, t.ask_px);
      const bool changed = t.flags != before[s].flags || t.bid_px != before[s].bid_px ||
                           t.bid_qty != before[s].bid_qty || t.ask_px != before[s].ask_px ||
                           t.ask_qty != before[s].ask_qty;
      bool sent = false;
      for (auto& m : mdv) if (m.type == tp::kMdTop && m.md_top.symbol == s) sent = true;
      if (changed != sent) return fail("'Q' %s for symbol %u", sent ? "sent without a change" : "missing", s);
      nq += sent;
    }
    if (mi + size_t(nq) != mdv.size()) return fail("unexpected MD (%zu expected, %zu sent)", mi + nq, mdv.size());
    for (size_t k = mi; k < mdv.size(); k++) if (mdv[k].type != tp::kMdTop) return fail("'Q' not last");
    if (me.live() != live.size()) return fail("engine has %u live orders, ledger %zu", me.live(), live.size());
    return true;
  }

  // Engine book == ledger == MD replica, in priority order for the engine.
  bool full_compare() {
    size_t n = 0;
    for (uint16_t s = 0; s < tp::kNumSymbols; s++) {
      auto bk = me.book(s);
      n += bk.size();
      uint64_t prev_arr = 0;
      uint32_t prev_px = 0;
      uint8_t prev_side = 0;
      for (auto& b : bk) {
        auto it = live.find(b.ref);
        if (it == live.end()) return fail("engine order %08x not in the ledger", b.ref);
        const Ord& o = it->second;
        if (o.sym != s || o.side != b.side || o.price != b.price || o.leaves() != b.qty || o.user != b.user ||
            o.token != b.token || o.tag != b.tag)
          return fail("engine order %08x differs from the ledger", b.ref);
        auto rt = md.orders().find(b.ref);
        if (rt == md.orders().end() || rt->second.qty != b.qty || rt->second.price != b.price ||
            rt->second.side != b.side || rt->second.sym != s)
          return fail("engine order %08x differs from the MD replica", b.ref);
        if (b.side == prev_side && b.price == prev_px && o.arrival < prev_arr) return fail("time priority broken");
        prev_side = b.side; prev_px = b.price; prev_arr = o.arrival;
      }
    }
    if (n != live.size() || n != md.orders().size())
      return fail("book sizes: engine %zu, ledger %zu, replica %zu", n, live.size(), md.orders().size());
    return true;
  }

  bool do_clear() {
    tp::MdTop before[tp::kNumSymbols];
    for (uint16_t s = 0; s < tp::kNumSymbols; s++) before[s] = me.top(s);
    const size_t n = live.size();
    me.clear(now, out);
    n_clear++;
    if (!out.new_epoch) return fail("CLEAR without a new epoch");
    if (out.oe.size() != n) return fail("CLEAR sent %zu 'C', %zu orders were live", out.oe.size(), n);
    for (auto& o : out.oe) {
      auto it = live.find(o.msg.canceled.order_ref);
      if (o.msg.type != tp::kCanceled || o.msg.canceled.reason != tp::kCxlKilled || it == live.end() ||
          o.dst != it->second.tag || o.msg.canceled.qty != it->second.leaves() || o.msg.canceled.token != it->second.token)
        return fail("CLEAR 'C' 'K'");
      live.erase(it);
      n_kill++;
    }
    for (auto& m : out.md) {
      std::string e = md.apply(m);
      if (!e.empty()) return fail("MD replica after CLEAR: %s", e.c_str());
    }
    if (!md.orders().empty()) return fail("replica not empty after CLEAR");
    live_refs.clear();
    next_match = 1;
    sfree.clear();
    shwm = 0;
    // one 'Q' per symbol that had orders, after all the 'X's
    size_t nx = 0;
    bool seen_q = false;
    for (auto& m : out.md) {
      if (m.type == tp::kMdTop) seen_q = true;
      else if (seen_q) return fail("CLEAR: MD 'X' after a 'Q'");
    }
    for (uint16_t s = 0; s < tp::kNumSymbols; s++) {
      const bool had = before[s].flags != 0;
      int q = 0;
      for (auto& m : out.md) q += m.type == tp::kMdTop && m.md_top.symbol == s;
      if (q != (had ? 1 : 0)) return fail("CLEAR: %d 'Q' for symbol %u", q, s);
      if (me.top(s).flags != 0) return fail("CLEAR left symbol %u non-empty", s);
    }
    for (auto& m : out.md) nx += m.type == tp::kMdCancel;
    if (nx != n) return fail("CLEAR: %zu MD 'X' for %zu orders", nx, n);
    return full_compare();
  }

  bool run(uint64_t n, uint64_t full_every) {
    for (step = 1; step <= n && !failed; step++) {
      now += 1 + r(1000);
      // operator actions
      if (chance(5)) { if (!do_clear()) break; continue; }
      if (chance(20)) {  // halt a symbol for ~2000 messages
        uint16_t s = uint16_t(r(tp::kNumSymbols));
        if (!me.halted(s)) { me.set_halt(s, true, now, out); n_halt++; }
      }
      for (uint16_t s = 0; s < tp::kNumSymbols; s++)
        if (me.halted(s) && chance(500)) me.set_halt(s, false, now, out);
      if (chance(20)) {
        uint16_t s = uint16_t(r(tp::kNumSymbols));
        uint32_t base = tp::kDefaultBandBase + uint32_t(r(3)) * 1000;
        bool empty = me.book(s).empty();
        bool ok = me.set_band(s, base, now, out);
        if (ok != empty) return fail("set_band returned %d with %s book", ok, empty ? "an empty" : "a non-empty");
        if (ok) { mid[s] = base + 2048; n_band++; }
      }
      if (step % 20000 == 1) {  // phases: build (deep books), normal, drain
        static const uint32_t pc[3] = {50, 300, 600}, pa[3] = {100, 300, 500};
        int ph = int(r(3));
        p_cancel = pc[ph];
        p_aggr = pa[ph];
        n_phase[ph]++;
      }
      tp::Msg m;
      uint64_t k = r(1000);
      if (k < 10) { m = gen_enter(); m.type = uint8_t("ZAEQ\0C"[r(6)]); }
      else if (k < 10 + p_cancel) m = gen_cancel();
      else m = gen_enter();
      Tag tag = tags[r(6)];
      tp::MdTop before[tp::kNumSymbols];
      for (uint16_t s = 0; s < tp::kNumSymbols; s++) before[s] = me.top(s);
      me.process(m, tag, now, out);
      if (!check_event(m, tag, before)) break;
      if (live.size() > max_live) max_live = live.size();
      if (step % full_every == 0 && !full_compare()) break;
    }
    if (!failed) full_compare();
    return !failed;
  }
};

}  // namespace

int main(int argc, char** argv) {
  uint64_t n = 10000000, seed = 1, full = 1000;
  uint32_t cap = tp::kOrderSlots;
  for (int i = 1; i + 1 < argc; i += 2) {
    if (!std::strcmp(argv[i], "-n")) n = std::strtoull(argv[i + 1], nullptr, 0);
    else if (!std::strcmp(argv[i], "-seed")) seed = std::strtoull(argv[i + 1], nullptr, 0);
    else if (!std::strcmp(argv[i], "-cap")) cap = uint32_t(std::strtoul(argv[i + 1], nullptr, 0));
    else if (!std::strcmp(argv[i], "-full")) full = std::strtoull(argv[i + 1], nullptr, 0);
    else { std::fprintf(stderr, "usage: fuzz [-n N] [-seed S] [-cap SLOTS] [-full EVERY]\n"); return 2; }
  }
  auto t0 = std::chrono::steady_clock::now();
  Fuzz f(seed, cap);
  bool ok = f.run(n, full ? full : 1000);
  double secs = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  std::string rj;
  for (auto& kv : f.rej) rj += std::string(1, kv.first) + "=" + std::to_string(kv.second) + " ";
  std::printf("%s seed %llu cap %u: %llu msgs in %.1f s; accepted %llu, fills %llu, cancels %llu, IOC rest %llu, "
              "CLEAR %llu (killed %llu), halt %llu, band %llu, max live %llu; rejects %s\n",
              ok ? "PASS" : "FAIL", (unsigned long long)seed, cap, (unsigned long long)(ok ? n : f.step), secs,
              (unsigned long long)f.n_acc, (unsigned long long)f.n_fill, (unsigned long long)f.n_cxl,
              (unsigned long long)f.n_ioc, (unsigned long long)f.n_clear, (unsigned long long)f.n_kill,
              (unsigned long long)f.n_halt, (unsigned long long)f.n_band, (unsigned long long)f.max_live, rj.c_str());
  return ok ? 0 : 1;
}
