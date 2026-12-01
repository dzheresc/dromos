// strategy.cpp - see strategy.h. Rule: architecture.md "k7_trader".
#include "strategy.h"

#include <cstring>

namespace tr {

namespace {
template <class T>
T zero() {
  T t;
  std::memset(&t, 0, sizeof t);
  return t;
}
}  // namespace

void Strategy::log(uint8_t kind, uint16_t code, uint64_t now, uint32_t w20, uint16_t w24, uint32_t aux,
                   const void* msg, Output& out) {
  auto r = zero<tp::LogRecord>();
  r.ts = now;
  r.component = tp::kCompTrader;
  r.kind = kind;
  r.code = code;
  r.peer_ip = w20;
  r.peer_port = w24;
  r.aux = aux;
  if (msg) std::memcpy(r.msg, msg, 32);
  out.log.push_back(r);
}

void Strategy::copy(uint8_t kind, const tp::Msg& m, uint64_t now, Output& out) {
  if (log_opts.copies) log(kind, 0, now, 0, 0, 0, m.raw, out);
}

// Order timeout (architecture.md): an outstanding order without a final response for more than ack_timeout_us
// is dropped, logged 0x30/3, and its symbol is disabled until the next enable write (the core cannot write the
// enable register, so it keeps a timed-out latch). Checked at the start of every input; ack_timeout_us = 0 means
// no timeout.
void Strategy::check_timeouts(uint64_t now, Output& out) {
  if (!ack_to_us_) return;
  for (uint16_t s = 0; s < tp::kNumSymbols; s++) {
    Outstanding& o = out_[s];
    if (!o.active || now - o.sent <= uint64_t(ack_to_us_) * 1000ull) continue;
    st_.timeouts++;
    log(tp::kLogError, kErrTimeout, now, o.token, s, o.filled, nullptr, out);
    late_[s] = o;
    o.active = false;
    tdis_[s] = true;
  }
}

void Strategy::on_md(const tp::Msg& m, MdFlags f, uint64_t now, Output& out, uint64_t rx_ts) {
  out.clear();
  copy(tp::kLogMdIn, m, now, out);
  check_timeouts(now, out);
  if (f.gap || f.epoch_change) {
    // every top becomes unknown, then this datagram's messages apply; position and outstanding orders are kept
    for (bool& k : known_) k = false;
    st_.gaps += f.gap;
    st_.epochs += f.epoch_change;
    log(tp::kLogState, kStTopsUnknown, now, 0, 0, (f.gap ? 1u : 0u) | (f.epoch_change ? 2u : 0u), nullptr, out);
  }
  if (m.type != tp::kMdTop || m.md_top.symbol >= tp::kNumSymbols) return;  // only 'Q' matters in v1
  const uint16_t s = m.md_top.symbol;
  top_[s] = m.md_top;
  known_[s] = true;
  evaluate(s, now, out, uint32_t(rx_ts == ~0ull ? now : rx_ts));
}

// One evaluation of symbol s against its last known top; one 0x10 record with the outcome.
// Check order (architecture.md, first failing wins): top unknown, kill, disabled (enable 0, clip 0, or timed out),
// order outstanding, edge not met, position limit, rate limit, then fired. Buy is considered before sell.
void Strategy::evaluate(uint16_t s, uint64_t now, Output& out, uint32_t aux) {
  const SymParams& p = p_[s];
  // dedup (architecture.md): the record is written when the order fires or the reason changed for this symbol
  auto decide = [&](uint16_t code, uint8_t side, uint32_t qty, const void* msg) {
    st_.decisions[code]++;
    if (code != kDecFired && code == last_logged_[s] && !log_opts.all_decisions) return;
    last_logged_[s] = code;
    log(tp::kLogDecision, code, now, p.fv, uint16_t(side << 8 | s), qty, msg, out);
  };
  if (!known_[s]) return decide(kDecTopUnknown, 0, 0, nullptr);
  const tp::MdTop& t = top_[s];
  if (kill_) return decide(kDecKill, 0, 0, &t);
  if (!p.enable || p.clip == 0 || tdis_[s]) return decide(kDecDisabled, 0, 0, &t);
  if (out_[s].active) return decide(kDecOutstanding, 0, 0, &t);
  const int64_t fv = p.fv, edge = p.edge;
  const bool buy = (t.flags & tp::kTopAskValid) && int64_t(t.ask_px) <= fv - edge;
  const bool sell = (t.flags & tp::kTopBidValid) && int64_t(t.bid_px) >= fv + edge;
  if (!buy && !sell) return decide(kDecEdgeNotMet, 0, 0, &t);
  const uint8_t side = buy ? tp::kBuy : tp::kSell;
  int64_t q = buy ? int64_t(t.ask_qty) : int64_t(t.bid_qty);
  if (int64_t(p.clip) < q) q = p.clip;
  const int64_t room = buy ? int64_t(p.max_pos) - pos_[s] : int64_t(p.max_pos) + pos_[s];
  if (room < q) q = room;
  if (q <= 0) return decide(kDecPositionLimit, side, 0, &t);
  // fixed 1 ms windows of the injected clock; at most rate_ orders per window; rate 0 blocks
  const uint64_t w = now / 1000000ull;
  if (w != window_) { window_ = w; in_window_ = 0; }
  if (in_window_ >= rate_) return decide(kDecRateLimit, side, uint32_t(q), &t);
  in_window_++;

  tp::Msg o;
  std::memset(o.raw, 0, 32);
  o.enter.type = tp::kEnter;
  o.enter.side = side;
  o.enter.tif = tp::kIoc;
  o.enter.symbol = s;
  o.enter.user = user_;
  o.enter.token = next_token_++;
  if (next_token_ == 0) next_token_ = 1;
  o.enter.price = buy ? t.ask_px : t.bid_px;
  o.enter.qty = uint32_t(q);
  Outstanding& os = out_[s];
  os = Outstanding{};
  os.active = true;
  os.token = o.enter.token;
  os.qty = o.enter.qty;
  os.price = o.enter.price;
  os.fv = p.fv;
  os.side = side;
  os.sent = now;
  st_.orders++;
  decide(kDecFired, side, uint32_t(q), o.raw);
  out.orders.push_back(o);
  out.aux.push_back(aux);
  copy(tp::kLogOeOut, o, now, out);
}

void Strategy::done(uint16_t s, const tp::Msg& m, uint64_t now, Output& out) {
  log(tp::kLogState, kStOrderDone, now, out_[s].token, s, out_[s].filled, m.raw, out);
  out_[s].active = false;
}

// Position comes from fills (architecture.md): every 'E' moves the position and the realised edge, whatever the order
// state. The edge uses the fv stored with the order the 'E' belongs to, or the current fv if it matches none.
void Strategy::fill(uint16_t s, uint8_t side, uint32_t fv, const tp::Executed& e, uint64_t now, Output& out,
                    const tp::Msg& m) {
  const int64_t q = e.qty;
  // Realised edge: s64 accumulators that wrap modulo 2^64 (architecture.md); the difference fv - px is exact in
  // s64, the product and the sum are done in u64 so a huge stray fill wraps instead of being signed overflow.
  auto acc = [](int64_t& a, int64_t d, int64_t qty) { a = int64_t(uint64_t(a) + uint64_t(d) * uint64_t(qty)); };
  if (side == tp::kBuy) { pos_[s] += q; acc(edge_buy_[s], int64_t(fv) - int64_t(e.price), q); }
  else { pos_[s] -= q; acc(edge_sell_[s], int64_t(e.price) - int64_t(fv), q); }
  st_.fills++;
  st_.filled_qty += e.qty;
  log(tp::kLogState, kStPosition, now, uint32_t(int32_t(pos_[s])), s, e.qty, m.raw, out);
}

void Strategy::on_oe(const tp::Msg& m, uint64_t now, Output& out) {
  out.clear();
  copy(tp::kLogOeIn, m, now, out);
  check_timeouts(now, out);  // first: a response that arrives after the deadline is late
  uint16_t s;
  uint32_t token;
  std::memcpy(&s, m.raw + 4, 2);  // symbol and token sit at offsets 4 and 8 in every OE response
  std::memcpy(&token, m.raw + 8, 4);
  if (s >= tp::kNumSymbols) {
    st_.unmatched++;
    log(tp::kLogError, kErrUnmatched, now, token, s, 0, m.raw, out);
    return;
  }
  Outstanding& os = out_[s];
  Outstanding& lo = late_[s];
  const bool live = os.active && os.token == token, late = !live && lo.active && lo.token == token;
  const bool exec = m.type == tp::kExecuted;
  // the position moves on every 'E', matched or not (architecture.md: an 'E' with a side other than B/S moves nothing)
  if (exec && !live && !late) {
    st_.unmatched_fills++;
    log(tp::kLogError, kErrUnmatchedFill, now, token, s, m.executed.qty, m.raw, out);
    if (m.executed.side == tp::kBuy || m.executed.side == tp::kSell) fill(s, m.executed.side, p_[s].fv, m.executed, now, out, m);
    return;
  }
  if (late) {
    const bool known = m.type == tp::kAccepted || exec || m.type == tp::kCanceled || m.type == tp::kRejected;
    if (known) {
      st_.late++;
      log(tp::kLogError, kErrLate, now, token, s, exec ? m.executed.qty : 0, m.raw, out);
      if (exec) { lo.filled += m.executed.qty; fill(s, lo.side, lo.fv, m.executed, now, out, m); }
      if (m.type == tp::kCanceled || m.type == tp::kRejected || (exec && m.executed.leaves == 0)) lo.active = false;
      return;
    }
  }
  if (!live) {
    st_.unmatched++;
    log(tp::kLogError, kErrUnmatched, now, token, s, 0, m.raw, out);
    return;
  }
  switch (m.type) {
    case tp::kAccepted: os.ref = m.accepted.order_ref; break;
    case tp::kExecuted:
      os.filled += m.executed.qty;
      fill(s, os.side, os.fv, m.executed, now, out, m);
      if (m.executed.leaves == 0) done(s, m, now, out);
      break;
    case tp::kCanceled: done(s, m, now, out); break;
    case tp::kRejected: st_.rejects++; done(s, m, now, out); break;
    default:
      st_.unmatched++;
      log(tp::kLogError, kErrUnmatched, now, token, s, 0, m.raw, out);
  }
}

void Strategy::on_param(uint8_t id, uint16_t sym, uint32_t value, uint64_t now, Output& out) {
  out.clear();
  check_timeouts(now, out);
  const bool per_sym = id >= kPFv && id <= kPEnable;
  const bool global = id == kPKill || id == kPUser || id == kPRate || id == kPAckTimeout;
  if ((!per_sym && !global) || (per_sym && sym >= tp::kNumSymbols)) {
    log(tp::kLogError, kErrBadParam, now, id, sym, value, nullptr, out);
    return;
  }
  if (per_sym) {
    SymParams& p = p_[sym];
    switch (id) {
      case kPFv: p.fv = value; break;
      case kPEdge: p.edge = value; break;
      case kPClip: p.clip = value > tp::kMaxQty ? tp::kMaxQty : value; value = p.clip; break;
      case kPMaxPos: p.max_pos = value > 0x7FFFFFFFu ? 0x7FFFFFFFu : value; value = p.max_pos; break;
      case kPEnable: p.enable = value != 0; value = p.enable; tdis_[sym] = false; break;  // clears a timeout
    }
  } else {
    switch (id) {
      case kPKill: kill_ = value != 0; value = kill_; break;
      case kPUser: user_ = uint16_t(value); value = user_; break;
      case kPRate: rate_ = value; break;
      case kPAckTimeout: ack_to_us_ = value; break;
    }
  }
  log(tp::kLogState, kStParam, now, id, per_sym ? sym : 0, value, nullptr, out);
  // a per-symbol write re-evaluates that symbol; a global write every symbol, ascending (aux 0: no market input)
  if (per_sym) evaluate(sym, now, out, 0);
  else for (uint16_t s = 0; s < tp::kNumSymbols; s++) evaluate(s, now, out, 0);
}

}  // namespace tr
