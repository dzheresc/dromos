// match_engine.h - C++ reference model of the ku5p_exchange matching engine (protocol version 2, spec rev 3).
// Golden model for the HLS match_engine testbench, the core of exsim, and the offline FPGA-log checker.
// Plain C++17 + STL, single-threaded, deterministic: the caller passes the time with every call.
//
// Usage:
//   tx::MatchEngine me;                      // band base kDefaultBandBase for every symbol, 16384 slots
//   tx::Output out;
//   me.process(msg, tag, now_ns, out);       // one OE input message (client -> exchange)
//   me.process_ctrl(ctrl, lane, now_ns, out); // CTRL message from the register block: 'K' CLEAR, 'B' band,
//                                            // 'H' halt, 'S' snapshot (same encoding as the HLS core)
//   me.clear(now_ns, out); me.set_band(sym, base, now_ns, out); me.set_halt(sym, on, now_ns, out);
//                                            // wrappers that build the CTRL message
// `out` is cleared, then filled with the OE responses (each with its destination session tag), the MD messages
// in publishing order (no header or sequence numbers: the transport adds them) and the engine's log records
// (log_seq and dgram_id = 0: the logger fills them in). Every rule follows protocol.md; there are no
// open points left in the engine.
#pragma once
#include <cstdint>
#include <vector>
#include "../include/trading_proto.h"

namespace tx {

// Session tag: opaque to the engine; it is stored with each resting order and returned as the destination of
// that order's responses. exsim uses make_tag(lane, ip, port); the HLS core can pass its session index.
using Tag = uint64_t;
inline Tag make_tag(uint8_t lane, uint32_t ip, uint16_t port) {
  return (uint64_t(lane) << 48) | (uint64_t(ip) << 16) | port;
}
inline uint8_t tag_lane(Tag t) { return uint8_t(t >> 48); }
inline uint32_t tag_ip(Tag t) { return uint32_t(t >> 16); }
inline uint16_t tag_port(Tag t) { return uint16_t(t); }

struct OeOut {
  Tag dst;
  tp::Msg msg;
};

struct Output {
  std::vector<OeOut> oe;             // responses, in processing order
  std::vector<tp::Msg> md;           // market data, in publishing order
  std::vector<tp::LogRecord> log;    // log records, in order
  bool new_epoch = false;            // CLEAR: everything above is in the old epoch; then epoch +1, MD seq 1
  bool snapshot = false;             // 'S': md holds one 'Q' per symbol for a SNAPSHOT datagram
  void clear() { oe.clear(); md.clear(); log.clear(); new_epoch = false; snapshot = false; }
};

// CTRL message types (byte 0 of a CTRL container; not protocol message types). Same as the HLS core.
enum : uint8_t { kCtrlClear = 'K', kCtrlBand = 'B', kCtrlHalt = 'H', kCtrlSnapshot = 'S' };

// Exchange log event codes (model/README.md). The 0x20 / 0x30 engine events are the HLS core's table, field for
// field: component 1, port = the input's lane, msg = the input message (CTRL container or OE message).
enum : uint16_t {
  // kind 0x20 state change
  kEvClear = 1,       // peer_ip = 1 (next match id), aux = orders canceled
  kEvBand = 2,        // peer_ip = base, peer_port = symbol
  kEvHalt = 3,        // peer_ip = 1 halted / 0 resumed, peer_port = symbol
  kEvBookFull = 4,    // first 'F' since a slot was last free: peer_port = symbol, aux = capacity
  // kind 0x30 error (engine)
  kEvBandIgnored = 1, // orders resting, symbol >= NSYM, or band past 2^32-1: peer_ip = base, peer_port = symbol
  kEvBadCtrl = 2,     // unknown CTRL type, or halt for symbol >= NSYM: peer_ip = type, peer_port = symbol
  // shell codes (RTL front end / register block on the FPGA, exsim in software): 0x0100 and up
  kEvRegWrite = 0x0100,  // kind 0x20: register write, peer_ip = BAR0 offset, aux = value
  kEvMdEpoch = 0x0101,   // kind 0x20: MD epoch change seen by a receiver (not sent by the exchange)
  kEvBadMagic = 0x0110, kEvBadVersion = 0x0111, kEvBadLength = 0x0112, kEvBadCount = 0x0113,  // kind 0x30
  kEvUnknownPort = 0x0114, kEvSessionsFull = 0x0115, kEvInputFull = 0x0116, kEvSocket = 0x0117,
  kEvFault = 0x0130,  // kind 0x30: exsim fault injection (test scenarios), aux = 1 OE drop / 2 OE delay / 3 MD drop
  // kind 0x10 decision (model / exsim only; the HLS core leaves these to the logger tap): msg = the input
  kEvReject = 1,      // aux = reason char
  kEvAccept = 2,      // peer_ip = order ref, aux = slot
  kEvMatch = 3,       // peer_ip = aggressor ref, aux = match id, msg = the MD 'E'
  kEvRest = 4,        // peer_ip = order ref, aux = slot, msg = the MD 'A'
  kEvIocCancel = 5,   // peer_ip = order ref, aux = canceled qty
  kEvUserCancel = 6,  // peer_ip = order ref, aux = canceled qty
  // kind 0x05 datagram header
  kEvHdrIn = 1, kEvHdrOut = 2,
  // kind 0x40 stats
  kEvStats = 1,
};

// Which log records the engine itself writes. All on for exsim; an HLS comparison can keep only the state /
// error events (the core leaves message copies and decisions to the RTL logger tap).
struct LogOptions {
  bool copies = true;     // kinds 0x01 / 0x02 / 0x03
  bool decisions = true;  // kind 0x10
};

struct Stats {
  uint32_t orders = 0, fills = 0, cancels = 0, rejects = 0;
};

class MatchEngine {
 public:
  explicit MatchEngine(uint32_t capacity = tp::kOrderSlots, uint32_t band_base = tp::kDefaultBandBase);
  // Per-symbol engines (doc/symeng.md): this model is engine `e` of `n` (n = 1, 2 or 4; call before any input).
  // It owns the symbols s with s % n == e (others: 'S', and CLEAR / snapshot cover only its own), has
  // kOrderSlots / n slots (capped by `capacity`), puts the global slot local * n + e into the order ref, and
  // numbers its k-th fill of the epoch n * (k - 1) + 1 + e. n = 1: the single engine of protocol.md.
  void engines(uint32_t n, uint32_t e);
  bool owns(uint16_t sym) const { return sym < tp::kNumSymbols && sym % n_eng_ == eng_; }

