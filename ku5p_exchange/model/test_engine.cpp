// test_engine.cpp - directed unit tests for MatchEngine (no framework). Prints each failed check and a summary;
// exits 1 on any failure. Every MD message of every call also goes through an MdBook replica, which checks it.
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "match_engine.h"
#include "md_book.h"

using namespace tx;

static std::string show(const std::string& v) { return "\"" + v + "\""; }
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

static const Tag T1 = make_tag(2, 0x0A1E0002, 9001), T2 = make_tag(2, 0x0A1E0002, 9002),
                 T3 = make_tag(1, 0x0A140001, 9200);
static uint32_t R(uint32_t slot, uint32_t gen = 1) { return tp::make_ref(gen, slot); }

// Harness: an engine, the last call's output, an MD replica that checks every MD message, a clock.
struct H {
  MatchEngine me;
  Output out;
  MdBook md;
  uint64_t now = 1000;
  explicit H(uint32_t cap = tp::kOrderSlots, uint32_t base = 1000) : me(cap, base) {}
  void feed() {
    for (auto& m : out.md) {
      std::string e = md.apply(m);
      if (!e.empty()) { g_fails++; std::printf("FAIL [%s] MD replica: %s\n", g_test, e.c_str()); }
    }
    if (out.new_epoch) CHECK(md.orders().empty());
  }
  Output& O(uint8_t side, uint16_t sym, uint32_t px, uint32_t qty, uint8_t tif = tp::kDay, uint16_t user = 1,
            uint32_t token = 0, Tag tag = T1) {
    tp::Msg m{};
    m.enter.type = tp::kEnter;
    m.enter.side = side;
    m.enter.tif = tif;
    m.enter.symbol = sym;
    m.enter.user = user;
    m.enter.token = token;
    m.enter.price = px;
    m.enter.qty = qty;
    me.process(m, tag, ++now, out);
    feed();
    return out;
  }
  Output& X(uint16_t sym, uint32_t ref, uint16_t user = 1, uint32_t token = 0, Tag tag = T1) {
    tp::Msg m{};
    m.cancel.type = tp::kCancel;
    m.cancel.symbol = sym;
    m.cancel.user = user;
    m.cancel.token = token;
    m.cancel.order_ref = ref;
    me.process(m, tag, ++now, out);
    feed();
    return out;
  }
  Output& raw(const tp::Msg& m, Tag tag = T1) { me.process(m, tag, ++now, out); feed(); return out; }
  Output& clear() { me.clear(++now, out); feed(); return out; }
  std::string oe_types() const { std::string s; for (auto& o : out.oe) s += char(o.msg.type); return s; }
  std::string md_types() const { std::string s; for (auto& m : out.md) s += char(m.type); return s; }
  uint32_t ref() const { return out.oe.at(0).msg.accepted.order_ref; }  // ref from the last 'A'
};

static void check_reject(H& h, uint8_t reason, uint8_t rej_type) {
  CHECK_EQ(h.oe_types(), std::string("J"));
  if (h.out.oe.size() != 1) return;
  CHECK_EQ(h.out.oe[0].msg.rejected.reason, reason);
  CHECK_EQ(h.out.oe[0].msg.rejected.rej_type, rej_type);
  CHECK_EQ(h.out.oe[0].msg.rejected.ts, h.now);
  CHECK(h.out.md.empty());
}

