// match_engine.cpp - see match_engine.h. Rules: doc/protocol.md "Matching rules", "Validation order",
// "Order refs, slots and match ids", "CLEAR".
#include "match_engine.h"

#include <cstring>

namespace tx {

namespace {
template <class T>
tp::Msg as_msg(const T& m) {
  static_assert(sizeof(T) == 32, "message size");
  tp::Msg r;
  std::memcpy(r.raw, &m, 32);
  return r;
}
template <class T>
T zero() {
  T t;
  std::memset(&t, 0, sizeof t);
  return t;
}
uint32_t sat32(uint64_t v) { return v > 0xFFFFFFFFull ? 0xFFFFFFFFu : uint32_t(v); }
}  // namespace

MatchEngine::MatchEngine(uint32_t capacity, uint32_t band_base)
    : cap_(capacity > uint32_t(tp::kOrderSlots) ? uint32_t(tp::kOrderSlots) : capacity), slots_(cap_) {
  for (auto& s : sym_) s.base = band_base;
}

void MatchEngine::engines(uint32_t n, uint32_t e) {
  n_eng_ = n;
  eng_ = e;
  const uint32_t c = uint32_t(tp::kOrderSlots) / n;
  if (cap_ > c) cap_ = c;
  slots_.assign(cap_, Slot{});
}

// Slot allocation (bit-exact): LIFO of released slots, else the next never-used slot. The generation goes +1 on
// every allocation, wrapping kGenMax -> 1, and survives CLEAR.
int32_t MatchEngine::alloc() {
  int32_t s;
  if (!free_.empty()) { s = free_.back(); free_.pop_back(); }
  else s = int32_t(hwm_++);
  Slot& o = slots_[s];
  o.gen = o.gen >= tp::kGenMax ? 1 : o.gen + 1;
  o.ref = tp::make_ref(o.gen, gslot(s));
  o.live = false;
  return s;
}

void MatchEngine::release(int32_t s) {
  full_logged_ = false;  // a slot is free again: the next 'F' logs a book-full event
  if (slots_[s].live) live_--;
  slots_[s].live = false;
  free_.push_back(s);
}

void MatchEngine::link(Side& sd, int lvl, int32_t s) {
  Level& L = sd.lv[lvl];
  slots_[s].prev = L.tail;
  slots_[s].next = kNil;
  if (L.tail == kNil) L.head = s; else slots_[L.tail].next = s;
  L.tail = s;
  L.total += slots_[s].qty;
  sd.count++;
  slots_[s].live = true;
  live_++;
  bool is_bid = slots_[s].side == tp::kBuy;
  if (sd.best < 0 || (is_bid ? lvl > sd.best : lvl < sd.best)) sd.best = lvl;
}

int MatchEngine::scan_best(const Side& sd, bool is_bid, int from) {
  if (is_bid) {
    for (int i = from; i >= 0; i--) if (sd.lv[i].head != kNil) return i;
  } else {
    for (int i = from; i < kLevels; i++) if (sd.lv[i].head != kNil) return i;
  }
  return -1;
}

// Takes slot s out of its level (the caller releases it). Filled qty must already be subtracted from both the
// slot and L.total; the slot's remaining qty is subtracted here.
void MatchEngine::unlink(Side& sd, int lvl, int32_t s, bool is_bid) {
  Level& L = sd.lv[lvl];
  Slot& o = slots_[s];
  if (o.prev == kNil) L.head = o.next; else slots_[o.prev].next = o.next;
  if (o.next == kNil) L.tail = o.prev; else slots_[o.next].prev = o.prev;
  L.total -= o.qty;
  sd.count--;
  if (L.head == kNil && lvl == sd.best) sd.best = scan_best(sd, is_bid, is_bid ? lvl - 1 : lvl + 1);
}

tp::MdTop MatchEngine::top(uint16_t sym, uint64_t ts) const {
  auto q = zero<tp::MdTop>();
  q.type = tp::kMdTop;
  q.symbol = sym;
  q.ts = ts;
  const Sym& S = sym_[sym];
  if (S.bid.best >= 0) {
    q.flags |= tp::kTopBidValid;
    q.bid_px = S.base + uint32_t(S.bid.best);
    q.bid_qty = sat32(S.bid.lv[S.bid.best].total);
  }
  if (S.ask.best >= 0) {
    q.flags |= tp::kTopAskValid;
    q.ask_px = S.base + uint32_t(S.ask.best);
    q.ask_qty = sat32(S.ask.lv[S.ask.best].total);
  }
  return q;
}

static bool same_top(const tp::MdTop& a, const tp::MdTop& b) {
  return a.flags == b.flags && a.bid_px == b.bid_px && a.bid_qty == b.bid_qty && a.ask_px == b.ask_px &&
         a.ask_qty == b.ask_qty;
}

void MatchEngine::log_event(uint8_t kind, uint16_t code, uint64_t now, uint32_t w20, uint32_t aux, const void* msg,
                            Output& out, uint16_t w24) {
  auto r = zero<tp::LogRecord>();
  r.ts = now;
  r.component = tp::kCompExchange;
  r.kind = kind;
  r.port = lane_;
  r.code = code;
  r.peer_ip = w20;
  r.peer_port = w24;
  r.aux = aux;
  if (msg) std::memcpy(r.msg, msg, 32);
  out.log.push_back(r);
}

void MatchEngine::emit_oe(Tag dst, const tp::Msg& m, uint64_t now, Output& out) {
  out.oe.push_back({dst, m});
  if (!log_opts.copies) return;
  auto r = zero<tp::LogRecord>();
  r.ts = now;
  r.component = tp::kCompExchange;
  r.kind = tp::kLogOeOut;
  r.port = tag_lane(dst);
  r.peer_ip = tag_ip(dst);
  r.peer_port = tag_port(dst);
  std::memcpy(r.msg, m.raw, 32);
  out.log.push_back(r);
}

void MatchEngine::emit_md(const tp::Msg& m, uint64_t now, Output& out) {
  out.md.push_back(m);
  if (log_opts.copies) log_event(tp::kLogMdOut, 0, now, 0, 0, m.raw, out);
}

void MatchEngine::reject(const tp::Msg& in, uint8_t reason, Tag tag, uint64_t now, Output& out) {
  auto j = zero<tp::Rejected>();
  j.type = tp::kRejected;
  j.reason = reason;
  j.rej_type = in.type;
  std::memcpy(&j.symbol, in.raw + 4, 2);  // symbol, user, token sit at offsets 4, 6, 8 in every OE message
  std::memcpy(&j.user, in.raw + 6, 2);
  std::memcpy(&j.token, in.raw + 8, 4);
  j.ts = now;
  st_.rejects++;
  decision(kEvReject, now, 0, reason, in.raw, out);
  emit_oe(tag, as_msg(j), now, out);
}

void MatchEngine::process(const tp::Msg& in, Tag tag, uint64_t now, Output& out) {
  out.clear();
  lane_ = tag_lane(tag);
  if (log_opts.copies) {
  auto r = zero<tp::LogRecord>();
  r.ts = now;
  r.component = tp::kCompExchange;
  r.kind = tp::kLogOeIn;
  r.port = tag_lane(tag);
  r.peer_ip = tag_ip(tag);
  r.peer_port = tag_port(tag);
  std::memcpy(r.msg, in.raw, 32);
  out.log.push_back(r);
  }
  if (in.type == tp::kEnter) enter(in.enter, tag, now, out);
  else if (in.type == tp::kCancel) cancel(in.cancel, tag, now, out);
  else reject(in, tp::kRejType, tag, now, out);
}

void MatchEngine::enter(const tp::Enter& o, Tag tag, uint64_t now, Output& out) {
  const tp::Msg in = as_msg(o);
  // Validation order (bit-exact): S, D, Q, H, P, F ('T' is decided in process())
  if (!owns(o.symbol)) return reject(in, tp::kRejSymbol, tag, now, out);
  if ((o.side != tp::kBuy && o.side != tp::kSell) || o.tif > tp::kIoc) return reject(in, tp::kRejSideTif, tag, now, out);
  if (o.qty == 0 || o.qty > tp::kMaxQty) return reject(in, tp::kRejQty, tag, now, out);
  Sym& S = sym_[o.symbol];
  if (S.halted) return reject(in, tp::kRejHalted, tag, now, out);
  if (o.price < S.base || o.price - S.base >= tp::kBandTicks) return reject(in, tp::kRejPrice, tag, now, out);
  if (!slot_free()) {  // IOC included: the slot is taken at arrival
    reject(in, tp::kRejFull, tag, now, out);
    if (!full_logged_) {
      full_logged_ = true;
      log_event(tp::kLogState, kEvBookFull, now, 0, cap_, in.raw, out, o.symbol);
    }
    return;
  }

  const int32_t s = alloc();
  Slot& ns = slots_[s];
  ns.price = o.price;
  ns.qty = o.qty;
  ns.token = o.token;
  ns.sym = o.symbol;
  ns.user = o.user;
  ns.side = o.side;
  ns.tag = tag;
  const uint32_t ref = ns.ref;
  st_.orders++;
  decision(kEvAccept, now, ref, gslot(s), in.raw, out);
  auto a = zero<tp::Accepted>();
  a.type = tp::kAccepted;
  a.side = o.side;
  a.tif = o.tif;
  a.symbol = o.symbol;
  a.user = o.user;
  a.token = o.token;
  a.price = o.price;
  a.qty = o.qty;
  a.order_ref = ref;
  a.ts = now;
  emit_oe(tag, as_msg(a), now, out);

  const tp::MdTop before = top(o.symbol, now);
  const bool buy = o.side == tp::kBuy;
  Side& opp = buy ? S.ask : S.bid;
  const int lim = int(o.price - S.base);
  uint32_t leaves = o.qty;
  while (leaves && opp.best >= 0 && (buy ? opp.best <= lim : opp.best >= lim)) {
    const int lvl = opp.best;
    Level& L = opp.lv[lvl];
    const int32_t rsi = L.head;
    Slot& rs = slots_[rsi];
    const uint32_t fill = leaves < rs.qty ? leaves : rs.qty;
    const uint32_t mid = mid_of(next_match_++);
    rs.qty -= fill;
    L.total -= fill;
    leaves -= fill;
    st_.fills++;
    // Per fill (bit-exact): the resting order's 'E' first, then the aggressor's
    auto er = zero<tp::Executed>();
    er.type = tp::kExecuted;
    er.side = rs.side;
    er.liquidity = tp::kLiqAdded;
    er.symbol = o.symbol;
    er.user = rs.user;
    er.token = rs.token;
    er.price = rs.price;
    er.qty = fill;
    er.order_ref = rs.ref;
    er.match_id = mid;
    er.leaves = rs.qty;
    auto ea = er;
    ea.side = o.side;
    ea.liquidity = tp::kLiqRemoved;
    ea.user = o.user;
    ea.token = o.token;
    ea.order_ref = ref;
    ea.leaves = leaves;
    auto me = zero<tp::MdExec>();
    me.type = tp::kMdExec;
    me.side = rs.side;
    me.symbol = o.symbol;
    me.order_ref = rs.ref;
    me.price = rs.price;
    me.qty = fill;
    me.match_id = mid;
    me.ts = now;
    decision(kEvMatch, now, ref, mid, &me, out);
    emit_oe(rs.tag, as_msg(er), now, out);
    emit_oe(tag, as_msg(ea), now, out);
    emit_md(as_msg(me), now, out);
    // protocol.md "Order refs, slots and match ids": a resting order emptied by a fill releases its slot right
    // away (in matching order); the aggressor's slot is released after matching.
    if (rs.qty == 0) {
      unlink(opp, lvl, rsi, !buy);
      release(rsi);
    }
  }
  if (leaves && o.tif == tp::kDay) {
    slots_[s].qty = leaves;
    link(buy ? S.bid : S.ask, lim, s);
    auto ma = zero<tp::MdAdd>();
    ma.type = tp::kMdAdd;
    ma.side = o.side;
    ma.symbol = o.symbol;
    ma.order_ref = ref;
    ma.price = o.price;
    ma.qty = leaves;
    ma.ts = now;
    decision(kEvRest, now, ref, gslot(s), &ma, out);
    emit_md(as_msg(ma), now, out);
  } else {
    if (leaves) {  // IOC remainder
      auto c = zero<tp::Canceled>();
      c.type = tp::kCanceled;
      c.reason = tp::kCxlIoc;
      c.symbol = o.symbol;
      c.user = o.user;
      c.token = o.token;
      c.qty = leaves;
      c.order_ref = ref;
      c.ts = now;
      st_.cancels++;
      decision(kEvIocCancel, now, ref, leaves, in.raw, out);
      emit_oe(tag, as_msg(c), now, out);
    }
    release(s);
  }
  const tp::MdTop after = top(o.symbol, now);
  if (!same_top(before, after)) emit_md(as_msg(after), now, out);
}

void MatchEngine::cancel(const tp::Cancel& x, Tag tag, uint64_t now, Output& out) {
  const tp::Msg in = as_msg(x);
  // Validation order (bit-exact): S, R (not live, or another symbol), W
  if (!owns(x.symbol)) return reject(in, tp::kRejSymbol, tag, now, out);
  const uint32_t gs = tp::ref_slot(x.order_ref);
  const uint32_t si = gs / n_eng_;  // another engine's ref (gs % n != e) is not live here: 'R'
  if (gs % n_eng_ != eng_ || si >= cap_ || !slots_[si].live || slots_[si].ref != x.order_ref || slots_[si].sym != x.symbol)
    return reject(in, tp::kRejUnknownRef, tag, now, out);
  Slot& o = slots_[si];
  if (o.user != x.user) return reject(in, tp::kRejNotOwner, tag, now, out);

  const tp::MdTop before = top(x.symbol, now);
  auto c = zero<tp::Canceled>();
  c.type = tp::kCanceled;
  c.reason = tp::kCxlUser;
  c.symbol = x.symbol;
  c.user = x.user;
  c.token = x.token;  // 'U': the X's token
  c.qty = o.qty;
  c.order_ref = o.ref;
  c.ts = now;
  auto mx = zero<tp::MdCancel>();
  mx.type = tp::kMdCancel;
  mx.side = o.side;
  mx.symbol = x.symbol;
  mx.order_ref = o.ref;
  mx.canceled = o.qty;
  mx.remaining = 0;
  mx.ts = now;
  st_.cancels++;
  decision(kEvUserCancel, now, o.ref, o.qty, in.raw, out);
  emit_oe(tag, as_msg(c), now, out);  // to the session that sent the X
  emit_md(as_msg(mx), now, out);
  Sym& S = sym_[x.symbol];
  const bool bid = o.side == tp::kBuy;
  unlink(bid ? S.bid : S.ask, int(o.price - S.base), int32_t(si), bid);
  release(int32_t(si));
  const tp::MdTop after = top(x.symbol, now);
  if (!same_top(before, after)) emit_md(as_msg(after), now, out);
}

void MatchEngine::do_clear(const tp::Msg& in, uint64_t now, Output& out) {
  const uint32_t n = live_;
  // Old epoch: symbols ascending, bids then asks, best price first, oldest first.
  bool had[tp::kNumSymbols] = {};
  for (uint16_t sym = 0; sym < tp::kNumSymbols; sym++) {
    if (!owns(sym)) continue;
    Sym& S = sym_[sym];
    had[sym] = S.bid.count || S.ask.count;
    for (int side = 0; side < 2; side++) {
      const bool bid = side == 0;
      Side& sd = bid ? S.bid : S.ask;
      while (sd.best >= 0) {
        const int lvl = sd.best;
        const int32_t s = sd.lv[lvl].head;
        Slot& o = slots_[s];
        auto c = zero<tp::Canceled>();
        c.type = tp::kCanceled;
        c.reason = tp::kCxlKilled;
        c.symbol = sym;
        c.user = o.user;
        c.token = o.token;
        c.qty = o.qty;
        c.order_ref = o.ref;
        c.ts = now;
        auto mx = zero<tp::MdCancel>();
        mx.type = tp::kMdCancel;
        mx.side = o.side;
        mx.symbol = sym;
        mx.order_ref = o.ref;
        mx.canceled = o.qty;
        mx.ts = now;
        st_.cancels++;
        emit_oe(o.tag, as_msg(c), now, out);
        emit_md(as_msg(mx), now, out);
        unlink(sd, lvl, s, bid);
        release(s);
      }
    }
  }
  // then one 'Q' per symbol that had orders, after all the cancels (protocol.md "CLEAR")
  for (uint16_t sym = 0; sym < tp::kNumSymbols; sym++)
    if (had[sym]) emit_md(as_msg(top(sym, now)), now, out);
  // New epoch: match id, free list and high-water mark restart; slot generations do not.
  epoch_ = epoch_ >= 255 ? 1 : epoch_ + 1;
  next_match_ = 1;
  free_.clear();
  hwm_ = 0;
  full_logged_ = false;
  out.new_epoch = true;
  log_event(tp::kLogState, kEvClear, now, next_match_, n, in.raw, out);
}


// CTRL messages (HLS core encoding): 'K' CLEAR; 'B' band base (symbol u16 @4, base u32 @12); 'H' halt (symbol
// u16 @4, byte 1 = 1 halt / 0 resume); 'S' snapshot (one 'Q' per symbol). Anything else: log 0x30/2.
void MatchEngine::process_ctrl(const tp::Msg& in, uint8_t lane, uint64_t now, Output& out) {
  out.clear();
  lane_ = lane;
  uint16_t sym;
  uint32_t base;
  std::memcpy(&sym, in.raw + 4, 2);
  std::memcpy(&base, in.raw + 12, 4);
  switch (in.type) {
    case kCtrlClear: do_clear(in, now, out); break;
    case kCtrlBand: {
      // Applied only while both books of the symbol are empty and base + 4095 <= 2^32-1; otherwise ignored
      // and logged (kind 0x30).
      if (!owns(sym) || sym_[sym].bid.count || sym_[sym].ask.count ||
          base > 0xFFFFFFFFu - (tp::kBandTicks - 1)) {
        log_event(tp::kLogError, kEvBandIgnored, now, base, 0, in.raw, out, sym);
      } else {
        sym_[sym].base = base;
        log_event(tp::kLogState, kEvBand, now, base, 0, in.raw, out, sym);
      }
      break;
    }
    case kCtrlHalt:
      if (sym >= tp::kNumSymbols) { log_event(tp::kLogError, kEvBadCtrl, now, in.type, 0, in.raw, out, sym); break; }
      sym_[sym].halted = in.raw[1] != 0;
      log_event(tp::kLogState, kEvHalt, now, sym_[sym].halted, 0, in.raw, out, sym);
      break;
    case kCtrlSnapshot:
      for (uint16_t s = 0; s < tp::kNumSymbols; s++) {  // not logged by the engine: the logger copies MD
        if (!owns(s)) continue;
        tp::MdTop q = top(s, now);
        tp::Msg m;
        std::memcpy(m.raw, &q, 32);
        out.md.push_back(m);
      }
      out.snapshot = true;
      break;
    default: log_event(tp::kLogError, kEvBadCtrl, now, in.type, 0, in.raw, out, sym);
  }
}

static tp::Msg ctrl_msg(uint8_t type, uint16_t sym = 0, uint8_t b1 = 0, uint32_t base = 0) {
  tp::Msg m;
  std::memset(m.raw, 0, 32);
  m.raw[0] = type;
  m.raw[1] = b1;
  std::memcpy(m.raw + 4, &sym, 2);
  std::memcpy(m.raw + 12, &base, 4);
  return m;
}
void MatchEngine::clear(uint64_t now, Output& out, uint8_t lane) { process_ctrl(ctrl_msg(kCtrlClear), lane, now, out); }
bool MatchEngine::set_band(uint16_t sym, uint32_t base, uint64_t now, Output& out, uint8_t lane) {
  process_ctrl(ctrl_msg(kCtrlBand, sym, 0, base), lane, now, out);
  return out.log.size() == 1 && out.log[0].kind == tp::kLogState;
}
void MatchEngine::set_halt(uint16_t sym, bool halted, uint64_t now, Output& out, uint8_t lane) {
  process_ctrl(ctrl_msg(kCtrlHalt, sym, halted ? 1 : 0), lane, now, out);
}
void MatchEngine::snapshot(uint64_t now, Output& out, uint8_t lane) { process_ctrl(ctrl_msg(kCtrlSnapshot), lane, now, out); }

std::vector<MatchEngine::RestingOrder> MatchEngine::book(uint16_t sym) const {
  std::vector<RestingOrder> v;
  const Sym& S = sym_[sym];
  for (int side = 0; side < 2; side++) {
    const bool bid = side == 0;
    const Side& sd = bid ? S.bid : S.ask;
    if (sd.best < 0) continue;
    for (int l = sd.best; bid ? l >= 0 : l < kLevels; l += bid ? -1 : 1)
      for (int32_t s = sd.lv[l].head; s != kNil; s = slots_[s].next) {
        const Slot& o = slots_[s];
        v.push_back({o.ref, o.price, o.qty, o.token, o.user, o.side, o.tag});
      }
  }
  return v;
}

}  // namespace tx
