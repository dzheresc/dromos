// strategy.h - C++ reference model of the k7_trader fair-value strategy (architecture.md "k7_trader",
// protocol.md version 2). Golden model for the HLS strategy core, the core of trsim, and the offline checker
// for trader logs. Plain C++17 + STL, single-threaded, deterministic: the caller passes the time.
//
//   tr::Strategy st;
//   tr::Output out;
//   st.on_param(tr::kPFv, sym, 12060, now, out);     // parameter write (param_wr)
//   st.on_md(msg, {gap, epoch_change, snapshot}, now, out);  // one MD message (flags: first message of its datagram)
//   st.on_oe(msg, now, out);                          // one OE response to the trader's own orders
//   st.on_word(msg, flags16, now, out, rx_ts);        // the same, with the core's input flags (architecture.md)
// `out` is cleared, then filled with the orders to send (IOC 'O' messages) and the log records (component 2;
// log_seq, dgram_id, peer address and tick-to-trade aux are the transport's). The rules are architecture.md
// "k7_trader" (strategy core).
#pragma once
#include <cstdint>
#include <vector>
#include "../include/trading_proto.h"

namespace tr {

// Parameter ids (param_wr). Per-symbol ids take a symbol; global ids ignore it.
enum : uint8_t {
  kPFv = 1, kPEdge = 2, kPClip = 3, kPMaxPos = 4, kPEnable = 5,  // per symbol
  kPKill = 16, kPUser = 17, kPRate = 18, kPAckTimeout = 19,      // global (ack timeout: BAR0 E3C, us)
};

// Core input flags (architecture.md "k7_trader", core interface): [0] MD (else OE), [1] first in datagram,
// [2] last, [3] seq gap before this datagram, [4] epoch change, [5] snapshot, [15:8] epoch.
enum : uint16_t { kInMd = 1, kInFirst = 2, kInLast = 4, kInGap = 8, kInEpoch = 16, kInSnapshot = 32 };

// Input tag, the shell contract (k7_trader/README.md "Strategy core interface"): tag[127:0] =
// {rx_ts_cycles[63:0], peer_ip[31:0], peer_port[15:0], dgram_id[15:0]}, MSB first, so rx_ts is tag[127:64].
// hi = tag[127:64], lo = tag[63:0]. Adapters should decode the raw tag with this, not with their own offsets.
struct Tag128 {
  uint64_t hi = 0, lo = 0;
  uint64_t rx_ts() const { return hi; }
  uint32_t peer_ip() const { return uint32_t(lo >> 32); }
  uint16_t peer_port() const { return uint16_t(lo >> 16); }
  uint16_t dgram_id() const { return uint16_t(lo); }
  static Tag128 make(uint64_t rx_ts, uint32_t ip, uint16_t port, uint16_t dgram) {
    return {rx_ts, uint64_t(ip) << 32 | uint64_t(port) << 16 | dgram};
  }
};

struct MdFlags {
  bool gap = false;           // MD seq gap before this datagram: every top is unknown
  bool epoch_change = false;  // new exchange epoch: every top is unknown
  bool snapshot = false;      // SNAPSHOT datagram (its 'Q's refresh the tops like sequenced ones)
};

// Log codes (component 2; the core's codes are 1..0xFF, 0x0100+ are the shell's). Table: k7_trader/model/README.md
enum : uint16_t {
  // kind 0x10: per evaluation, but only written when it fires or when the reason differs from the last one logged
  // for that symbol (every evaluation is counted in Stats::decisions); peer_port = side << 8 | symbol (side 'B' / 'S'
  // / 0), peer_ip = fv, aux = order qty (fired) or 0, msg = the order (fired) or the top used (else 0)
  kDecFired = 1, kDecEdgeNotMet = 2, kDecPositionLimit = 3, kDecRateLimit = 4, kDecOutstanding = 5,
  kDecKill = 6, kDecDisabled = 7, kDecTopUnknown = 8,
  // kind 0x20 state change
  kStParam = 1,        // peer_ip = param id, peer_port = symbol, aux = value written (after clamping)
  kStTopsUnknown = 2,  // aux = 1 gap / 2 epoch change / 3 both
  kStPosition = 3,     // peer_ip = new position (two's complement), peer_port = symbol, aux = fill qty, msg = the 'E'
  kStOrderDone = 4,    // peer_ip = token, peer_port = symbol, aux = filled qty, msg = the final response
  // kind 0x30 error
  kErrUnmatched = 1,   // OE response for no outstanding order (symbol / token): peer_ip = token, peer_port = symbol
  kErrBadParam = 2,    // unknown param id or symbol >= NSYM: peer_ip = id, peer_port = symbol, aux = value
  kErrTimeout = 3,     // no final response within ack_timeout_us: peer_ip = token, peer_port = symbol, aux = filled
                       //   qty so far; the symbol is disabled until the next enable write
  kErrLate = 4,        // response to a timed-out order: peer_ip = token, peer_port = symbol, aux = fill qty (0 if not
                       //   an 'E'), msg = the response
  kErrUnmatchedFill = 5,  // an 'E' that matches no known order (it still moves the position): peer_ip = token,
                          //   peer_port = symbol, aux = fill qty, msg = the 'E'
};

struct LogOptions {
  bool copies = true;          // kinds 0x04 MD in, 0x01 OE in, 0x02 OE out (the FPGA logger taps these)
  bool all_decisions = false;  // test aid: write every 0x10 record (the spec dedups them, see evaluate())
};

struct Output {
  std::vector<tp::Msg> orders;
  std::vector<uint32_t> aux;  // per order: the tick-to-trade start (low 32 bits of the triggering input's rx ts;
                              // 0 for an order fired by a parameter write)
  std::vector<tp::LogRecord> log;
  void clear() { orders.clear(); aux.clear(); log.clear(); }
};

struct SymParams {
  uint32_t fv = 0, edge = 0, clip = 0, max_pos = 0;
  bool enable = false;
};

struct Stats {
  uint32_t orders = 0, fills = 0, filled_qty = 0, rejects = 0, gaps = 0, epochs = 0, unmatched = 0, timeouts = 0,
           late = 0, unmatched_fills = 0;
  uint32_t decisions[9] = {};  // every evaluation, by decision code (logged or not)
};

class Strategy {
 public:
  Strategy() = default;
  // test hook (TBs only): the next order token, to reach the 0xFFFFFFFF -> 1 wrap without 2^32 orders
  void test_set_next_token(uint32_t t) { next_token_ = t; }