static void test_rejects() {
  g_test = "rejects";
  H h;
  h.O(tp::kBuy, 4, 1000, 1, tp::kDay, 7, 0x77, T2);  check_reject(h, 'S', 'O');
  CHECK_EQ(h.out.oe[0].msg.rejected.symbol, 4);       // as received
  CHECK_EQ(h.out.oe[0].msg.rejected.user, 7);
  CHECK_EQ(h.out.oe[0].msg.rejected.token, 0x77u);
  CHECK_EQ(h.out.oe[0].dst, T2);
  h.O('Z', 0, 1000, 1);                               check_reject(h, 'D', 'O');
  h.O(tp::kBuy, 0, 1000, 1, 2);                       check_reject(h, 'D', 'O');
  h.O(tp::kBuy, 0, 1000, 0);                          check_reject(h, 'Q', 'O');
  h.O(tp::kBuy, 0, 1000, tp::kMaxQty + 1);            check_reject(h, 'Q', 'O');
  h.O(tp::kBuy, 0, 1000, tp::kMaxQty, tp::kIoc);      CHECK_EQ(h.oe_types(), std::string("AC"));  // max is fine
  h.O(tp::kBuy, 0, 999, 1);                           check_reject(h, 'P', 'O');
  h.O(tp::kBuy, 0, 1000 + 4096, 1);                   check_reject(h, 'P', 'O');
  h.O(tp::kBuy, 0, 0, 1);                             check_reject(h, 'P', 'O');
  h.O(tp::kBuy, 0, 0xFFFFFFFF, 1);                    check_reject(h, 'P', 'O');
  // first failing check wins: S > D > Q > H > P
  h.O('Z', 9, 5, 0);                                  check_reject(h, 'S', 'O');
  h.O('Z', 0, 5, 0);                                  check_reject(h, 'D', 'O');
  h.O(tp::kBuy, 0, 5, 0);                             check_reject(h, 'Q', 'O');
  // halted: 'H' for new orders (before 'P'); cancels still work and still send 'Q'
  h.O(tp::kSell, 1, 1500, 10); uint32_t r1 = h.ref();
  h.me.set_halt(1, true, h.now, h.out);
  CHECK_EQ(h.out.log.size(), 1u);
  CHECK_EQ(h.out.log[0].kind, tp::kLogState);
  CHECK_EQ(h.out.log[0].code, kEvHalt);
  h.O(tp::kBuy, 1, 1500, 1);                          check_reject(h, 'H', 'O');
  h.O(tp::kBuy, 1, 1, 1, tp::kIoc);                   check_reject(h, 'H', 'O');
  h.O(tp::kBuy, 1, 1500, 0);                          check_reject(h, 'Q', 'O');  // Q before H
  h.X(1, r1);                                         CHECK_EQ(h.oe_types(), std::string("C"));
  CHECK_EQ(h.md_types(), std::string("XQ"));
  h.me.set_halt(1, false, h.now, h.out);
  h.O(tp::kBuy, 1, 1500, 1); uint32_t r2 = h.ref();   CHECK_EQ(h.oe_types(), std::string("A"));
  // cancel: S > R > W
  h.O(tp::kSell, 0, 1200, 5, tp::kDay, 3); uint32_t r3 = h.ref();
  h.X(4, r3, 3);                                      check_reject(h, 'S', 'X');
  h.X(0, 0, 3);                                       check_reject(h, 'R', 'X');
  h.X(0, 0xFFFFFFFF, 3);                              check_reject(h, 'R', 'X');
  h.X(0, r3 + 1, 3);                                  check_reject(h, 'R', 'X');  // a slot not in use
  h.X(0, r3 ^ (1u << 14), 3);                         check_reject(h, 'R', 'X');  // right slot, wrong generation
  h.X(2, r3, 3);                                      check_reject(h, 'R', 'X');  // right ref, wrong symbol
  h.X(0, r2, 1);                                      check_reject(h, 'R', 'X');  // r2 rests under symbol 1
  h.X(4, 0, 3);                                       check_reject(h, 'S', 'X');  // S before R
  h.X(0, r3, 4, 0x99);                                check_reject(h, 'W', 'X');
  CHECK_EQ(h.out.oe[0].msg.rejected.token, 0x99u);
  h.X(2, r3, 4);                                      check_reject(h, 'R', 'X');  // R before W
  for (uint16_t u : {0, 99, 100, 109, 65535}) {          // any other user id is not the owner
    h.X(0, r3, u);                                    check_reject(h, 'W', 'X');
  }
  h.O(tp::kBuy, 0, 1200, 5);                          // fills r3 completely
  h.X(0, r3, 3);                                      check_reject(h, 'R', 'X');  // gone after a full fill
  // unknown types
  tp::Msg m{};
  m.type = 'Z';
  m.raw[4] = 9; m.raw[6] = 8; m.raw[8] = 0x55;
  h.raw(m);                                           check_reject(h, 'T', 'Z');  // T before S
  CHECK_EQ(h.out.oe[0].msg.rejected.symbol, 9);
  CHECK_EQ(h.out.oe[0].msg.rejected.user, 8);
  CHECK_EQ(h.out.oe[0].msg.rejected.token, 0x55u);
  m.type = 'A';                                       // an exchange->client type sent to the exchange
  h.raw(m);                                           check_reject(h, 'T', 'A');
  CHECK_EQ(h.me.stats().rejects, 33u);
}

static void test_refs_and_slots() {
  g_test = "refs/slots";
  H h(4);
  h.O(tp::kBuy, 0, 1100, 1);  CHECK_EQ(h.ref(), R(0));          // slot 0, generation 1
  h.O(tp::kBuy, 0, 1100, 1);  CHECK_EQ(h.ref(), R(1));
  h.O(tp::kBuy, 0, 1100, 1, tp::kIoc);  CHECK_EQ(h.ref(), R(2)); // IOC takes a slot too, then releases it
  CHECK_EQ(h.oe_types(), std::string("AC"));
  h.O(tp::kBuy, 0, 1100, 1);  CHECK_EQ(h.ref(), R(2, 2));       // LIFO: slot 2 again, next generation
  h.O(tp::kBuy, 0, 1100, 0);                                    // a 'J' takes no slot
  h.O(tp::kBuy, 0, 1100, 1);  CHECK_EQ(h.ref(), R(3));          // high-water mark
  h.X(0, R(1));
  h.X(0, R(0));
  h.O(tp::kSell, 1, 1300, 1);  CHECK_EQ(h.ref(), R(0, 2));      // last released first
  h.O(tp::kSell, 1, 1300, 1);  CHECK_EQ(h.ref(), R(1, 2));
  // one fill that empties both orders: the resting slot is released first, then the aggressor's (protocol.md)
  h.X(0, R(3));                                                  // free list: [3]
  h.O(tp::kBuy, 1, 1300, 1, tp::kIoc);  CHECK_EQ(h.ref(), R(3, 2));  // takes 3; frees resting 0, then 3
  h.O(tp::kBuy, 2, 1100, 1);  CHECK_EQ(h.ref(), R(3, 3));
  h.O(tp::kBuy, 2, 1100, 1);  CHECK_EQ(h.ref(), R(0, 3));
  // CLEAR: free list and high-water mark restart, generations do not; refs stay unique
  h.clear();
  h.O(tp::kBuy, 0, 1100, 1);  CHECK_EQ(h.ref(), R(0, 4));
  h.O(tp::kBuy, 0, 1100, 1);  CHECK_EQ(h.ref(), R(1, 3));
  h.O(tp::kBuy, 0, 1100, 1);  CHECK_EQ(h.ref(), R(2, 3));
  h.X(0, R(2, 2));                                               // an old-epoch ref is not live
  check_reject(h, 'R', 'X');
  // generation wrap: kGenMax -> 1, never 0
  H g(1);
  for (uint32_t i = 1; i <= tp::kGenMax + 1; i++) {
    g.O(tp::kBuy, 0, 1100, 1, tp::kIoc);
    if (i == 1 || i == tp::kGenMax || i == tp::kGenMax + 1) CHECK_EQ(g.ref(), R(0, i > tp::kGenMax ? 1 : i));
  }
  CHECK_EQ(g.ref() >> tp::kSlotBits, 1u);
}

