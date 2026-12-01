// md_book.h - rebuilds the order books from the MD feed alone ('A' / 'E' / 'X'), the way a feed consumer would,
// and checks every 'Q' against the rebuilt top of book. Used by the tests and the invariant checker, and handy
// for checking an FPGA MD capture offline. Header-only, STL only.
#pragma once
#include <cstdint>
#include <cstdio>
#include <map>
#include <string>
#include <unordered_map>
#include "../include/trading_proto.h"

namespace tx {

class MdBook {
 public:
  struct Ord { uint8_t side; uint16_t sym; uint32_t price, qty; };
  // Applies one MD message. Returns an empty string, or what is wrong with the message.
  std::string apply(const tp::Msg& m) {
    char e[160];
    switch (m.type) {
      case tp::kMdAdd: {
        const auto& a = m.md_add;
        if (a.symbol >= tp::kNumSymbols || a.qty == 0 || ords_.count(a.order_ref)) return err(e, "bad MD A", a.order_ref);
        ords_[a.order_ref] = {a.side, a.symbol, a.price, a.qty};
        lv(a.symbol, a.side)[a.price] += a.qty;
        return {};
      }
      case tp::kMdExec: {
        const auto& x = m.md_exec;
        auto it = ords_.find(x.order_ref);
        if (it == ords_.end() || x.qty == 0 || x.qty > it->second.qty || x.price != it->second.price ||
            x.side != it->second.side || x.symbol != it->second.sym)
          return err(e, "bad MD E", x.order_ref);
        reduce(it, x.qty);
        return {};
      }
      case tp::kMdCancel: {
        const auto& x = m.md_cancel;
        auto it = ords_.find(x.order_ref);
        if (it == ords_.end() || x.canceled == 0 || x.canceled > it->second.qty ||
            it->second.qty - x.canceled != x.remaining || x.side != it->second.side)
          return err(e, "bad MD X", x.order_ref);
        reduce(it, x.canceled);
        return {};
      }
      case tp::kMdTop: {
        const auto& q = m.md_top;
        if (q.symbol >= tp::kNumSymbols) return err(e, "bad MD Q symbol", q.symbol);
        tp::MdTop t = top(q.symbol);
        if (t.flags != q.flags || t.bid_px != q.bid_px || t.bid_qty != q.bid_qty || t.ask_px != q.ask_px ||
            t.ask_qty != q.ask_qty) {
          std::snprintf(e, sizeof e, "MD Q sym %u: got f%u %u x%u / %u x%u, book f%u %u x%u / %u x%u", q.symbol,
                        q.flags, q.bid_px, q.bid_qty, q.ask_px, q.ask_qty, t.flags, t.bid_px, t.bid_qty, t.ask_px,
                        t.ask_qty);
          return e;
        }
        return {};
      }
      default: return err(e, "unknown MD type", m.type);
    }
  }
  tp::MdTop top(uint16_t sym) const {
    tp::MdTop t{};
    t.type = tp::kMdTop;
    t.symbol = sym;
    const auto& b = bids_[sym];
    const auto& a = asks_[sym];
    if (!b.empty()) { t.flags |= tp::kTopBidValid; t.bid_px = b.rbegin()->first; t.bid_qty = sat(b.rbegin()->second); }
    if (!a.empty()) { t.flags |= tp::kTopAskValid; t.ask_px = a.begin()->first; t.ask_qty = sat(a.begin()->second); }
    return t;
  }
  const std::unordered_map<uint32_t, Ord>& orders() const { return ords_; }
  void reset() { ords_.clear(); for (auto& m : bids_) m.clear(); for (auto& m : asks_) m.clear(); }

 private:
  static uint32_t sat(uint64_t v) { return v > 0xFFFFFFFFull ? 0xFFFFFFFFu : uint32_t(v); }  // wire totals saturate
  using Levels = std::map<uint32_t, uint64_t>;
  Levels& lv(uint16_t sym, uint8_t side) { return side == tp::kBuy ? bids_[sym] : asks_[sym]; }
  void reduce(std::unordered_map<uint32_t, Ord>::iterator it, uint32_t q) {
    Levels& L = lv(it->second.sym, it->second.side);
    auto l = L.find(it->second.price);
    if ((l->second -= q) == 0) L.erase(l);
    if ((it->second.qty -= q) == 0) ords_.erase(it);
  }
  static std::string err(char* e, const char* what, uint32_t v) {
    std::snprintf(e, 160, "%s (%u)", what, v);
    return e;
  }
  std::unordered_map<uint32_t, Ord> ords_;
  Levels bids_[tp::kNumSymbols], asks_[tp::kNumSymbols];
};

}  // namespace tx
