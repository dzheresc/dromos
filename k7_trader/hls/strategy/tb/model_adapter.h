// model_adapter.h - tr::Strategy (k7_trader/model, verif) as the TB reference, producing the core's exact
// output words. Message copies are off (the shell's logger makes them); the shell fills ts and component,
// so they are zeroed in the model's records. Parameter beats go to on_param, input words to on_word with the
// core's 16-bit flags and the tag's rx_ts_cycles. The model computes floor(now / 1 ms) itself; the core gets it
// as now_ms from the shell's counter (the TB checks the two agree).
#pragma once
#include <cstring>
#include <vector>
#include "../../../model/strategy.h"
#include "../st_types.h"

struct RefOut {
  std::vector<ord_word> orders;
  std::vector<log_word> log;
  uint32_t ev_count[9] = {};  // evaluations by decision code in this event
};

class Golden {
 public:
  Golden() { st_.log_opts.copies = false; }
  const tr::Strategy& model() const { return st_; }
  void set_next_token(uint32_t t) { st_.test_set_next_token(t); }
  void param(const prm_word& p, uint64_t now, RefOut& r) {
    snap();
    st_.on_param((uint8_t)(unsigned)p(7, 0), (uint16_t)(unsigned)p(15, 8), (uint32_t)p(47, 16), now, o_);
    conv(r, false);
  }
  void word(const in_word& w, uint64_t now, RefOut& r) {
    tp::Msg m;
    for (int i = 0; i < 32; i++) m.raw[i] = (uint8_t)(unsigned)w(8 * i + 7, 8 * i);
    snap();
    tr::Tag128 tag;  // the raw contract tag, decoded by the model (rx_ts = tag[127:64])
    tag.hi = (uint64_t)w(383, 320); tag.lo = (uint64_t)w(319, 256);
    st_.on_word_tag(m, tag, (uint16_t)(unsigned)w(399, 384), now, o_);
    conv(r, true);
  }

 private:
  tr::Strategy st_;
  tr::Output o_;
  uint32_t dec0_[9];
  void snap() { std::memcpy(dec0_, st_.stats().decisions, sizeof dec0_); }
  void conv(RefOut& r, bool from_input) {
    r.orders.clear(); r.log.clear();
    for (int c = 0; c < 9; c++) r.ev_count[c] = st_.stats().decisions[c] - dec0_[c];
    for (size_t i = 0; i < o_.orders.size(); i++) {
      ord_word x = 0;
      for (int b = 0; b < 32; b++) x(8 * b + 7, 8 * b) = o_.orders[i].raw[b];
      x(287, 256) = o_.aux[i];
      x[288] = from_input;  // auxv: the order came from a market input (aux meaningful), not a parameter write
      r.orders.push_back(x);
    }
    for (auto& rec : o_.log) {
      uint8_t b[64];
      std::memcpy(b, &rec, 64);
      std::memset(b, 0, 9);  // ts (0..7) and component (8) belong to the shell
      log_word x = 0;
      for (int i = 0; i < 64; i++) x(8 * i + 7, 8 * i) = b[i];
      r.log.push_back(x);
    }
  }
};