static void test_band_edges() {
  g_test = "band";
  H h(tp::kOrderSlots, 5000);
  h.O(tp::kBuy, 0, 5000, 1);            CHECK_EQ(h.oe_types(), std::string("A"));      // lowest tick
  h.O(tp::kSell, 0, 5000 + 4095, 1);    CHECK_EQ(h.oe_types(), std::string("A"));      // highest tick
  CHECK_EQ(h.me.top(0).bid_px, 5000u);
  CHECK_EQ(h.me.top(0).ask_px, 9095u);
  h.O(tp::kBuy, 0, 4999, 1);            check_reject(h, 'P', 'O');
  h.O(tp::kSell, 0, 9096, 1);           check_reject(h, 'P', 'O');
  h.O(tp::kSell, 0, 5000, 1, tp::kIoc); CHECK_EQ(h.oe_types(), std::string("AEE"));    // hits the bid at 5000
  h.O(tp::kBuy, 0, 9095, 1, tp::kIoc);  CHECK_EQ(h.oe_types(), std::string("AEE"));    // hits the ask at 9095
  // the band moves only while both books are empty; otherwise the write is ignored and logged as 0x30
  h.O(tp::kBuy, 1, 5100, 1); uint32_t r = h.ref();
  CHECK(!h.me.set_band(1, 7000, h.now, h.out));
  CHECK_EQ(h.out.log.size(), 1u);
  CHECK_EQ(h.out.log[0].kind, tp::kLogError);
  CHECK_EQ(h.out.log[0].code, kEvBandIgnored);
  CHECK_EQ(h.out.log[0].peer_ip, 7000u);
  CHECK_EQ(h.out.log[0].peer_port, 1);
  CHECK_EQ(h.me.band_base(1), 5000u);
  h.X(1, r);
  h.O(tp::kSell, 1, 5200, 1); r = h.ref();                    // only an ask resting: still ignored
  CHECK(!h.me.set_band(1, 7000, h.now, h.out));
  h.X(1, r);
  CHECK(h.me.set_band(1, 7000, h.now, h.out));
  CHECK_EQ(h.out.log[0].kind, tp::kLogState);
  CHECK_EQ(h.out.log[0].code, kEvBand);
  CHECK(!h.me.set_band(2, 0xFFFFFFFF - 4094, h.now, h.out));
  CHECK(h.me.set_band(2, 0xFFFFFFFF - 4095, h.now, h.out));
  h.O(tp::kBuy, 2, 0xFFFFFFFF, 1);      CHECK_EQ(h.oe_types(), std::string("A"));
  h.O(tp::kBuy, 1, 5100, 1);            check_reject(h, 'P', 'O');
  h.O(tp::kBuy, 1, 7000, 1);            CHECK_EQ(h.oe_types(), std::string("A"));
  CHECK(h.me.set_band(3, 0, h.now, h.out));                  // price 0 is fine inside the band
  h.O(tp::kBuy, 3, 0, 1);               CHECK_EQ(h.oe_types(), std::string("A"));
  MatchEngine d;                                              // default base
  CHECK_EQ(d.band_base(0), tp::kDefaultBandBase);
}

static void test_rest_and_q() {
  g_test = "rest+Q";
  H h;
  h.O(tp::kBuy, 0, 1100, 10, tp::kDay, 5, 0xAB, T2);
  CHECK_EQ(h.oe_types(), std::string("A"));
  CHECK_EQ(h.md_types(), std::string("AQ"));
  const auto& a = h.out.oe[0].msg.accepted;
  CHECK_EQ(a.order_ref, R(0)); CHECK_EQ(a.qty, 10u); CHECK_EQ(a.price, 1100u); CHECK_EQ(a.token, 0xABu);
  CHECK_EQ(a.user, 5); CHECK_EQ(a.ts, h.now); CHECK_EQ(a.side, tp::kBuy); CHECK_EQ(a.tif, tp::kDay);
  CHECK_EQ(h.out.oe[0].dst, T2);
  const auto& ma = h.out.md[0].md_add;
  CHECK_EQ(ma.order_ref, R(0)); CHECK_EQ(ma.qty, 10u); CHECK_EQ(ma.price, 1100u); CHECK_EQ(ma.side, tp::kBuy);
  CHECK_EQ(ma.ts, h.now);
  const auto& q = h.out.md[1].md_top;
  CHECK_EQ(q.flags, tp::kTopBidValid); CHECK_EQ(q.bid_px, 1100u); CHECK_EQ(q.bid_qty, 10u);
  CHECK_EQ(q.ask_px, 0u); CHECK_EQ(q.ask_qty, 0u); CHECK_EQ(q.ts, h.now);
  h.O(tp::kBuy, 0, 1100, 5);   CHECK_EQ(h.md_types(), std::string("AQ"));        // qty at the best changed
  CHECK_EQ(h.out.md[1].md_top.bid_qty, 15u);
  h.O(tp::kBuy, 0, 1099, 5); uint32_t behind = h.ref();
  CHECK_EQ(h.md_types(), std::string("A"));                                      // behind the best: no Q
  h.O(tp::kSell, 0, 1200, 5);  CHECK_EQ(h.md_types(), std::string("AQ"));        // ask side appears
  CHECK_EQ(h.out.md[1].md_top.flags, tp::kTopBidValid | tp::kTopAskValid);
  h.O(tp::kSell, 0, 1201, 5);  CHECK_EQ(h.md_types(), std::string("A"));
  h.O(tp::kBuy, 1, 1100, 5);   CHECK_EQ(h.md_types(), std::string("AQ"));        // other symbol
  CHECK_EQ(h.out.md[1].md_top.symbol, 1);
  h.O(tp::kBuy, 0, 1101, 5); uint32_t best = h.ref();
  CHECK_EQ(h.md_types(), std::string("AQ"));                                     // new best price
  CHECK_EQ(h.out.md[1].md_top.bid_px, 1101u); CHECK_EQ(h.out.md[1].md_top.bid_qty, 5u);
  h.O(tp::kBuy, 0, 1000, 0);   CHECK(h.out.md.empty());                          // a reject has no MD
  h.O(tp::kBuy, 0, 1150, 1, tp::kIoc);                                           // IOC that rests nothing
  CHECK_EQ(h.oe_types(), std::string("AC")); CHECK(h.out.md.empty());
  h.X(0, behind);              CHECK_EQ(h.md_types(), std::string("X"));         // cancel behind the best: no Q
  h.X(0, best);                CHECK_EQ(h.md_types(), std::string("XQ"));        // cancel at the best: Q
  CHECK_EQ(h.out.md[1].md_top.bid_px, 1100u);
}

