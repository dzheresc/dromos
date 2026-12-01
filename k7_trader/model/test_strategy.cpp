// test_strategy.cpp - directed unit tests for tr::Strategy (no framework). Exits 1 on any failure.
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "strategy.h"

using namespace tr;

[[maybe_unused]] static std::string show(const std::string& v) { return "\"" + v + "\""; }
template <class T>
static std::string show(T v) { return std::to_string((long long)v); }
static int g_checks = 0, g_fails = 0;
static const char* g_test = "";
#define CHECK(c)                                                                                  \
  do {                                                                                            \
    g_checks++;                                                                                   \
    if (!(c)) { g_fails++; std::printf("FAIL %s:%d [%s] %s\n", __FILE__, __LINE__, g_test, #c); } \
  } while (0)
#define CHECK_EQ(a, b)                                                                            \
  do {                                                                                            \
    g_checks++;                                                                                   \
    auto va_ = (a); auto vb_ = (b);                                                               \
    if (!(va_ == vb_)) {                                                                          \
      g_fails++;                                                                                  \
      std::printf("FAIL %s:%d [%s] %s == %s (%s vs %s)\n", __FILE__, __LINE__, g_test, #a, #b,     \
                  show(va_).c_str(), show(vb_).c_str());                                          \
    }                                                                                             \
  } while (0)

static const uint64_t MS = 1000000;

struct H {
  Strategy st;
  Output out;
  uint64_t now = 5 * MS;
  H() { st.log_opts.all_decisions = true; }  // the directed tests look at every evaluation; test_dedup covers the rule
  void tick(uint64_t ns = MS) { now += ns; }
  Output& P(uint8_t id, uint16_t sym, uint32_t v) { st.on_param(id, sym, v, now, out); return out; }
  // symbol set up: fv, edge, clip, max_pos, enable
  void setup(uint16_t s, uint32_t fv, uint32_t edge, uint32_t clip, uint32_t max_pos, bool en = true) {
    P(kPFv, s, fv); P(kPEdge, s, edge); P(kPClip, s, clip); P(kPMaxPos, s, max_pos); P(kPEnable, s, en);
  }
  Output& Q(uint16_t s, uint32_t bpx, uint32_t bq, uint32_t apx, uint32_t aq, MdFlags f = {}, bool bid = true,
            bool ask = true) {
    tp::Msg m{};
    m.md_top.type = tp::kMdTop;
    m.md_top.symbol = s;
    m.md_top.flags = uint8_t((bid ? tp::kTopBidValid : 0) | (ask ? tp::kTopAskValid : 0));
    m.md_top.bid_px = bid ? bpx : 0; m.md_top.bid_qty = bid ? bq : 0;
    m.md_top.ask_px = ask ? apx : 0; m.md_top.ask_qty = ask ? aq : 0;
    st.on_md(m, f, now, out);
    return out;
  }
  Output& MD(uint8_t type, MdFlags f = {}) { tp::Msg m{}; m.type = type; st.on_md(m, f, now, out); return out; }
  // exchange responses to the outstanding order of symbol s
  Output& A(uint16_t s) { tp::Msg m{}; m.accepted.type = 'A'; m.accepted.symbol = s; m.accepted.token = tok(s); m.accepted.order_ref = 0x4000 + s; st.on_oe(m, now, out); return out; }
  Output& E(uint16_t s, uint32_t q, uint32_t px, uint32_t leaves) {
    tp::Msg m{}; m.executed.type = 'E'; m.executed.symbol = s; m.executed.token = tok(s); m.executed.qty = q;
    m.executed.price = px; m.executed.leaves = leaves; m.executed.liquidity = 'R';
    st.on_oe(m, now, out); return out;
  }
  Output& C(uint16_t s, uint32_t q) { tp::Msg m{}; m.canceled.type = 'C'; m.canceled.reason = 'I'; m.canceled.symbol = s; m.canceled.token = tok(s); m.canceled.qty = q; st.on_oe(m, now, out); return out; }
  Output& J(uint16_t s, uint8_t why) { tp::Msg m{}; m.rejected.type = 'J'; m.rejected.reason = why; m.rejected.symbol = s; m.rejected.token = tok(s); st.on_oe(m, now, out); return out; }
  uint32_t tok(uint16_t s) const { return st.outstanding(s).token; }
  // decision codes of the last call, in order
  std::vector<int> dec() const { std::vector<int> v; for (auto& r : out.log) if (r.kind == tp::kLogDecision) v.push_back(r.code); return v; }
  int last_dec() const { auto v = dec(); return v.empty() ? -1 : v.back(); }
};

static void test_unknown_disabled() {
  g_test = "unknown/disabled";
  H h;
  h.P(kPFv, 0, 1000);
  CHECK(h.out.orders.empty());
  CHECK_EQ(h.last_dec(), kDecTopUnknown);                   // param write before any 'Q'
  CHECK_EQ(h.out.log[0].kind, tp::kLogState);
  CHECK_EQ(h.out.log[0].code, kStParam);
  CHECK_EQ(h.out.log[0].peer_ip, uint32_t(kPFv));
  CHECK_EQ(h.out.log[0].aux, 1000u);
  h.Q(0, 990, 5, 995, 5);                                   // edge would be met, but not enabled
  CHECK_EQ(h.last_dec(), kDecDisabled);
  CHECK(h.out.orders.empty());
  CHECK_EQ(h.out.log[0].kind, tp::kLogMdIn);                // copy of the MD message first
}

static void test_fire_and_respond() {
  g_test = "fire";
  H h;
  h.setup(0, 1000, 2, 5, 20);
  h.Q(0, 990, 10, 997, 10);                                 // ask 997 <= 1000 - 2: buy
  CHECK_EQ(h.out.orders.size(), 1u);
  const auto& o = h.out.orders[0].enter;
  CHECK_EQ(o.type, tp::kEnter); CHECK_EQ(o.side, tp::kBuy); CHECK_EQ(o.tif, tp::kIoc); CHECK_EQ(o.symbol, 0);
  CHECK_EQ(o.user, 100); CHECK_EQ(o.token, 1u); CHECK_EQ(o.price, 997u); CHECK_EQ(o.qty, 5u);  // clip
  CHECK_EQ(h.last_dec(), kDecFired);
  const auto& d = h.out.log[1];
  CHECK_EQ(d.kind, tp::kLogDecision); CHECK_EQ(d.peer_ip, 1000u); CHECK_EQ(d.aux, 5u);
  CHECK_EQ(d.peer_port, tp::kBuy << 8 | 0); CHECK_EQ(d.rsvd0, 0); CHECK(std::memcmp(d.msg, h.out.orders[0].raw, 32) == 0);
  CHECK_EQ(h.out.log.back().kind, tp::kLogOeOut);
  CHECK(h.st.outstanding(0).active);
  h.Q(0, 990, 10, 997, 10);                                 // one outstanding per symbol
  CHECK_EQ(h.last_dec(), kDecOutstanding); CHECK(h.out.orders.empty());
  h.A(0);
  CHECK_EQ(h.st.outstanding(0).ref, 0x4000u);
  h.E(0, 3, 997, 2);
  CHECK_EQ(h.st.position(0), 3);
  CHECK_EQ(h.st.edge_buy(0), 9);                            // (1000 - 997) * 3
  CHECK(h.st.outstanding(0).active);
  CHECK_EQ(h.out.log.back().code, kStPosition);
  CHECK_EQ(h.out.log.back().peer_ip, 3u);
  h.C(0, 2);                                                // IOC remainder: order done
  CHECK(!h.st.outstanding(0).active);
  CHECK_EQ(h.out.log.back().code, kStOrderDone);
  CHECK_EQ(h.out.log.back().aux, 3u);                       // filled qty
  h.tick();
  h.Q(0, 990, 10, 997, 10);                                 // free again, new window
  CHECK_EQ(h.out.orders.size(), 1u);
  CHECK_EQ(h.out.orders[0].enter.token, 2u);
  h.E(0, 5, 996, 0);                                        // a full fill completes it
  CHECK(!h.st.outstanding(0).active);
  CHECK_EQ(h.st.position(0), 8);
  CHECK_EQ(h.st.edge_buy(0), 9 + 20);                       // fills at 996 count (1000 - 996) * 5
  h.tick();
  h.P(kPClip, 0, 1);
  CHECK_EQ(h.out.orders.size(), 1u);                        // the clip write re-evaluates and fires 1 lot
  h.E(0, 1, 997, 0);                                        // a 1-lot full fill completes it
  CHECK(!h.st.outstanding(0).active);
  h.P(kPClip, 0, 5);
  h.tick();
  h.Q(0, 990, 10, 997, 10);
  h.J(0, 'H');                                              // reject completes it too
  CHECK(!h.st.outstanding(0).active);
  CHECK_EQ(h.st.stats().rejects, 1u);
  CHECK_EQ(h.st.stats().orders, 4u);
  CHECK_EQ(h.st.stats().fills, 3u);
  CHECK_EQ(h.st.stats().filled_qty, 9u);
}

static void test_edge_boundaries() {
  g_test = "edge";
  H h;
  h.setup(1, 2000, 5, 100, 1000);
  h.Q(1, 1990, 7, 1996, 7);                                 // ask 1996 > 1995, bid 1990 < 2005
  CHECK_EQ(h.last_dec(), kDecEdgeNotMet);
  h.tick(); h.Q(1, 1990, 7, 1995, 7);                       // ask == fv - edge: buy
  CHECK_EQ(h.out.orders.size(), 1u); CHECK_EQ(h.out.orders[0].enter.qty, 7u);  // ask qty < clip
  h.C(1, 7);
  h.tick(); h.Q(1, 2005, 4, 2010, 7);                       // bid == fv + edge: sell
  CHECK_EQ(h.out.orders.size(), 1u);
  CHECK_EQ(h.out.orders[0].enter.side, tp::kSell); CHECK_EQ(h.out.orders[0].enter.price, 2005u);
  CHECK_EQ(h.out.orders[0].enter.qty, 4u);
  h.E(1, 4, 2006, 0);
  CHECK_EQ(h.st.position(1), -4);
  CHECK_EQ(h.st.edge_sell(1), (2006 - 2000) * 4);
  h.tick(); h.Q(1, 2004, 4, 2010, 7, {}, true, true);       // bid one tick short
  CHECK_EQ(h.last_dec(), kDecEdgeNotMet);
  h.tick(); h.Q(1, 0, 0, 1990, 3, {}, false, true);         // only an ask, with edge
  CHECK_EQ(h.out.orders.size(), 1u); CHECK_EQ(h.out.orders[0].enter.side, tp::kBuy);
  h.C(1, 3);
  h.tick(); h.Q(1, 2100, 3, 0, 0, {}, true, false);         // only a bid, with edge
  CHECK_EQ(h.out.orders[0].enter.side, tp::kSell);
  h.C(1, 3);
  h.tick(); h.Q(1, 0, 0, 0, 0, {}, false, false);           // empty book
  CHECK_EQ(h.last_dec(), kDecEdgeNotMet);
  // fv - edge below 0 never buys; fv + edge above 2^32-1 never sells (signed arithmetic). Params are set while
  // disabled (every write re-evaluates), then the enable write evaluates against the last 'Q'.
  h.P(kPEnable, 1, 0); h.P(kPFv, 1, 3); h.P(kPEdge, 1, 10);
  h.tick(); h.Q(1, 0xFFFFFFF0u, 1, 0, 1);
  CHECK_EQ(h.last_dec(), kDecDisabled);
  h.P(kPEnable, 1, 1);
  CHECK_EQ(h.out.orders.size(), 1u); CHECK_EQ(h.out.orders[0].enter.side, tp::kSell);  // ask 0 > 3 - 10
  h.C(1, 1);
  h.P(kPEnable, 1, 0); h.P(kPFv, 1, 0xFFFFFFF0u); h.P(kPEdge, 1, 0x20);
  h.tick(); h.Q(1, 0xFFFFFFFFu, 1, 0xFFFFFFD0u, 1);
  h.P(kPEnable, 1, 1);
  CHECK_EQ(h.out.orders.size(), 1u); CHECK_EQ(h.out.orders[0].enter.side, tp::kBuy);   // bid < fv + 0x20
  h.C(1, 1);
  // both sides with edge (stale / edge 0): buy first
  h.P(kPEnable, 1, 0); h.P(kPFv, 1, 500); h.P(kPEdge, 1, 0);
  h.tick(); h.Q(1, 600, 1, 400, 1);
  h.P(kPEnable, 1, 1);
  CHECK_EQ(h.out.orders.size(), 1u); CHECK_EQ(h.out.orders[0].enter.side, tp::kBuy);
}

static void test_position_limit() {
  g_test = "position";
  H h;
  h.setup(2, 1000, 1, 10, 12);
  h.Q(2, 900, 50, 990, 50);
  CHECK_EQ(h.out.orders[0].enter.qty, 10u);                 // clip
  h.E(2, 10, 990, 0);
  h.tick(); h.Q(2, 900, 50, 990, 50);
  CHECK_EQ(h.out.orders[0].enter.qty, 2u);                  // max_pos - pos
  h.E(2, 2, 990, 0);
  h.tick(); h.Q(2, 900, 50, 990, 50);
  CHECK_EQ(h.last_dec(), kDecPositionLimit); CHECK(h.out.orders.empty());
  CHECK_EQ(h.out.log.back().peer_port >> 8, tp::kBuy);
  h.tick(); h.Q(2, 1100, 50, 1200, 50);                     // selling is still allowed
  CHECK_EQ(h.out.orders[0].enter.qty, 10u);
  h.E(2, 10, 1100, 0);
  CHECK_EQ(h.st.position(2), 2);
  h.P(kPMaxPos, 2, 1);                                      // below |pos|: no buys, sells down to -1
  h.tick(); h.Q(2, 900, 50, 990, 50);
  CHECK_EQ(h.last_dec(), kDecPositionLimit);
  h.tick(); h.Q(2, 1100, 50, 1200, 50);
  CHECK_EQ(h.out.orders[0].enter.qty, 3u);                  // max_pos + pos = 1 + 2
  h.E(2, 3, 1100, 0);
  CHECK_EQ(h.st.position(2), -1);
  h.P(kPClip, 2, 0);                                        // clip 0 counts as disabled
  CHECK_EQ(h.last_dec(), kDecDisabled);
  h.P(kPMaxPos, 2, 100);
  CHECK_EQ(h.last_dec(), kDecDisabled);
  h.P(kPClip, 2, 0xFFFFFFFF);                               // clamped to 2^20-1
  CHECK_EQ(h.st.params(2).clip, tp::kMaxQty);
  CHECK_EQ(h.out.log[0].aux, tp::kMaxQty);
}

static void test_rate_limit() {
  g_test = "rate";
  H h;
  h.now = 10 * MS + 100;
  for (uint16_t s = 0; s < 3; s++) h.setup(s, 1000, 0, 1, 100);
  h.Q(0, 900, 5, 990, 5); CHECK_EQ(h.out.orders.size(), 1u);
  h.Q(1, 900, 5, 990, 5); CHECK_EQ(h.last_dec(), kDecRateLimit);  // same 1 ms window, rate 1
  CHECK_EQ(h.out.log.back().aux, 1u);
  h.now = 11 * MS - 1;
  h.Q(1, 900, 5, 990, 5); CHECK_EQ(h.last_dec(), kDecRateLimit);  // still the same window
  h.now = 11 * MS;
  h.Q(1, 900, 5, 990, 5); CHECK_EQ(h.out.orders.size(), 1u);      // next window
  h.P(kPRate, 0, 3);                                       // global write evaluates all symbols
  auto v = h.dec();
  CHECK(v == (std::vector<int>{kDecOutstanding, kDecOutstanding, kDecTopUnknown, kDecTopUnknown}));
  h.C(0, 1); h.C(1, 1);
  h.Q(0, 900, 5, 990, 5); CHECK_EQ(h.last_dec(), kDecFired);      // 2nd in this window
  h.Q(1, 900, 5, 990, 5); CHECK_EQ(h.last_dec(), kDecFired);      // 3rd
  h.Q(2, 900, 5, 990, 5); CHECK_EQ(h.last_dec(), kDecRateLimit);  // rate 3 reached
  h.P(kPRate, 0, 0);                                       // rate 0 blocks
  h.now = 50 * MS;
  h.Q(2, 900, 5, 990, 5); CHECK_EQ(h.last_dec(), kDecRateLimit);
  CHECK_EQ(h.st.stats().orders, 4u);
}

static void test_kill() {
  g_test = "kill";
  H h;
  h.setup(0, 1000, 0, 5, 100);
  h.setup(3, 1000, 0, 5, 100);
  h.P(kPRate, 0, 10);
  h.P(kPKill, 0, 1);
  h.Q(0, 900, 5, 990, 5);
  CHECK_EQ(h.last_dec(), kDecKill); CHECK(h.out.orders.empty());
  h.Q(3, 1100, 5, 1200, 5);
  CHECK_EQ(h.last_dec(), kDecKill);
  h.P(kPKill, 0, 0);                                        // release: both symbols evaluated, both fire
  CHECK_EQ(h.out.orders.size(), 2u);
  CHECK_EQ(h.out.orders[0].enter.symbol, 0);
  CHECK_EQ(h.out.orders[1].enter.symbol, 3);
  CHECK_EQ(h.out.orders[1].enter.side, tp::kSell);
  h.P(kPUser, 0, 105);
  h.C(0, 5); h.C(3, 5);
  h.tick(); h.Q(0, 900, 5, 990, 5);
  CHECK_EQ(h.out.orders[0].enter.user, 105);
  // kill also wins over an outstanding order, unknown top over kill
  h.P(kPKill, 0, 1);
  CHECK_EQ(h.dec()[0], kDecKill);                          // symbol 0 (outstanding) -> kill
  CHECK_EQ(h.dec()[1], kDecTopUnknown);                    // symbol 1 never had a 'Q'
  h.P(kPEnable, 3, 0);                                      // kill wins over disabled
  CHECK_EQ(h.last_dec(), kDecKill);
}

static void test_gap_epoch_snapshot() {
  g_test = "gap/epoch";
  H h;
  for (uint16_t s = 0; s < 2; s++) h.setup(s, 1000, 0, 5, 100);
  h.P(kPRate, 0, 100);
  h.Q(0, 900, 5, 1100, 5);
  h.Q(1, 900, 5, 1100, 5);
  CHECK(h.st.top_known(0) && h.st.top_known(1));
  MdFlags g; g.gap = true;
  h.MD(tp::kMdAdd, g);                                      // gap on a datagram starting with an 'A'
  CHECK(!h.st.top_known(0) && !h.st.top_known(1));
  CHECK_EQ(h.out.log[1].code, kStTopsUnknown); CHECK_EQ(h.out.log[1].aux, 1u);
  CHECK(h.dec().empty());                                   // only 'Q' is evaluated
  h.P(kPFv, 1, 2000);                                       // fv write against an unknown top
  CHECK_EQ(h.last_dec(), kDecTopUnknown); CHECK(h.out.orders.empty());
  h.Q(0, 900, 5, 990, 5);                                   // fresh 'Q' for symbol 0 only
  CHECK_EQ(h.out.orders.size(), 1u);
  CHECK(!h.st.top_known(1));
  MdFlags e; e.epoch_change = true;
  h.Q(1, 900, 5, 1100, 5, e);                               // epoch change and a 'Q' in one datagram
  CHECK(!h.st.top_known(0) && h.st.top_known(1));
  CHECK_EQ(h.out.log[1].aux, 2u);
  CHECK(h.st.outstanding(0).active);                        // outstanding kept across the epoch
  CHECK_EQ(h.st.stats().gaps, 1u); CHECK_EQ(h.st.stats().epochs, 1u);
  MdFlags sn; sn.snapshot = true;
  h.C(0, 5);
  h.tick(); h.Q(0, 900, 5, 990, 5, sn);                     // snapshot 'Q' refreshes and evaluates
  CHECK_EQ(h.out.orders.size(), 1u);
}

static void test_unmatched_and_bad_params() {
  g_test = "unmatched";
  H h;
  h.setup(0, 1000, 0, 5, 100);
  // an 'E' that matches no order still moves the position (and the edge, against the current fv)
  tp::Msg m{}; m.executed.type = 'E'; m.executed.side = tp::kSell; m.executed.symbol = 0; m.executed.token = 77;
  m.executed.qty = 2; m.executed.price = 1010;
  h.st.on_oe(m, h.now, h.out);                              // no outstanding order
  CHECK_EQ(h.out.log[1].kind, tp::kLogError); CHECK_EQ(h.out.log[1].code, kErrUnmatchedFill);
  CHECK_EQ(h.out.log[1].peer_ip, 77u); CHECK_EQ(h.out.log[1].aux, 2u);
  CHECK_EQ(h.out.log.back().code, kStPosition);
  CHECK_EQ(h.st.position(0), -2);
  CHECK_EQ(h.st.edge_sell(0), 20);                          // (1010 - 1000) * 2
  h.Q(0, 900, 5, 990, 5);
  CHECK(h.st.outstanding(0).active);
  m.executed.token = h.tok(0) + 1;                          // wrong token: moves the position, not the order state
  m.executed.side = tp::kBuy; m.executed.qty = 1; m.executed.price = 990;
  h.st.on_oe(m, h.now, h.out);
  CHECK_EQ(h.out.log[1].code, kErrUnmatchedFill); CHECK_EQ(h.st.position(0), -1);
  CHECK(h.st.outstanding(0).active);
  m.executed.side = 0;                                      // no B/S side: logged, no move
  h.st.on_oe(m, h.now, h.out);
  CHECK_EQ(h.out.log.back().code, kErrUnmatchedFill); CHECK_EQ(h.st.position(0), -1);
  CHECK_EQ(h.st.stats().unmatched_fills, 3u);
  m.executed.symbol = 9;                                    // symbol >= NSYM: unmatched, no position
  h.st.on_oe(m, h.now, h.out);
  CHECK_EQ(h.out.log.back().code, kErrUnmatched);
  tp::Msg x{}; x.type = 'X'; x.raw[8] = uint8_t(h.tok(0)); // a type the exchange never sends the trader
  h.st.on_oe(x, h.now, h.out);
  CHECK_EQ(h.out.log.back().code, kErrUnmatched);
  CHECK(h.st.outstanding(0).active);
  CHECK_EQ(h.st.stats().unmatched, 2u);
  h.P(kPFv, 4, 1);                                          // bad symbol
  CHECK_EQ(h.out.log.size(), 1u); CHECK_EQ(h.out.log[0].kind, tp::kLogError); CHECK_EQ(h.out.log[0].code, kErrBadParam);
  h.P(99, 0, 1);                                            // bad id
  CHECK_EQ(h.out.log[0].code, kErrBadParam); CHECK_EQ(h.out.log[0].peer_ip, 99u);
  h.P(kPKill, 77, 0);                                       // a global id ignores the symbol
  CHECK_EQ(h.out.log[0].code, kStParam); CHECK_EQ(h.out.log[0].peer_port, 0);
}

static void test_log_options() {
  g_test = "log options";
  H h;
  h.st.log_opts.copies = false;
  h.setup(0, 1000, 0, 5, 100);
  h.Q(0, 900, 5, 990, 5);
  for (auto& r : h.out.log) CHECK(r.kind == tp::kLogDecision || r.kind == tp::kLogState);
  CHECK_EQ(h.out.log.size(), 1u);
  CHECK_EQ(h.out.log[0].component, tp::kCompTrader);
  CHECK_EQ(h.out.log[0].ts, h.now);
}

static void test_timeout_and_late() {
  g_test = "timeout";
  H h;
  CHECK_EQ(h.st.ack_timeout_us(), 1000u);                   // default (BAR0 E3C reset value)
  h.setup(0, 1000, 0, 5, 100);
  h.setup(1, 1000, 0, 5, 100);
  h.P(kPRate, 0, 10);
  h.Q(0, 900, 5, 990, 5);                                   // fires at t0
  const uint32_t tok = h.tok(0);
  h.A(0);
  h.now += 1000000;                                         // exactly the timeout: not yet
  h.Q(1, 900, 5, 1100, 5);
  CHECK(h.st.outstanding(0).active);
  h.now += 1;                                               // past it: the next input times it out
  h.Q(1, 900, 5, 1100, 5);
  CHECK(!h.st.outstanding(0).active);
  CHECK(h.st.timed_out(0));
  CHECK_EQ(h.out.log[1].kind, tp::kLogError); CHECK_EQ(h.out.log[1].code, kErrTimeout);  // before the input's own records
  CHECK_EQ(h.out.log[1].peer_ip, tok); CHECK_EQ(h.out.log[1].peer_port, 0);
  CHECK_EQ(h.st.stats().timeouts, 1u);
  h.Q(0, 900, 5, 990, 5);                                   // symbol 0 now disabled
  CHECK_EQ(h.last_dec(), kDecDisabled);
  CHECK(h.out.orders.empty());
  // a late fill still moves the position, logged as late; its final response ends it
  tp::Msg e{}; e.executed.type = 'E'; e.executed.symbol = 0; e.executed.token = tok; e.executed.qty = 2;
  e.executed.price = 990; e.executed.leaves = 3;
  h.st.on_oe(e, h.now, h.out);
  CHECK_EQ(h.st.position(0), 2);
  CHECK_EQ(h.st.edge_buy(0), 20);
  CHECK_EQ(h.out.log[1].kind, tp::kLogError); CHECK_EQ(h.out.log[1].code, kErrLate); CHECK_EQ(h.out.log[1].aux, 2u);
  CHECK_EQ(h.out.log.back().code, kStPosition);
  tp::Msg c{}; c.canceled.type = 'C'; c.canceled.symbol = 0; c.canceled.token = tok; c.canceled.qty = 3;
  h.st.on_oe(c, h.now, h.out);
  CHECK_EQ(h.out.log.back().code, kErrLate);
  h.st.on_oe(c, h.now, h.out);                              // after the final one it's just unmatched
  CHECK_EQ(h.out.log.back().code, kErrUnmatched);
  CHECK_EQ(h.st.stats().late, 2u);
  // the operator's enable write clears the timeout
  h.P(kPEnable, 0, 1);
  CHECK(!h.st.timed_out(0));
  CHECK_EQ(h.out.orders.size(), 1u);                        // and re-evaluates: fires
  CHECK_EQ(h.out.aux.size(), 1u); CHECK_EQ(h.out.aux[0], 0u);  // fired by a param write: no t2t start
  // two timeouts on one symbol: a fill for the older order still moves the position (as an unmatched fill)
  const uint32_t tok2 = h.tok(0);                           // the order the enable write fired
  h.now += 2 * MS;
  h.Q(1, 900, 5, 1100, 5);                                  // times out tok2
  CHECK(h.st.timed_out(0));
  const int64_t p0 = h.st.position(0);
  e.executed.token = tok; e.executed.qty = 1; e.executed.leaves = 0; e.executed.side = tp::kBuy;
  h.st.on_oe(e, h.now, h.out);                              // the first order again (its late slot is gone)
  CHECK_EQ(h.out.log[1].code, kErrUnmatchedFill);
  CHECK_EQ(h.st.position(0), p0 + 1);
  e.executed.token = tok2; e.executed.qty = 3; e.executed.leaves = 2;
  h.st.on_oe(e, h.now, h.out);                              // the second one: a late response
  CHECK_EQ(h.out.log[1].code, kErrLate);
  CHECK_EQ(h.st.position(0), p0 + 4);
  h.P(kPEnable, 0, 1);
  // a final response 1 ns past the deadline, with no input in between, is late: the check runs before the input
  h.C(0, 5);                                                // (settle the order the enable write fired)
  h.now += 2 * MS;
  h.Q(0, 900, 5, 990, 5);
  CHECK_EQ(h.out.orders.size(), 1u);
  const uint32_t tok3 = h.tok(0);
  h.now += 1000001;
  tp::Msg fc{}; fc.canceled.type = 'C'; fc.canceled.symbol = 0; fc.canceled.token = tok3; fc.canceled.qty = 5;
  h.st.on_oe(fc, h.now, h.out);
  CHECK_EQ(h.out.log[1].code, kErrTimeout);                 // timed out first ...
  CHECK_EQ(h.out.log[2].code, kErrLate);                    // ... so the 'C' is a late response
  CHECK(h.st.timed_out(0));
  h.P(kPEnable, 0, 1);
  // ack_timeout 0 = never
  h.P(kPAckTimeout, 0, 0);
  CHECK_EQ(h.out.log[0].code, kStParam); CHECK_EQ(h.out.log[0].peer_ip, uint32_t(kPAckTimeout));
  h.now += 100 * MS;
  h.Q(0, 900, 5, 990, 5);
  CHECK(h.st.outstanding(0).active); CHECK_EQ(h.last_dec(), kDecOutstanding);
}

static void test_core_flags() {
  g_test = "core flags";
  H h;
  h.setup(2, 1000, 0, 5, 100);
  tp::Msg q{};
  q.md_top.type = 'Q'; q.md_top.symbol = 2; q.md_top.flags = 3;
  q.md_top.bid_px = 900; q.md_top.bid_qty = 5; q.md_top.ask_px = 990; q.md_top.ask_qty = 5;
  h.st.on_word(q, kInMd | kInFirst | kInLast | kInSnapshot | (7 << 8), h.now, h.out, 0x123456789ull);
  CHECK_EQ(h.out.orders.size(), 1u);
  CHECK_EQ(h.out.aux[0], 0x23456789u);                      // low 32 bits of the rx ts
  CHECK_EQ(h.out.log[0].kind, tp::kLogMdIn);
  tp::Msg j{}; j.rejected.type = 'J'; j.rejected.symbol = 2; j.rejected.token = h.tok(2);
  h.st.on_word(j, 0, h.now, h.out);                         // flags bit 0 clear: an OE response
  CHECK(!h.st.outstanding(2).active);
  CHECK_EQ(h.out.log[0].kind, tp::kLogOeIn);
  h.st.on_word(q, kInMd | kInFirst | kInGap, h.now, h.out); // gap flag
  CHECK_EQ(h.out.log[1].code, kStTopsUnknown); CHECK_EQ(h.out.log[1].aux, 1u);
  h.st.on_word(q, kInMd | kInFirst | kInEpoch | (8 << 8), h.now, h.out);
  CHECK_EQ(h.out.log[1].aux, 2u);
  CHECK_EQ(h.st.stats().gaps, 1u); CHECK_EQ(h.st.stats().epochs, 1u);
}

static void test_dedup() {
  g_test = "dedup";
  H h;
  h.st.log_opts.all_decisions = false;                     // the spec behaviour
  h.setup(0, 1000, 0, 5, 100);                              // 5 param writes: top unknown, logged once
  CHECK_EQ(h.st.stats().decisions[kDecTopUnknown], 5u);
  h.Q(0, 900, 5, 1100, 5);                                  // edge not met: new reason, logged
  CHECK_EQ(h.last_dec(), kDecEdgeNotMet);
  for (int i = 0; i < 10; i++) { h.Q(0, 900, 5, 1100, 5); CHECK(h.dec().empty()); }  // same reason: counted only
  CHECK_EQ(h.st.stats().decisions[kDecEdgeNotMet], 11u);
  h.Q(0, 900, 5, 990, 5);                                   // fires: always logged
  CHECK_EQ(h.last_dec(), kDecFired);
  h.Q(0, 900, 5, 990, 5);                                   // outstanding: new reason
  CHECK_EQ(h.last_dec(), kDecOutstanding);
  h.Q(0, 900, 5, 990, 5);
  CHECK(h.dec().empty());
  h.E(0, 5, 990, 0);
  h.tick();
  h.Q(0, 900, 5, 990, 5);                                   // fires again: logged even though the last was a fire
  CHECK_EQ(h.last_dec(), kDecFired);
  h.E(0, 5, 990, 0);
  h.tick();
  h.Q(0, 900, 5, 990, 5);
  CHECK_EQ(h.last_dec(), kDecFired);                        // fired twice in a row: both logged
  h.E(0, 5, 990, 0);
  h.P(kPKill, 0, 1);                                        // global: one record per symbol whose reason changed
  CHECK(h.dec() == (std::vector<int>{kDecKill, kDecTopUnknown, kDecTopUnknown, kDecTopUnknown}));  // 1..3: first record
  h.P(kPRate, 0, 5);                                        // nothing changed for anyone: no records
  CHECK(h.dec().empty());
  // symbols are deduped separately
  h.setup(1, 1000, 0, 5, 100);
  h.P(kPKill, 0, 0);
  h.Q(1, 900, 5, 1100, 5);
  CHECK_EQ(h.last_dec(), kDecEdgeNotMet);                   // symbol 1's first edge record, despite symbol 0's
  uint32_t total = 0;
  for (int c = 1; c <= 8; c++) total += h.st.stats().decisions[c];
  CHECK(total > 30u);
}

static void test_edge_wrap() {
  g_test = "edge wrap";
  H h;
  h.setup(0, 0, 0, 5, 100);                                 // fv 0
  tp::Msg m{}; m.executed.type = 'E'; m.executed.side = tp::kSell; m.executed.symbol = 0; m.executed.token = 9;
  m.executed.qty = 0xFFFFFFFFu; m.executed.price = 0xFFFFFFFFu;
  h.st.on_oe(m, h.now, h.out);                              // unmatched fill: (px - fv) * q = (2^32-1)^2 > 2^63
  const uint64_t one = uint64_t(0xFFFFFFFFu) * 0xFFFFFFFFu;
  CHECK_EQ(h.st.edge_sell(0), int64_t(one));                // wraps to a negative s64
  CHECK(h.st.edge_sell(0) < 0);
  h.st.on_oe(m, h.now, h.out);
  CHECK_EQ(h.st.edge_sell(0), int64_t(one + one));          // the sum wraps too
  m.executed.side = tp::kBuy; m.executed.price = 0;
  h.P(kPFv, 0, 0xFFFFFFFFu);
  h.st.on_oe(m, h.now, h.out);                              // (fv - px) * q for a buy, same extreme
  CHECK_EQ(h.st.edge_buy(0), int64_t(one));
}

// R3's integration case: a gap datagram whose 'Q' is for symbol 1, then a parameter write for symbol 0. Symbol 0's
// top was made unknown by the gap and nothing refreshed it: its evaluation is "top unknown" and must not fire on the
// pre-gap top. The global-write variant evaluates every symbol: 1 against its fresh top, 0/2/3 unknown.
static void test_gap_then_param() {
  g_test = "gap+param";
  for (int global = 0; global < 2; global++) {
    H h;
    for (uint16_t s = 0; s < 2; s++) h.setup(s, 1000, 0, 5, 100);
    h.P(kPRate, 0, 100);
    h.Q(0, 900, 5, 1100, 5);                                // symbol 0: known, no edge
    h.Q(1, 900, 5, 1100, 5);
    MdFlags g; g.gap = true;
    h.Q(1, 900, 5, 1100, 5, g);                             // the gapped datagram carries symbol 1's 'Q'
    CHECK(!h.st.top_known(0) && h.st.top_known(1));
    if (!global) {
      h.P(kPFv, 0, 2000);                                   // symbol 0 now "has edge" against its pre-gap top
      CHECK(h.out.orders.empty());
      CHECK_EQ(h.last_dec(), kDecTopUnknown);
      CHECK_EQ(h.out.log.back().peer_port & 0xFF, 0);
    } else {
      h.P(kPFv, 0, 2000);                                   // set while unknown (no fire), then a global write
      h.P(kPFv, 1, 2000);                                   // symbol 1 known: this fires (fresh top)
      CHECK_EQ(h.out.orders.size(), 1u);
      h.C(1, 5);
      h.tick();
      h.P(kPRate, 0, 50);                                   // global: 0 unknown, 1 fires again, 2/3 unknown
      auto v = h.dec();
      CHECK(v == (std::vector<int>{kDecTopUnknown, kDecFired, kDecTopUnknown, kDecTopUnknown}));
      CHECK_EQ(h.out.orders.size(), 1u);
      CHECK_EQ(h.out.orders[0].enter.symbol, 1);
    }
  }
}

// The contract tag: rx_ts is tag[127:64]; an order's aux is its low 32 bits; peer/dgram decode from tag[63:0].
static void test_contract_tag() {
  g_test = "contract tag";
  const Tag128 t = Tag128::make(0xA1B2C3D4E5F60718ull, 0x0A140002, 9100, 0xBEEF);
  CHECK_EQ(t.rx_ts(), 0xA1B2C3D4E5F60718ull);
  CHECK_EQ(t.peer_ip(), 0x0A140002u); CHECK_EQ(t.peer_port(), 9100); CHECK_EQ(t.dgram_id(), 0xBEEF);
  CHECK_EQ(t.hi, 0xA1B2C3D4E5F60718ull);                    // rx_ts in the top 64 bits
  CHECK_EQ(t.lo, 0x0A140002238CBEEFull);
  H h;
  h.setup(2, 1000, 0, 5, 100);
  tp::Msg q{};
  q.md_top.type = 'Q'; q.md_top.symbol = 2; q.md_top.flags = 3;
  q.md_top.bid_px = 900; q.md_top.bid_qty = 5; q.md_top.ask_px = 990; q.md_top.ask_qty = 5;
  h.st.on_word_tag(q, t, kInMd | kInFirst | kInLast, h.now, h.out);
  CHECK_EQ(h.out.orders.size(), 1u);
  CHECK_EQ(h.out.aux.size(), 1u);
  CHECK_EQ(h.out.aux[0], uint32_t(t.rx_ts()));             // aux == rx_ts[31:0] of the triggering input
  CHECK_EQ(h.out.aux[0], 0xE5F60718u);
}

int main() {
  test_gap_then_param();
  test_contract_tag();
  test_edge_wrap();
  test_dedup();
  test_timeout_and_late();
  test_core_flags();
  test_unknown_disabled();
  test_fire_and_respond();
  test_edge_boundaries();
  test_position_limit();
  test_rate_limit();
  test_kill();
  test_gap_epoch_snapshot();
  test_unmatched_and_bad_params();
  test_log_options();
  std::printf("%s: %d checks, %d failed\n", g_fails ? "FAIL" : "PASS", g_checks, g_fails);
  return g_fails ? 1 : 0;
}
