// flow.cpp - oec flow: liquidity provider (random-walk ladder with cancel/replace) and --replay.
#include "oec.h"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <fstream>
#include <random>

namespace oec {

namespace {

struct FlowCfg {
  std::vector<uint16_t> syms{0};
  uint32_t mid = 0, band_base = tp::kDefaultBandBase, spread = 2, depth = 5, size = 10;
  double rate = 100, duration = 10, walk_hz = 5, replace_frac = 1.0;
  uint64_t seed = 0;
  bool cleanup = true, verbose = false;
  uint16_t user = 2;
  std::string replay;
  int stats_ms = 1000;
};

struct Counters {
  uint64_t sent_o = 0, sent_x = 0, dgrams = 0, timeouts = 0, mid_moves = 0, late_acks = 0, stuck = 0;
};

class Flow {
 public:
  Flow(Common& c, FlowCfg& f) : c_(c), f_(f), rng_(f.seed) {
    for (auto s : f_.syms) mid_[s] = f_.mid;
  }
  int run();

 private:
  Common& c_;
  FlowCfg& f_;
  std::mt19937_64 rng_;
  OeSession s_;
  Tracker t_;
  Counters k_;
  std::map<uint16_t, uint32_t> mid_;
  size_t rr_ = 0;
  uint64_t t0_ = 0;
  std::vector<tp::Msg> rx_;
  // Orders not done yet, by token (the same order as t_.orders): what step() looks at. t_.orders
  // also holds the finished ones until the next prune (~1000 at 20k msg/s), which step() must not
  // scan on every slot. Pointers into t_.orders stay valid: prune_done() erases only done orders.
  std::map<uint32_t, OrderState*> live_;
  std::vector<uint32_t> pick_;  // step() scratch