static void test_saturation() {
  g_test = "saturation";
  H h;
  for (int i = 0; i < 4200; i++) h.O(tp::kSell, 2, 1500, tp::kMaxQty);        // 4200 * (2^20-1) > 2^32
  CHECK_EQ(h.me.top(2).ask_qty, 0xFFFFFFFFu);
  h.O(tp::kSell, 2, 1500, 1);
  CHECK_EQ(h.md_types(), std::string("A"));                                      // saturated top did not change
  uint64_t total = 4200ull * tp::kMaxQty + 1;
  h.O(tp::kBuy, 2, 1500, tp::kMaxQty, tp::kIoc);                                 // take one order
  CHECK_EQ(h.md_types(), std::string("E"));
  total -= tp::kMaxQty;
  for (int i = 0; i < 200; i++) h.O(tp::kBuy, 2, 1500, tp::kMaxQty, tp::kIoc);
  total -= 200ull * tp::kMaxQty;
  CHECK(total < 0xFFFFFFFFull);
  CHECK_EQ(h.md_types(), std::string("EQ"));                                     // dropped below 2^32-1
  CHECK_EQ(h.out.md.back().md_top.ask_qty, uint32_t(total));
  for (int i = 0; i < 4200; i++) h.O(tp::kBuy, 3, 1400, tp::kMaxQty);        // the bid side saturates too
  CHECK_EQ(h.me.top(3).bid_qty, 0xFFFFFFFFu);
  CHECK_EQ(h.md.top(3).bid_qty, 0xFFFFFFFFu);
}

static void test_partial_fills() {
  g_test = "partial fills";
  H h;
  h.O(tp::kSell, 0, 1100, 5, tp::kDay, 11, 101, T2);  uint32_t s1 = h.ref();
  h.O(tp::kSell, 0, 1100, 3, tp::kDay, 12, 102, T3);  uint32_t s2 = h.ref();
  h.O(tp::kSell, 0, 1101, 4, tp::kDay, 11, 103, T2);  uint32_t s3 = h.ref();
  h.O(tp::kSell, 0, 1102, 10, tp::kDay, 13, 104, T3); uint32_t s4 = h.ref();
  h.O(tp::kSell, 0, 1103, 1, tp::kDay, 13, 105, T3);  uint32_t s5 = h.ref();
  h.O(tp::kBuy, 0, 1102, 15, tp::kDay, 20, 900, T1);  uint32_t b6 = h.ref();  // 5+3 @1100, 4 @1101, 3 of 10 @1102
  CHECK_EQ(h.oe_types(), std::string("AEEEEEEEE"));
  CHECK_EQ(h.md_types(), std::string("EEEEQ"));
  struct Want { uint32_t rref, px, qty, rleaves, aleaves; Tag rtag; uint16_t ruser; uint32_t rtok; };
  const Want w[4] = {{s1, 1100, 5, 0, 10, T2, 11, 101}, {s2, 1100, 3, 0, 7, T3, 12, 102},
                     {s3, 1101, 4, 0, 3, T2, 11, 103}, {s4, 1102, 3, 7, 0, T3, 13, 104}};
  for (int i = 0; i < 4; i++) {
    const auto& er = h.out.oe[1 + 2 * i];
    const auto& ea = h.out.oe[2 + 2 * i];
    CHECK_EQ(er.dst, w[i].rtag);
    CHECK_EQ(er.msg.executed.liquidity, tp::kLiqAdded);
    CHECK_EQ(er.msg.executed.side, tp::kSell);
    CHECK_EQ(er.msg.executed.symbol, 0);
    CHECK_EQ(er.msg.executed.order_ref, w[i].rref);
    CHECK_EQ(er.msg.executed.user, w[i].ruser);
    CHECK_EQ(er.msg.executed.token, w[i].rtok);
    CHECK_EQ(er.msg.executed.price, w[i].px);
    CHECK_EQ(er.msg.executed.qty, w[i].qty);
    CHECK_EQ(er.msg.executed.leaves, w[i].rleaves);
    CHECK_EQ(er.msg.executed.match_id, uint32_t(i + 1));
    CHECK_EQ(ea.dst, T1);
    CHECK_EQ(ea.msg.executed.liquidity, tp::kLiqRemoved);
    CHECK_EQ(ea.msg.executed.side, tp::kBuy);
    CHECK_EQ(ea.msg.executed.order_ref, b6);
    CHECK_EQ(ea.msg.executed.user, 20);
    CHECK_EQ(ea.msg.executed.token, 900u);
    CHECK_EQ(ea.msg.executed.price, w[i].px);         // always the resting price
    CHECK_EQ(ea.msg.executed.qty, w[i].qty);
    CHECK_EQ(ea.msg.executed.leaves, w[i].aleaves);
    CHECK_EQ(ea.msg.executed.match_id, uint32_t(i + 1));
    const auto& me = h.out.md[i].md_exec;
    CHECK_EQ(me.order_ref, w[i].rref); CHECK_EQ(me.qty, w[i].qty); CHECK_EQ(me.price, w[i].px);
    CHECK_EQ(me.side, tp::kSell); CHECK_EQ(me.match_id, uint32_t(i + 1)); CHECK_EQ(me.ts, h.now);
  }
  const auto& q = h.out.md[4].md_top;
  CHECK_EQ(q.flags, tp::kTopAskValid); CHECK_EQ(q.ask_px, 1102u); CHECK_EQ(q.ask_qty, 7u);
  auto b = h.me.book(0);
  CHECK_EQ(b.size(), 2u);
  CHECK_EQ(b[0].ref, s4); CHECK_EQ(b[0].qty, 7u); CHECK_EQ(b[1].ref, s5);
  // a DAY buy whose remainder rests after partial fills: MD E, E, A, then Q
  h.O(tp::kBuy, 0, 1103, 10, tp::kDay, 21);  uint32_t b7 = h.ref();  // 7 @1102, 1 @1103, rests 2 @1103
  CHECK_EQ(h.oe_types(), std::string("AEEEE"));
  CHECK_EQ(h.md_types(), std::string("EEAQ"));
  CHECK_EQ(h.out.md[2].md_add.order_ref, b7);
  CHECK_EQ(h.out.md[2].md_add.qty, 2u);
  CHECK_EQ(h.out.md[2].md_add.price, 1103u);
  CHECK_EQ(h.out.md[3].md_top.flags, tp::kTopBidValid);
  CHECK_EQ(h.out.md[3].md_top.bid_px, 1103u);
  CHECK_EQ(h.out.oe[4].msg.executed.leaves, 2u);
  // a sell matches bids >= its limit, best (highest) first, at the bid's price
  h.O(tp::kBuy, 0, 1090, 4);
  h.O(tp::kSell, 0, 1050, 5, tp::kIoc, 22);                          // 2 @1103, 3 @1090: no 'C'
  CHECK_EQ(h.oe_types(), std::string("AEEEE"));
  CHECK_EQ(h.out.oe[1].msg.executed.price, 1103u);
  CHECK_EQ(h.out.oe[3].msg.executed.price, 1090u);
  CHECK_EQ(h.out.oe[4].msg.executed.leaves, 0u);
  CHECK_EQ(h.me.stats().fills, 8u);
  CHECK_EQ(h.me.next_match(), 9u);
}

