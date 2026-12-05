// model_adapter.h - verif's golden model (ku5p_exchange/model, tx::MatchEngine) behind the TB's Golden hook.
// Adapter by verif (PR #25 review). With -DME_GOLDEN (the default in hls_config*.cfg) the TB compares the DUT
// against BOTH references: ref_lite (independent book mechanics, but control flow written by the same hand)
// and this model (written separately from the spec). Whole words are compared, sidebands and ts included.
// - OE input: process(msg, make_tag(lane, 0, session), now). CTRL: process_ctrl(msg, lane, now), which takes
//   the engine's 'K'/'B'/'H'/'S' encoding as is.
// - log_opts = {false, false}: no message copies and no 0x10 decisions, i.e. exactly the engine's log_out.
// - Output.new_epoch -> the epoch beats; Output.snapshot -> the snapshot bit on md words.
// The model sources are compiled through tb/golden_model.cpp.
#pragma once
#include <cstring>
#include <vector>
#include "../me_types.h"

struct GoldenOut {
  std::vector<oe_word> oe;
  std::vector<md_word> md;
  std::vector<log_word> log;
};

#ifdef ME_GOLDEN
#include "../../../model/match_engine.h"

class Golden {
 public:
  Golden() { me_.log_opts = {false, false}; me_.engines(NENG, ENG); }  // log_out: state/error events only
  static constexpr bool available() { return true; }
  const tx::MatchEngine& model() const { return me_; }
  void process(const in_word& w, uint64_t now, GoldenOut& g) {
    g.oe.clear(); g.md.clear(); g.log.clear();
    tp::Msg m;
    for (int i = 0; i < 32; i++) m.raw[i] = (uint8_t)(unsigned)w(8 * i + 7, 8 * i);
    unsigned src = w(257, 256), sess = w(261, 258), lane = w(265, 262), dg = w(281, 266);
    if (src == me::SRC_CTRL) me_.process_ctrl(m, (uint8_t)lane, now, out_);
    else me_.process(m, tx::make_tag((uint8_t)lane, 0, (uint16_t)sess), now, out_);
    for (auto& o : out_.oe) {
      oe_word x = 0;
      for (int i = 0; i < 32; i++) x(8 * i + 7, 8 * i) = o.msg.raw[i];
      x(259, 256) = tx::tag_port(o.dst) & 15; x(277, 262) = dg;
      g.oe.push_back(x);
    }
    for (auto& d : out_.md) {
      md_word x = 0;
      for (int i = 0; i < 32; i++) x(8 * i + 7, 8 * i) = d.raw[i];
      x[257] = out_.snapshot;
      g.md.push_back(x);
    }
    if (out_.new_epoch && NENG > 1) {  // CLEAR outputs are tagged for ex_earb (not the epoch beats)
      for (auto& x : g.oe) x[278] = 1;
      for (auto& x : g.md) x[259] = 1;
    }
    if (out_.new_epoch) {  // epoch marker beats after CLEAR's last message
      oe_word e = 0; e[261] = 1; e(277, 262) = dg; g.oe.push_back(e);
      md_word f = 0; f[258] = 1; g.md.push_back(f);
    }
    if (!g.oe.empty()) g.oe.back()[260] = 1;
    if (!g.md.empty()) g.md.back()[256] = 1;
    for (auto& r : out_.log) {
      log_word x = 0;
      const uint8_t* b = (const uint8_t*)&r;
      for (int i = 0; i < 64; i++) x(8 * i + 7, 8 * i) = b[i];
      g.log.push_back(x);
    }
  }

 private:
  tx::MatchEngine me_;
  tx::Output out_;
};
#else
class Golden {  // build without -DME_GOLDEN: ref_lite only
 public:
  static constexpr bool available() { return false; }
  void process(const in_word&, uint64_t, GoldenOut&) {}
};
#endif