  void process(const tp::Msg& in, Tag tag, uint64_t now, Output& out);
  void process_ctrl(const tp::Msg& ctrl, uint8_t lane, uint64_t now, Output& out);
  void clear(uint64_t now, Output& out, uint8_t lane = 0);
  bool set_band(uint16_t sym, uint32_t base, uint64_t now, Output& out, uint8_t lane = 0);  // false: ignored
  void set_halt(uint16_t sym, bool halted, uint64_t now, Output& out, uint8_t lane = 0);
  void snapshot(uint64_t now, Output& out, uint8_t lane = 0);
  LogOptions log_opts;

  // Inspection (tests, invariant checks, exsim)
  struct RestingOrder {
    uint32_t ref, price, qty, token;
    uint16_t user;
    uint8_t side;
    Tag tag;
  };
  // Every resting order of a symbol: bids best first, then asks best first, oldest first within a price.
  std::vector<RestingOrder> book(uint16_t sym) const;
  tp::MdTop top(uint16_t sym, uint64_t ts = 0) const;  // totals saturate at 2^32-1
  uint32_t live() const { return live_; }               // resting orders (= used slots between messages)
  uint32_t capacity() const { return cap_; }
  uint32_t band_base(uint16_t sym) const { return sym_[sym].base; }
  bool halted(uint16_t sym) const { return sym_[sym].halted; }
  uint8_t epoch() const { return epoch_; }
  uint32_t next_match() const { return next_match_; }
  const Stats& stats() const { return st_; }

 private:
  static constexpr int32_t kNil = -1;
  static constexpr int kLevels = int(tp::kBandTicks);
  struct Slot {
    uint32_t gen = 0;  // generation of the current / last allocation (0 = never allocated)
    bool live = false; // resting in a book
    uint32_t price, qty, token;
    uint16_t sym, user;
    uint8_t side;
    Tag tag;
    int32_t prev, next;  // FIFO within the price level
    uint32_t ref = 0;    // make_ref(gen, slot index) of the current allocation
  };
  struct Level {
    int32_t head = kNil, tail = kNil;
    uint64_t total = 0;
  };
  struct Side {
    std::vector<Level> lv = std::vector<Level>(kLevels);
    int best = -1;  // level index, -1 = empty
    uint32_t count = 0;
  };
  struct Sym {
    uint32_t base = 0;
    bool halted = false;
    Side bid, ask;
  };

  void enter(const tp::Enter& o, Tag tag, uint64_t now, Output& out);
  void cancel(const tp::Cancel& x, Tag tag, uint64_t now, Output& out);
  void reject(const tp::Msg& in, uint8_t reason, Tag tag, uint64_t now, Output& out);
  bool slot_free() const { return !free_.empty() || hwm_ < cap_; }
  int32_t alloc();
  void release(int32_t s);
  void link(Side& sd, int lvl, int32_t s);
  void unlink(Side& sd, int lvl, int32_t s, bool is_bid);  // updates best
  static int scan_best(const Side& sd, bool is_bid, int from);
  void emit_oe(Tag dst, const tp::Msg& m, uint64_t now, Output& out);
  void emit_md(const tp::Msg& m, uint64_t now, Output& out);
  void log_event(uint8_t kind, uint16_t code, uint64_t now, uint32_t w20, uint32_t aux, const void* msg,
                 Output& out, uint16_t w24 = 0);
  void decision(uint16_t code, uint64_t now, uint32_t w20, uint32_t aux, const void* msg, Output& out) {
    if (log_opts.decisions) log_event(tp::kLogDecision, code, now, w20, aux, msg, out);
  }
  void do_clear(const tp::Msg& in, uint64_t now, Output& out);

  uint32_t cap_;
  std::vector<Slot> slots_;
  std::vector<int32_t> free_;  // LIFO of released slots
  uint32_t hwm_ = 0;           // next never-used slot
  uint32_t live_ = 0;
  bool full_logged_ = false;  // a book-full event was logged and no slot has been released since
  uint8_t lane_ = 0;          // lane of the current input (log records)
  uint32_t next_match_ = 1;    // this engine's k (fills in the epoch + 1); the id is mid_of(k)
  uint32_t n_eng_ = 1, eng_ = 0;
  uint32_t mid_of(uint32_t k) const { return (k - 1) * n_eng_ + 1 + eng_; }
  uint32_t gslot(int32_t s) const { return uint32_t(s) * n_eng_ + eng_; }
  uint8_t epoch_ = 1;
  Sym sym_[tp::kNumSymbols];
  Stats st_;
};

}  // namespace tx