static void test_time_priority() {
  g_test = "time priority";
  H h;
  h.O(tp::kBuy, 2, 1500, 4, tp::kDay, 1); uint32_t a = h.ref();
  h.O(tp::kBuy, 2, 1500, 4, tp::kDay, 2); uint32_t b = h.ref();
  h.O(tp::kBuy, 2, 1499, 4, tp::kDay, 3); uint32_t c = h.ref();
  h.O(tp::kBuy, 2, 1500, 4, tp::kDay, 4); uint32_t d = h.ref();  // same price as a, b; later
  h.O(tp::kBuy, 2, 1501, 1, tp::kDay, 5); uint32_t e = h.ref();  // better price, newest
  h.O(tp::kSell, 2, 1499, 10, tp::kIoc, 9);
  std::vector<uint32_t> refs;
  for (auto& o : h.out.oe)
    if (o.msg.type == tp::kExecuted && o.msg.executed.liquidity == tp::kLiqAdded) refs.push_back(o.msg.executed.order_ref);
  CHECK(refs == (std::vector<uint32_t>{e, a, b, d}));
  CHECK_EQ(h.out.oe.back().msg.executed.qty, 1u);     // d gets only 1 of its 4
  CHECK_EQ(h.out.oe.back().msg.executed.leaves, 0u);  // aggressor done: no 'C'
  auto bk = h.me.book(2);
  CHECK_EQ(bk.size(), 2u);
  CHECK_EQ(bk[0].ref, d); CHECK_EQ(bk[0].qty, 3u); CHECK_EQ(bk[1].ref, c);
  // a partial fill keeps the order's place in the queue
  h.O(tp::kBuy, 2, 1500, 2, tp::kDay, 6); uint32_t f = h.ref();  // behind d
  h.O(tp::kSell, 2, 1500, 4, tp::kIoc);                          // 3 from d, 1 from f
  CHECK_EQ(h.out.oe[1].msg.executed.order_ref, d);
  CHECK_EQ(h.out.oe[3].msg.executed.order_ref, f);
  // self-match is allowed
  h.O(tp::kSell, 2, 1499, 1, tp::kIoc, 6);                       // user 6 hits its own f
  CHECK_EQ(h.oe_types(), std::string("AEE"));
  CHECK_EQ(h.out.oe[1].msg.executed.user, h.out.oe[2].msg.executed.user);
}

static void test_ioc() {
  g_test = "IOC";
  H h;
  h.O(tp::kBuy, 0, 1300, 1, tp::kIoc, 1, 31);            // nothing to match
  CHECK_EQ(h.oe_types(), std::string("AC"));
  CHECK(h.out.md.empty());
  const auto& c = h.out.oe[1].msg.canceled;
  CHECK_EQ(c.reason, tp::kCxlIoc); CHECK_EQ(c.qty, 1u); CHECK_EQ(c.token, 31u); CHECK_EQ(c.order_ref, h.ref());
  CHECK_EQ(c.ts, h.now);
  CHECK_EQ(h.me.live(), 0u);
  h.O(tp::kSell, 0, 1300, 3);
  h.O(tp::kSell, 0, 1305, 3);
  h.O(tp::kBuy, 0, 1302, 10, tp::kIoc, 1, 32); uint32_t ioc = h.ref();  // 3 filled, 7 canceled, never rests
  CHECK_EQ(h.oe_types(), std::string("AEEC"));
  CHECK_EQ(h.md_types(), std::string("EQ"));
  CHECK_EQ(h.out.oe[3].msg.canceled.qty, 7u);
  CHECK_EQ(h.out.oe[3].msg.canceled.reason, tp::kCxlIoc);
  CHECK_EQ(h.out.oe[3].msg.canceled.token, 32u);
  CHECK_EQ(h.out.oe[3].dst, T1);
  CHECK_EQ(h.out.md[1].md_top.flags, tp::kTopAskValid);
  CHECK_EQ(h.out.md[1].md_top.ask_px, 1305u);
  h.O(tp::kBuy, 0, 1305, 3, tp::kIoc);                   // exact full fill: no 'C'
  CHECK_EQ(h.oe_types(), std::string("AEE"));
  CHECK_EQ(h.md_types(), std::string("EQ"));
  CHECK_EQ(h.out.md[1].md_top.flags, 0);
  CHECK_EQ(h.me.live(), 0u);
  h.O(tp::kSell, 0, 1310, 2);
  h.O(tp::kBuy, 0, 1310, 50, tp::kIoc);                  // remainder 48
  CHECK_EQ(h.oe_types(), std::string("AEEC"));
  CHECK_EQ(h.out.oe[3].msg.canceled.qty, 48u);
  h.X(0, ioc);                                           // an IOC never rests
  check_reject(h, 'R', 'X');
}