  uint32_t clampb(int64_t p) const {
    int64_t lo = f_.band_base, hi = int64_t(f_.band_base) + tp::kBandTicks - 1;
    return uint32_t(p < lo ? lo : p > hi ? hi : p);
  }
  // Ladder price of level i (0 = best) for (sym, side).
  uint32_t level_px(uint32_t mid, uint8_t side, uint32_t i) const {
    int64_t bb = int64_t(mid) - f_.spread / 2, ba = bb + f_.spread;
    return clampb(side == tp::kBuy ? bb - i : ba + i);
  }
  // On one of the depth levels: clampb is monotonic, so the levels cover one contiguous price range.
  bool on_ladder(const OrderState& o) const {
    uint32_t mid = mid_.at(o.sym), a = level_px(mid, o.side, 0), b = level_px(mid, o.side, f_.depth - 1);
    return o.price >= std::min(a, b) && o.price <= std::max(a, b);
  }
  void track_done(uint32_t tok) {  // after a response: an order that is done leaves live_
    auto it = t_.orders.find(tok);
    if (it != t_.orders.end() && it->second.done) live_.erase(tok);
  }
  bool enter(uint16_t sym, uint8_t side, uint32_t px, uint32_t qty, uint8_t tif, uint16_t user, uint32_t tok,
             uint16_t ev);
  bool cancel(uint32_t tok, uint16_t ev);
  bool step();                  // one message slot of the random flow
  void drain_until(uint64_t mono_deadline);
  void handle(const tp::Msg& m);
  void check_timeouts();
  void stats(bool final);
  int do_cleanup();
  int run_replay();
};

bool Flow::enter(uint16_t sym, uint8_t side, uint32_t px, uint32_t qty, uint8_t tif, uint16_t user, uint32_t tok,
                 uint16_t ev) {
  tp::Msg m = make_enter(side, tif, sym, user, tok, px, qty);
  auto& o = t_.orders[tok];
  o.sym = sym, o.user = user, o.side = side, o.tif = tif, o.price = px, o.qty = o.leaves = qty;
  if (!o.done) live_[tok] = &o;
  o.sent_ns = now_ns();
  uint32_t w[4] = {sym, side, px, qty};
  g_log.event(tp::kLogDecision, ev, tok, sym, mid_.count(sym) ? mid_[sym] : 0, w, 4);
  if (f_.verbose) printf("-> %s\n", fmt_msg(Dir::Request, m).c_str());
  k_.sent_o++;
  k_.dgrams++;
  return s_.send(&m, 1);
}

bool Flow::cancel(uint32_t tok, uint16_t ev) {
  auto& o = t_.orders[tok];
  uint32_t ct = next_token();
  tp::Msg m = make_cancel(o.sym, o.user, ct, o.ref);
  o.cancel_sent = true;
  o.sent_ns = now_ns();
  t_.cancels[ct] = o.ref;
  uint32_t w[4] = {o.sym, o.side, o.price, o.leaves};
  g_log.event(tp::kLogDecision, ev, tok, o.sym, o.ref, w, 4);
  if (f_.verbose) printf("-> %s\n", fmt_msg(Dir::Request, m).c_str());
  k_.sent_x++;
  k_.dgrams++;
  return s_.send(&m, 1);
}

void Flow::handle(const tp::Msg& m) {
  uint32_t tok = t_.apply(m, now_ns());
  if (!tok) g_log.event(tp::kLogError, kErrUnmatched, m.type, 0, 0);
  else track_done(tok);
  if (tok && m.type == tp::kAccepted) {
    auto& o = t_.orders[tok];
    if (o.zombie && !o.done && !o.cancel_sent) {
      k_.late_acks++;
      cancel(tok, kEvLateAck);
    }
  }
  if (f_.verbose || (m.type == tp::kRejected && !c_.quiet))
    printf("<- %s%s\n", fmt_msg(Dir::Response, m).c_str(), tok ? "" : "  (unmatched)");
}

// Handles responses until mono time dl. Whatever has already arrived is read even when dl is past:
// when the schedule runs behind, step() needs the 'A's to free ladder levels, and an unread
// response only ages in the socket (before: send-only spins of up to 50 ms, zlab 20k run 2026-11-30).
void Flow::drain_until(uint64_t dl) {
  while (!g_stop) {
    int64_t left = int64_t(dl - mono_ns());
    if (left < 0) left = 0;
    rx_.clear();
    if (s_.recv(rx_, left) < 0) {
      g_stop = 1;  // socket error (exchange not reachable)
      return;
    }
    for (auto& m : rx_) handle(m);
    if (left == 0 && s_.last_batch() == 0) return;  // time is up and the socket is empty
  }
}

void Flow::check_timeouts() {
  const uint64_t now = now_ns(), tmo = uint64_t(c_.timeout_ms) * 1000000ull;
  for (auto& kv : t_.orders) {
    auto& o = kv.second;
    if (o.done || now - o.sent_ns < tmo) continue;
    if (!o.acked && !o.zombie) {
      // No 'A' yet: stop counting it on its level (it is refilled), but keep tracking it. If the
      // 'A' arrives late, handle() cancels it at once, so nothing rests untracked.
      k_.timeouts++;
      g_log.event(tp::kLogError, kErrTimeout, kv.first, 0, 0);
      o.zombie = true;
    }
  }
  for (auto it = t_.cancels.begin(); it != t_.cancels.end();) {
    uint32_t tok = t_.ref2tok.count(it->second) ? t_.ref2tok[it->second] : 0;
    auto o = tok ? t_.orders.find(tok) : t_.orders.end();
    if (o != t_.orders.end() && now - o->second.sent_ns >= tmo) {
      k_.timeouts++;
      g_log.event(tp::kLogError, kErrTimeout, it->first, 1, it->second);
      o->second.cancel_sent = false;
      it = t_.cancels.erase(it);
    } else if (o == t_.orders.end()) {
      it = t_.cancels.erase(it);  // order already finished (filled before the cancel)
    } else {
      ++it;
    }
  }
}

bool Flow::step() {
  std::uniform_real_distribution<double> U(0, 1);
  // Mid random walk: on average walk_hz moves per second per symbol.
  for (auto s : f_.syms)
    if (f_.walk_hz > 0 && U(rng_) < f_.walk_hz / f_.rate) {
      int d = U(rng_) < 0.5 ? -1 : 1;
      uint32_t old = mid_[s];
      mid_[s] = clampb(int64_t(old) + d);
      k_.mid_moves++;
      g_log.event(tp::kLogDecision, kEvMidMove, s, 0, mid_[s], &old, 1);
    }
  uint16_t sym = f_.syms[rr_++ % f_.syms.size()];
  // 1) cancel an order that fell off the ladder (the lowest token first)
  for (auto& kv : live_) {
    auto& o = *kv.second;
    if (o.sym == sym && o.acked && !o.done && !o.cancel_sent && o.cancel_rejects < 3 && !on_ladder(o))
      return cancel(kv.first, kEvCancelOff);
  }
  // 2) fill an empty ladder level (best levels first, alternating sides)
  const uint32_t mid = mid_.at(sym);
  for (uint32_t i = 0; i < f_.depth; i++)
    for (uint8_t side : {tp::kBuy, tp::kSell}) {
      uint32_t px = level_px(mid, side, i);
      bool occ = false;
      for (auto& kv : live_) {
        auto& o = *kv.second;
        if (o.sym == sym && o.side == side && o.price == px && !o.done && !o.cancel_sent && !o.zombie) {
          occ = true;
          break;
        }
      }
      if (!occ) {
        std::uniform_int_distribution<uint32_t> Q(std::max(1u, f_.size / 2), std::max(1u, f_.size + f_.size / 2));
        return enter(sym, side, px, Q(rng_), tp::kDay, f_.user, next_token(), kEvEnter);
      }
    }
  // 3) ladder full: cancel/replace a random live order (its level is refilled after the 'C')
  if (U(rng_) < f_.replace_frac) {
    pick_.clear();
    for (auto& kv : live_) {
      auto& o = *kv.second;
      if (o.sym == sym && o.acked && !o.done && !o.cancel_sent && o.cancel_rejects < 3) pick_.push_back(kv.first);
    }
    if (!pick_.empty())
      return cancel(pick_[std::uniform_int_distribution<size_t>(0, pick_.size() - 1)(rng_)], kEvReplace);
  }
  return true;
}

void Flow::stats(bool final) {
  double el = (mono_ns() - t0_) / 1e9;
  uint32_t w[8] = {uint32_t(k_.sent_o), uint32_t(k_.sent_x), uint32_t(t_.n_a), uint32_t(t_.n_e),
                   uint32_t(t_.n_c),    uint32_t(t_.n_j),    uint32_t(t_.fill_qty), uint32_t(k_.timeouts)};
  g_log.event(tp::kLogStats, kStatFlow, uint32_t(t_.open_count()), 0, uint32_t(el * 1000), w, 8);
  if (c_.quiet && !final) return;
  std::string mids;
  for (auto& kv : mid_) mids += " " + std::to_string(kv.first) + ":" + std::to_string(kv.second);
  printf("%s%7.2fs sent O %llu X %llu (%.0f msg/s) | A %llu E %llu C %llu J %llu fill %llu | open %zu | timeouts %llu "
         "late-A %llu | mid%s\n",
         final ? "final " : "", el, (unsigned long long)k_.sent_o, (unsigned long long)k_.sent_x,
         el > 0 ? (k_.sent_o + k_.sent_x) / el : 0.0, (unsigned long long)t_.n_a, (unsigned long long)t_.n_e,
         (unsigned long long)t_.n_c, (unsigned long long)t_.n_j, (unsigned long long)t_.fill_qty, t_.open_count(),
         (unsigned long long)k_.timeouts, (unsigned long long)k_.late_acks, mids.c_str());
  fflush(stdout);
}

int Flow::do_cleanup() {
  // Cancel every resting order, paced at the flow rate, and keep going until nothing is open:
  // orders that get their 'A' during cleanup (late or zombie) are canceled as soon as they are
  // acked. Bounded by max(2 s, 2 x --timeout) after the last progress.
  const uint64_t gap = uint64_t(1e9 / f_.rate);
  const uint64_t bound = std::max<uint64_t>(2000000000ull, 2ull * uint64_t(c_.timeout_ms) * 1000000ull);
  size_t first = 0;
  for (auto& kv : t_.orders) first += !kv.second.done;
  g_log.event(tp::kLogDecision, kEvCleanup, uint32_t(first), 0, 0);
  if (!c_.quiet) printf("cleanup: %zu open orders\n", first);
  uint64_t next = mono_ns(), last_progress = mono_ns();
  size_t last_open = first;
  for (;;) {
    bool sent = false;
    for (auto& kv : t_.orders) {
      auto& o = kv.second;
      if (o.acked && !o.done && !o.cancel_sent && o.cancel_rejects < 3) {
        if (!cancel(kv.first, kEvCleanup)) return 1;
        sent = true;
        next += gap;
        drain_until(next);
        break;  // the map may change while draining; rescan
      }
    }
    if (!sent) drain_until(mono_ns() + 10000000ull);
    size_t open = 0;
    for (auto& kv : t_.orders) open += !kv.second.done;
    if (open == 0) break;
    if (open < last_open || sent) last_open = open, last_progress = mono_ns();
    if (mono_ns() - last_progress >= bound) break;
  }
  drain_until(mono_ns() + uint64_t(c_.wait_ms) * 1000000ull);  // late fills / duplicates
  size_t unacked = 0, pending = 0, stuck = 0, other = 0;
  for (auto& kv : t_.orders) {
    auto& o = kv.second;
    if (o.done) continue;
    if (!o.acked) unacked++;
    else if (o.cancel_sent) pending++;
    else if (o.cancel_rejects >= 3) stuck++;
    else other++;
  }
  size_t left = unacked + pending + stuck + other;
  k_.stuck = stuck;
  if (left) {
    uint32_t w[4] = {uint32_t(unacked), uint32_t(pending), uint32_t(stuck), uint32_t(other)};
    g_log.event(tp::kLogError, kErrCleanup, uint32_t(left), 0, 0, w, 4);
    fprintf(stderr, "oec flow: cleanup incomplete: %zu orders may still rest (%zu never acked, %zu cancel without "
                    "answer, %zu cancel rejected 3x, %zu other)\n", left, unacked, pending, stuck, other);
    return 1;
  }
  if (!c_.quiet) printf("cleanup: done, nothing open\n");
  return 0;
}

int Flow::run() {
  if (!s_.open(c_)) return 1;
  if (!f_.replay.empty()) return run_replay();
  uint32_t w[6] = {f_.mid, f_.spread, f_.depth, f_.size, uint32_t(f_.rate), uint32_t(f_.seed)};
  g_log.event(tp::kLogState, kStStart, uint32_t(f_.syms.size()), f_.user, uint32_t(f_.duration * 1000), w, 6);
  if (!c_.quiet)
    printf("flow: syms %zu mid %u spread %u depth %u size %u rate %.0f/s duration %.0fs seed %llu user %u -> %s:%u\n",
           f_.syms.size(), f_.mid, f_.spread, f_.depth, f_.size, f_.rate, f_.duration, (unsigned long long)f_.seed,
           f_.user, c_.host.c_str(), c_.port);
  const uint64_t gap = uint64_t(1e9 / f_.rate), stats_gap = uint64_t(f_.stats_ms) * 1000000ull;
  t0_ = mono_ns();
  const uint64_t end = t0_ + uint64_t(f_.duration * 1e9);
  uint64_t next = t0_, next_stats = t0_ + stats_gap, next_prune = t0_ + 100000000ull;
  while (!g_stop && mono_ns() < end) {
    if (!step()) break;
    next += gap;
    if (int64_t(mono_ns() - next) > int64_t(100 * gap)) next = mono_ns();  // fell far behind: don't burst
    drain_until(next);
    if (mono_ns() >= next_prune) {
      check_timeouts();
      t_.prune_done();
      next_prune += 100000000ull;
    }
    if (mono_ns() >= next_stats) {
      stats(false);
      next_stats += stats_gap;
    }
  }
  bool interrupted = g_stop;
  g_stop = 0;  // let cleanup run after Ctrl-C
  int crc = f_.cleanup ? do_cleanup() : 0;
  s_.sync_drops();
  stats(true);
  if (k_.late_acks) printf("flow: %llu late 'A's (after --timeout) were canceled on arrival\n",
                           (unsigned long long)k_.late_acks);
  g_log.event(tp::kLogState, kStStop, uint32_t(t_.open_count()), interrupted, 0);
  return crc || (f_.cleanup && t_.open_count()) ? 1 : 0;
}

// --replay file.csv: t_us,O,side,sym,qty,price[,tif[,user[,token]]]  |  t_us,X,sym,REF
// REF is an order ref, or #N = the ref returned for the order on line N of this file.
int Flow::run_replay() {
  struct Ev {
    uint64_t t_ns;
    int line;
    bool is_x;
    uint8_t side, tif;
    uint32_t sym, qty, px, user, tok, ref;
    int ref_line;
  };
  std::ifstream in(f_.replay);
  if (!in) {
    fprintf(stderr, "oec flow: cannot open %s\n", f_.replay.c_str());
    return 1;
  }
  std::vector<Ev> evs;
  std::map<int, uint32_t> line_tok;
  std::string l;
  int ln = 0;
  while (std::getline(in, l)) {
    ln++;
    auto v = split(l, ',');
    if (v.empty() || v[0].empty() || v[0][0] == '#' || v[0] == "t_us") continue;
    Ev e{};
    e.line = ln;
    uint64_t tus;
    bool ok = v.size() >= 4 && parse_u64(v[0], tus) && tus < (1ull << 44);
    if (ok && v[1] == "O") {
      e.user = c_.user;
      ok = v.size() >= 6 && v.size() <= 9 && parse_side(v[2], e.side) && parse_u32(v[3], e.sym) && parse_u32(v[4], e.qty) &&
           parse_price(v[5], e.px) && (v.size() < 7 || parse_tif(v[6], e.tif)) &&
           (v.size() < 8 || v[7].empty() || parse_u32(v[7], e.user)) && (v.size() < 9 || v[8].empty() || parse_u32(v[8], e.tok));
      ok = ok && e.sym <= 0xffff && e.user <= 0xffff;
      if (!e.tok) e.tok = next_token();
      line_tok[ln] = e.tok;
    } else if (ok && v[1] == "X") {
      e.is_x = true;
      e.user = c_.user;
      ok = v.size() == 4 && parse_u32(v[2], e.sym) && e.sym <= 0xffff;
      if (ok && v[3][0] == '#') {
        uint32_t n;
        ok = parse_u32(v[3].substr(1), n) && line_tok.count(int(n));
        e.ref_line = int(n);
      } else if (ok) {
        ok = parse_u32(v[3], e.ref);
      }
    } else {
      ok = false;
    }
    if (!ok) {
      fprintf(stderr, "oec flow: %s:%d: bad replay line: %s\n", f_.replay.c_str(), ln, l.c_str());
      return 2;
    }
    e.t_ns = uint64_t(tus) * 1000ull;
    evs.push_back(e);
  }
  std::stable_sort(evs.begin(), evs.end(), [](const Ev& a, const Ev& b) { return a.t_ns < b.t_ns; });
  g_log.event(tp::kLogState, kStStart, uint32_t(evs.size()), 1, 0);
  if (!c_.quiet) printf("replay: %zu events from %s -> %s:%u\n", evs.size(), f_.replay.c_str(), c_.host.c_str(), c_.port);
  t0_ = mono_ns();
  uint64_t next_stats = t0_ + uint64_t(f_.stats_ms) * 1000000ull;
  int skipped = 0;
  for (auto& e : evs) {
    if (g_stop) break;
    drain_until(t0_ + e.t_ns);
    if (e.is_x) {
      uint32_t ref = e.ref;
      uint32_t user = e.user;
      if (e.ref_line) {
        auto it = t_.orders.find(line_tok[e.ref_line]);
        if (it == t_.orders.end() || !it->second.acked) {
          fprintf(stderr, "oec flow: line %d: order of line %d has no ref yet, cancel skipped\n", e.line, e.ref_line);
          g_log.event(tp::kLogError, kErrTimeout, uint32_t(e.line), 2, uint32_t(e.ref_line));
          skipped++;
          continue;
        }
        ref = it->second.ref;
        user = it->second.user;
      }
      uint32_t ct = next_token();
      t_.cancels[ct] = ref;
      tp::Msg m = make_cancel(uint16_t(e.sym), uint16_t(user), ct, ref);
      g_log.event(tp::kLogDecision, kEvReplay, uint32_t(e.line), 'X', ref);
      if (f_.verbose) printf("-> %s\n", fmt_msg(Dir::Request, m).c_str());
      k_.sent_x++;
      if (!s_.send(&m, 1)) return 1;
    } else {
      g_log.event(tp::kLogDecision, kEvReplay, uint32_t(e.line), 'O', e.tok);
      if (!enter(uint16_t(e.sym), e.side, e.px, e.qty, e.tif, uint16_t(e.user), e.tok, kEvEnter)) return 1;
    }
    if (mono_ns() >= next_stats) {
      stats(false);
      next_stats += uint64_t(f_.stats_ms) * 1000000ull;
    }
  }
  drain_until(mono_ns() + uint64_t(c_.timeout_ms) * 1000000ull);
  bool interrupted = g_stop;
  g_stop = 0;
  int crc = f_.cleanup ? do_cleanup() : 0;
  s_.sync_drops();
  stats(true);
  if (skipped) printf("replay: %d cancels skipped\n", skipped);
  g_log.event(tp::kLogState, kStStop, uint32_t(t_.open_count()), interrupted, uint32_t(skipped));
  return skipped || k_.timeouts || crc ? 1 : 0;
}

}  // namespace

// oec flow [--syms 0,1] [--mid T (default band middle)] [--band-base T (default 10000)] [--spread T] [--depth N] [--size Q] [--rate MSG/S]
//          [--duration S] [--walk-hz F] [--replace F] [--seed N] [--no-cleanup] [-v]
//          [--stats-ms N] | --replay file.csv [--cleanup]
int cmd_flow(Common& c, std::vector<std::string>& a) {
  Opts o(a);
  FlowCfg f;
  std::string syms;
  if (o.str("--syms", syms)) {
    f.syms.clear();
    for (auto& x : split(syms, ',')) {
      uint32_t v;
      if (!parse_u32(x, v) || v > 0xffff) {
        fprintf(stderr, "oec flow: bad --syms %s\n", syms.c_str());
        return 2;
      }
      f.syms.push_back(uint16_t(v));
    }
  }
  std::string px;
  if (o.str("--mid", px) && !parse_price(px, f.mid)) return fprintf(stderr, "oec flow: bad --mid\n"), 2;
  o.u32("--band-base", f.band_base);
  o.u32("--spread", f.spread);
  o.u32("--depth", f.depth);
  o.u32("--size", f.size);
  o.dbl("--rate", f.rate);
  o.dbl("--duration", f.duration);
  o.dbl("--walk-hz", f.walk_hz);
  o.dbl("--replace", f.replace_frac);
  uint32_t sm = 0;
  int64_t seed = 0;
  if (o.i64("--seed", seed)) {
    f.seed = uint64_t(seed);
    // Tokens from the seed too (splitmix64), so a seeded run sends the same tokens every time.
    uint64_t z = f.seed + 0x9e3779b97f4a7c15ull;
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ull;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebull;
    set_token_base(uint32_t(z ^ (z >> 31)) & ~0xfffu);
  } else {
    f.seed = now_ns() & 0xffffffff;
  }
  f.user = c.user;  // main sets 2 for flow unless --user was given
  if (o.u32("--stats-ms", sm) && sm) f.stats_ms = int(sm);
  f.cleanup = !o.flag("--no-cleanup");
  if (o.str("--replay", f.replay)) f.cleanup = o.flag("--cleanup");
  f.verbose = o.flag("-v") || o.flag("--verbose");
  if (o.bad_left("flow")) return 2;
  if (!f.mid) f.mid = f.band_base + tp::kBandTicks / 2;  // default: middle of the band
  if (!a.empty() || f.rate <= 0 || f.depth == 0 || f.depth > 64 || f.size == 0 || f.spread == 0 || f.syms.empty()) {
    fputs(cmd_usage("flow").c_str(), stderr);
    return 2;
  }
  Flow fl(c, f);
  return fl.run();
}

}  // namespace oec