  void on_md(const tp::Msg& m, MdFlags f, uint64_t now, Output& out, uint64_t rx_ts = ~0ull);
  void on_oe(const tp::Msg& m, uint64_t now, Output& out);
  void on_word(const tp::Msg& m, uint16_t flags, uint64_t now, Output& out, uint64_t rx_ts = ~0ull) {
    if (flags & kInMd) on_md(m, {(flags & kInGap) != 0, (flags & kInEpoch) != 0, (flags & kInSnapshot) != 0}, now, out, rx_ts);
    else on_oe(m, now, out);
  }
  // The core's input word as the shell delivers it: msg, the 128-bit contract tag, the 16-bit flags.
  void on_word_tag(const tp::Msg& m, const Tag128& tag, uint16_t flags, uint64_t now, Output& out) {
    on_word(m, flags, now, out, tag.rx_ts());
  }
  void on_param(uint8_t id, uint16_t sym, uint32_t value, uint64_t now, Output& out);

  LogOptions log_opts;

  // Inspection
  struct Outstanding {
    bool active = false;
    uint32_t token = 0, qty = 0, price = 0, fv = 0, filled = 0, ref = 0;
    uint8_t side = 0;
    uint64_t sent = 0;  // fire time
  };
  int64_t position(uint16_t s) const { return pos_[s]; }
  const Outstanding& outstanding(uint16_t s) const { return out_[s]; }
  bool top_known(uint16_t s) const { return known_[s]; }
  const tp::MdTop& top(uint16_t s) const { return top_[s]; }
  const SymParams& params(uint16_t s) const { return p_[s]; }
  bool kill() const { return kill_; }
  uint16_t user() const { return user_; }
  uint32_t rate() const { return rate_; }
  uint32_t ack_timeout_us() const { return ack_to_us_; }
  bool timed_out(uint16_t s) const { return tdis_[s]; }  // disabled by an order timeout until the next enable write
  int64_t edge_buy(uint16_t s) const { return edge_buy_[s]; }
  int64_t edge_sell(uint16_t s) const { return edge_sell_[s]; }
  const Stats& stats() const { return st_; }

 private:
  void evaluate(uint16_t s, uint64_t now, Output& out, uint32_t aux);
  void check_timeouts(uint64_t now, Output& out);
  void log(uint8_t kind, uint16_t code, uint64_t now, uint32_t w20, uint16_t w24, uint32_t aux, const void* msg,
           Output& out);
  void copy(uint8_t kind, const tp::Msg& m, uint64_t now, Output& out);
  void done(uint16_t s, const tp::Msg& m, uint64_t now, Output& out);
  void fill(uint16_t s, uint8_t side, uint32_t fv, const tp::Executed& e, uint64_t now, Output& out, const tp::Msg& m);

  SymParams p_[tp::kNumSymbols];
  bool kill_ = false;
  uint16_t user_ = 100;
  uint32_t rate_ = 1;  // orders per 1 ms window
  uint32_t ack_to_us_ = 1000;
  bool tdis_[tp::kNumSymbols] = {};
  uint16_t last_logged_[tp::kNumSymbols] = {};  // reason of the last 0x10 record written per symbol (0 = none)
  Outstanding late_[tp::kNumSymbols];  // the last timed-out order per symbol (its late responses still count)
  tp::MdTop top_[tp::kNumSymbols] = {};
  bool known_[tp::kNumSymbols] = {};
  int64_t pos_[tp::kNumSymbols] = {};
  int64_t edge_buy_[tp::kNumSymbols] = {}, edge_sell_[tp::kNumSymbols] = {};
  Outstanding out_[tp::kNumSymbols];
  uint64_t window_ = ~0ull;
  uint32_t in_window_ = 0;
  uint32_t next_token_ = 1;
  Stats st_;
};

}  // namespace tr