static void test_cancel() {
  g_test = "cancel";
  H h;
  h.O(tp::kSell, 3, 2000, 10, tp::kDay, 42, 7, T2); uint32_t r = h.ref();
  h.O(tp::kBuy, 3, 2000, 4, tp::kIoc);                   // partial fill: 6 left
  h.X(3, r, 42, 0xC0FFEE, T3);                           // cancel from another session of the same user
  CHECK_EQ(h.oe_types(), std::string("C"));
  CHECK_EQ(h.md_types(), std::string("XQ"));
  const auto& c = h.out.oe[0];
  CHECK_EQ(c.dst, T3);                                    // to the canceling session only
  CHECK_EQ(c.msg.canceled.reason, tp::kCxlUser);
  CHECK_EQ(c.msg.canceled.qty, 6u);                       // leaves at that moment
  CHECK_EQ(c.msg.canceled.order_ref, r);
  CHECK_EQ(c.msg.canceled.token, 0xC0FFEEu);             // the X's token
  CHECK_EQ(c.msg.canceled.user, 42);
  CHECK_EQ(c.msg.canceled.symbol, 3);
  CHECK_EQ(c.msg.canceled.ts, h.now);
  const auto& x = h.out.md[0].md_cancel;
  CHECK_EQ(x.order_ref, r); CHECK_EQ(x.canceled, 6u); CHECK_EQ(x.remaining, 0u); CHECK_EQ(x.side, tp::kSell);
  CHECK_EQ(x.symbol, 3); CHECK_EQ(x.ts, h.now);
  CHECK_EQ(h.out.md[1].md_top.flags, 0);
  h.X(3, r, 42);                                         // twice
  check_reject(h, 'R', 'X');
  CHECK_EQ(h.me.stats().cancels, 1u);
  CHECK_EQ(h.me.live(), 0u);
}

static void test_clear() {
  g_test = "CLEAR";
  H h;
  CHECK_EQ(h.me.epoch(), 1);
  h.O(tp::kSell, 1, 1500, 2, tp::kDay, 1, 11, T1); uint32_t a = h.ref();
  h.O(tp::kBuy, 1, 1400, 3, tp::kDay, 2, 12, T2);  uint32_t b = h.ref();
  h.O(tp::kBuy, 1, 1450, 4, tp::kDay, 3, 13, T3);  uint32_t c = h.ref();
  h.O(tp::kBuy, 1, 1450, 5, tp::kDay, 4, 14, T1);  uint32_t d = h.ref();
  h.O(tp::kBuy, 0, 1100, 6, tp::kDay, 5, 15, T2);  uint32_t e = h.ref();
  h.O(tp::kBuy, 1, 1600, 1, tp::kIoc);                     // a has 1 left; match id 1
  h.O(tp::kSell, 1, 1500, 1);                       uint32_t f = h.ref();
  CHECK_EQ(h.me.live(), 6u);
  h.clear();
  CHECK(h.out.new_epoch);
  CHECK_EQ(h.me.epoch(), 2);
  CHECK_EQ(h.oe_types(), std::string("CCCCCC"));
  CHECK_EQ(h.md_types(), std::string("XXXXXXQQ"));       // all cancels first, then one Q per symbol
  // symbol 0 first, then symbol 1: bids best first (c, d at 1450, then b), then asks (a, f at 1500)
  std::vector<uint32_t> refs;
  for (auto& o : h.out.oe) refs.push_back(o.msg.canceled.order_ref);
  CHECK(refs == (std::vector<uint32_t>{e, c, d, b, a, f}));
  const Tag tags[6] = {T2, T3, T1, T2, T1, T1};
  const uint32_t toks[6] = {15, 13, 14, 12, 11, 0};
  for (int i = 0; i < 6; i++) {
    CHECK_EQ(h.out.oe[i].dst, tags[i]);
    CHECK_EQ(h.out.oe[i].msg.canceled.reason, tp::kCxlKilled);
    CHECK_EQ(h.out.oe[i].msg.canceled.token, toks[i]);   // the order's own token
    CHECK_EQ(h.out.md[i].md_cancel.order_ref, refs[i]);
  }
  CHECK_EQ(h.out.oe[4].msg.canceled.qty, 1u);            // a had 1 left
  CHECK_EQ(h.out.md[6].md_top.flags, 0);
  CHECK_EQ(h.out.md[6].md_top.symbol, 0);
  CHECK_EQ(h.out.md[7].md_top.symbol, 1);
  CHECK_EQ(h.out.log.back().kind, tp::kLogState);
  CHECK_EQ(h.out.log.back().code, kEvClear);
  CHECK_EQ(h.out.log.back().aux, 6u);
  CHECK_EQ(h.me.live(), 0u);
  h.O(tp::kSell, 1, 1500, 2);                            // match ids restart at 1
  h.O(tp::kBuy, 1, 1500, 1, tp::kIoc);
  CHECK_EQ(h.out.oe[1].msg.executed.match_id, 1u);
  h.X(1, c);                                             // old refs are gone
  check_reject(h, 'R', 'X');
  h.clear(); h.clear();                                  // CLEAR of an empty book: no OE/MD, still a new epoch
  CHECK(h.out.oe.empty() && h.out.md.empty() && h.out.new_epoch);
  CHECK_EQ(h.me.epoch(), 4);
  for (int i = 0; i < 252; i++) h.clear();
  CHECK_EQ(h.me.epoch(), 1);                             // 255 -> 1
}

static void test_book_full() {
  g_test = "book full";
  H h(3);
  h.O(tp::kBuy, 0, 1100, 1);
  h.O(tp::kBuy, 1, 1100, 1);
  h.O(tp::kSell, 2, 1200, 2); uint32_t s = h.ref();      // full now (the slots are shared by all symbols)
  auto full_events = [&] { int n = 0; for (auto& r : h.out.log) n += r.kind == tp::kLogState && r.code == kEvBookFull; return n; };
  CHECK_EQ(full_events(), 0);                            // full is only logged at the first 'F'
  h.O(tp::kBuy, 3, 1100, 1);                             check_reject(h, 'F', 'O');
  CHECK_EQ(full_events(), 1);
  CHECK_EQ(h.out.log.back().code, kEvBookFull);
  CHECK_EQ(h.out.log.back().peer_port, 3);               // symbol of the rejected order
  CHECK_EQ(h.out.log.back().aux, 3u);                    // capacity
  CHECK_EQ(h.out.log.back().msg[0], 'O');                // the input message
  h.O(tp::kBuy, 2, 1200, 1);                             check_reject(h, 'F', 'O');  // would fill: still 'F'
  CHECK_EQ(full_events(), 0);                            // not again until a slot is free
  h.O(tp::kBuy, 2, 1200, 1, tp::kIoc);                   check_reject(h, 'F', 'O');  // IOC needs a slot too
  h.O(tp::kBuy, 2, 1200, 0, tp::kIoc);                   check_reject(h, 'Q', 'O');  // Q before F
  h.me.set_halt(3, true, h.now, h.out);
  h.O(tp::kBuy, 3, 1100, 1);                             check_reject(h, 'H', 'O');  // H before F
  h.me.set_halt(3, false, h.now, h.out);
  h.O(tp::kBuy, 3, 1, 1);                                check_reject(h, 'P', 'O');  // P before F
  h.X(2, s);                                             // one slot free
  h.O(tp::kBuy, 3, 1100, 1);                             CHECK_EQ(h.oe_types(), std::string("A"));
  h.O(tp::kBuy, 3, 1100, 1);                             check_reject(h, 'F', 'O');
  CHECK_EQ(full_events(), 1);                            // first 'F' since a slot was last free
}

static void test_ctrl() {
  g_test = "CTRL";
  H h;
  tp::Msg c{};
  auto ctrl = [&](uint8_t type, uint16_t sym = 0, uint8_t b1 = 0, uint32_t base = 0, uint8_t lane = 2) -> Output& {
    std::memset(c.raw, 0, 32);
    c.raw[0] = type; c.raw[1] = b1;
    std::memcpy(c.raw + 4, &sym, 2);
    std::memcpy(c.raw + 12, &base, 4);
    h.me.process_ctrl(c, lane, ++h.now, h.out);
    h.feed();
    return h.out;
  };
  auto rec = [&]() -> const tp::LogRecord& { return h.out.log.at(0); };
  ctrl(kCtrlHalt, 1, 1);
  CHECK(h.me.halted(1)); CHECK_EQ(h.out.log.size(), 1u);
  CHECK_EQ(rec().kind, tp::kLogState); CHECK_EQ(rec().code, kEvHalt); CHECK_EQ(rec().peer_ip, 1u);
  CHECK_EQ(rec().peer_port, 1); CHECK_EQ(rec().aux, 0u); CHECK_EQ(rec().port, 2); CHECK_EQ(rec().ts, h.now);
  CHECK(std::memcmp(rec().msg, c.raw, 32) == 0); CHECK_EQ(rec().component, tp::kCompExchange);
  ctrl(kCtrlHalt, 1, 0);
  CHECK(!h.me.halted(1)); CHECK_EQ(rec().peer_ip, 0u);
  for (uint8_t b : {0x02, 0x80, 0xFF}) {                   // any nonzero halt byte means halted (protocol.md)
    ctrl(kCtrlHalt, 1, b);
    CHECK(h.me.halted(1)); CHECK_EQ(rec().peer_ip, 1u);
  }
  ctrl(kCtrlHalt, 1, 0);
  CHECK(!h.me.halted(1)); CHECK_EQ(rec().peer_ip, 0u);
  ctrl(kCtrlHalt, 4, 1);                                   // symbol >= NSYM
  CHECK_EQ(rec().kind, tp::kLogError); CHECK_EQ(rec().code, kEvBadCtrl); CHECK_EQ(rec().peer_ip, uint32_t('H'));
  CHECK_EQ(rec().peer_port, 4);
  ctrl('Z', 3);                                            // unknown CTRL type
  CHECK_EQ(rec().kind, tp::kLogError); CHECK_EQ(rec().code, kEvBadCtrl); CHECK_EQ(rec().peer_ip, uint32_t('Z'));
  CHECK(h.out.oe.empty() && h.out.md.empty());
  ctrl(kCtrlBand, 2, 0, 3000);
  CHECK_EQ(h.me.band_base(2), 3000u);
  CHECK_EQ(rec().kind, tp::kLogState); CHECK_EQ(rec().code, kEvBand); CHECK_EQ(rec().peer_ip, 3000u);
  CHECK_EQ(rec().peer_port, 2);
  // the method wrappers take the same path: symbol >= NSYM never indexes a book
  CHECK(!h.me.set_band(tp::kNumSymbols, 3000, h.now, h.out));
  CHECK_EQ(h.out.log.size(), 1u); CHECK_EQ(h.out.log[0].kind, tp::kLogError); CHECK_EQ(h.out.log[0].code, kEvBandIgnored);
  CHECK_EQ(h.out.log[0].peer_port, tp::kNumSymbols);
  h.me.set_halt(0xFFFF, true, h.now, h.out);
  CHECK_EQ(h.out.log.size(), 1u); CHECK_EQ(h.out.log[0].kind, tp::kLogError); CHECK_EQ(h.out.log[0].code, kEvBadCtrl);
  CHECK_EQ(h.out.log[0].peer_port, 0xFFFF);
  for (uint16_t s = 0; s < tp::kNumSymbols; s++) CHECK(!h.me.halted(s) || s == 1);
  ctrl(kCtrlBand, 7, 0, 3000);                             // symbol >= NSYM: ignored
  CHECK_EQ(rec().kind, tp::kLogError); CHECK_EQ(rec().code, kEvBandIgnored); CHECK_EQ(rec().peer_port, 7);
  h.O(tp::kSell, 2, 3100, 4);
  ctrl(kCtrlBand, 2, 0, 5000);                             // orders resting: ignored
  CHECK_EQ(rec().code, kEvBandIgnored); CHECK_EQ(rec().peer_ip, 5000u); CHECK_EQ(h.me.band_base(2), 3000u);
  ctrl(kCtrlSnapshot);
  CHECK(h.out.snapshot); CHECK(h.out.log.empty()); CHECK(h.out.oe.empty());
  CHECK_EQ(h.md_types(), std::string("QQQQ"));
  for (uint16_t s = 0; s < tp::kNumSymbols; s++) CHECK_EQ(h.out.md[s].md_top.symbol, s);
  CHECK_EQ(h.out.md[2].md_top.flags, tp::kTopAskValid);
  CHECK_EQ(h.out.md[2].md_top.ask_px, 3100u); CHECK_EQ(h.out.md[2].md_top.ask_qty, 4u);
  CHECK_EQ(h.out.md[0].md_top.flags, 0); CHECK_EQ(h.out.md[0].md_top.ts, h.now);
  ctrl(kCtrlHalt, 3, 1);
  ctrl(kCtrlClear);
  CHECK(h.out.new_epoch); CHECK(!h.out.snapshot);
  CHECK_EQ(h.me.band_base(2), 3000u);                      // CLEAR leaves band bases and halt states alone
  CHECK(h.me.halted(3));
  CHECK_EQ(h.md_types(), std::string("XQ"));
  CHECK_EQ(h.out.log.back().kind, tp::kLogState); CHECK_EQ(h.out.log.back().code, kEvClear);
  CHECK_EQ(h.out.log.back().peer_ip, 1u); CHECK_EQ(h.out.log.back().aux, 1u); CHECK_EQ(h.out.log.back().port, 2);
  CHECK_EQ(h.out.log.back().msg[0], 'K');
  ctrl(kCtrlHalt, 3, 0);
  // LogOptions off: only the engine's state / error events, as the HLS core's log_out
  h.me.log_opts.copies = false;
  h.me.log_opts.decisions = false;
  h.O(tp::kSell, 0, 1100, 5);
  h.O(tp::kBuy, 0, 1100, 9, tp::kIoc);
  h.O(tp::kBuy, 0, 1100, 0);
  CHECK(h.out.log.empty());
  CHECK_EQ(h.oe_types(), std::string("J"));
  ctrl(kCtrlHalt, 0, 1);
  CHECK_EQ(h.out.log.size(), 1u);
}

static void test_logging() {
  g_test = "logging";
  H h;
  h.O(tp::kSell, 0, 1100, 5, tp::kDay, 1, 0, T2);
  h.O(tp::kBuy, 0, 1100, 2, tp::kIoc, 2, 0, T1);
  // every OE in, OE out and MD out is copied, in order, with the input's ts
  size_t oe_in = 0, oe_out = 0, md_out = 0, dec = 0, io = 0, im = 0;
  for (auto& r : h.out.log) {
    CHECK_EQ(r.ts, h.now);
    CHECK_EQ(r.component, tp::kCompExchange);
    CHECK_EQ(r.log_seq, 0u);
    CHECK_EQ(r.dgram_id, 0);
    if (r.kind == tp::kLogOeOut) CHECK(std::memcmp(r.msg, h.out.oe[io++].msg.raw, 32) == 0);
    if (r.kind == tp::kLogMdOut) CHECK(std::memcmp(r.msg, h.out.md[im++].raw, 32) == 0);
    oe_in += r.kind == tp::kLogOeIn; oe_out += r.kind == tp::kLogOeOut; md_out += r.kind == tp::kLogMdOut;
    dec += r.kind == tp::kLogDecision;
  }
  CHECK_EQ(oe_in, 1u); CHECK_EQ(oe_out, h.out.oe.size()); CHECK_EQ(md_out, h.out.md.size());
  CHECK_EQ(dec, 2u);  // accept + match
  CHECK_EQ(h.out.log[0].kind, tp::kLogOeIn);
  CHECK_EQ(h.out.log[0].peer_ip, 0x0A1E0002u);
  CHECK_EQ(h.out.log[0].peer_port, 9001);
  CHECK_EQ(h.out.log[0].port, 2);
  CHECK_EQ(h.out.log[0].msg[0], 'O');
  for (auto& r : h.out.log)  // the resting side's 'E' copy names the resting session
    if (r.kind == tp::kLogOeOut && r.msg[0] == 'E' && r.msg[2] == 'A') CHECK_EQ(r.peer_port, 9002);
  h.O(tp::kBuy, 0, 1100, 0);  // a reject is logged as a decision with the reason in aux
  CHECK_EQ(h.out.log[1].kind, tp::kLogDecision);
  CHECK_EQ(h.out.log[1].code, kEvReject);
  CHECK_EQ(h.out.log[1].aux, uint32_t('Q'));
}

int main() {
  test_rejects();
  test_refs_and_slots();
  test_band_edges();
  test_rest_and_q();
  test_saturation();
  test_partial_fills();
  test_time_priority();
  test_ioc();
  test_cancel();
  test_clear();
  test_book_full();
  test_ctrl();
  test_logging();
  std::printf("%s: %d checks, %d failed\n", g_fails ? "FAIL" : "PASS", g_checks, g_fails);
  return g_fails ? 1 : 0;
}
