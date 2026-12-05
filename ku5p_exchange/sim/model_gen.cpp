// Scenario generator for sim/tb_model.sv: random OE traffic from three sessions, run through the
// golden model (ku5p_exchange/model), written as text for the TB.
//   model_gen SEED N OUTDIR
// OUTDIR/in.txt     one input per line:
//                     I <lane> <src port> <count> <msg hex>...   an OE datagram (msg: 64 hex, byte 31 first)
//                     B <sym> <base>                              BAND_BASE[sym] write
//                     H <sym> <value>                             HALT[sym] write
// OUTDIR/exp_oe.txt one OE response per line, processing order:  <dst port> <msg hex>
// OUTDIR/exp_md.txt one sequenced MD message per line:            <msg hex>
// Sessions (as tb_model sends them): lane 2 port 9001 user 1, lane 2 port 9002 user 2, lane 1 port
// 9200 user 100. The model's session tag is the destination UDP port (unique here). Timestamps are
// arbitrary (the TB masks the ts fields).
// NENG (env, default 1): the exchange as N per-symbol engines (doc/symeng.md): N MatchEngine models with engines(N, e),
// each input routed as ex_disp does (symbol s < NSYM -> engine s mod N, anything else -> engine 0); band / halt writes
// to the symbol's engine. exp_oe stays in processing order (the TB compares per port and symbol); compare MD per
// symbol (tb_model -d MD_PER_SYM) when N > 1. No CLEAR / snapshot in this scenario.
// Build: g++ -std=c++17 -O2 -o model_gen model_gen.cpp ../model/match_engine.cpp
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <string>
#include <vector>
#include "../model/match_engine.h"

static void hexmsg(FILE* f, const uint8_t* b) {
  for (int i = 31; i >= 0; --i) std::fprintf(f, "%02x", b[i]);
}

int main(int argc, char** argv) {
  if (argc < 4) { std::fprintf(stderr, "usage: model_gen SEED N OUTDIR\n"); return 2; }
  unsigned seed = unsigned(std::strtoul(argv[1], nullptr, 0));
  int n = std::atoi(argv[2]);
  std::string dir = argv[3];
  FILE* fin = std::fopen((dir + "/in.txt").c_str(), "w");
  FILE* foe = std::fopen((dir + "/exp_oe.txt").c_str(), "w");
  FILE* fmd = std::fopen((dir + "/exp_md.txt").c_str(), "w");
  if (!fin || !foe || !fmd) { std::perror("open"); return 1; }

  std::mt19937 rng(seed);
  auto rnd = [&](int lo, int hi) { return int(rng() % unsigned(hi - lo + 1)) + lo; };
  struct Sess { int lane; uint16_t port; uint16_t user; };
  const Sess ss[3] = {{2, 9001, 1}, {2, 9002, 2}, {1, 9200, 100}};
  const uint32_t neng = std::getenv("NENG") ? uint32_t(std::atoi(std::getenv("NENG"))) : 1u;
  std::vector<tx::MatchEngine> mes(neng);
  for (uint32_t e = 0; e < neng; ++e) { mes[e].engines(neng, e); mes[e].log_opts = {false, false}; }
  auto eng = [&](uint16_t sym) -> tx::MatchEngine& { return mes[sym < tp::kNumSymbols ? sym % neng : 0]; };
  tx::Output out;
  std::vector<std::pair<uint32_t, int>> live;   // (ref, session) of orders that may rest
  uint32_t tok = 1;
  uint64_t now = 1000;

  auto emit = [&](void) {
    for (auto& o : out.oe) { std::fprintf(foe, "%u ", unsigned(o.dst)); hexmsg(foe, o.msg.raw); std::fprintf(foe, "\n"); }
    if (!out.snapshot) for (auto& m : out.md) { hexmsg(fmd, m.raw); std::fprintf(fmd, "\n"); }
    for (auto& o : out.oe) if (o.msg.raw[0] == 'A') {
      uint32_t ref; std::memcpy(&ref, o.msg.raw + 20, 4);
      for (int s = 0; s < 3; ++s) if (ss[s].port == o.dst) live.push_back({ref, s});
    }
  };
  for (int i = 0; i < n; ++i) {
    now += 1000;
    int r = rnd(0, 99);
    if (r < 2) {                                 // band change on symbol 1 (refused if orders rest)
      int base = rnd(0, 1) ? 10000 : 9990;
      std::fprintf(fin, "B 1 %d\n", base);
      eng(1).set_band(1, uint32_t(base), now, out, 0);
      emit();
      continue;
    }
    if (r < 4) {                                 // halt / resume symbol 0
      int v = rnd(0, 1);
      std::fprintf(fin, "H 0 %d\n", v);
      eng(0).set_halt(0, v != 0, now, out, 0);
      emit();
      continue;
    }
    int s = rnd(0, 2);
    int cnt = (rnd(0, 9) == 0) ? 2 : 1;
    std::vector<tp::Msg> msgs(cnt);
    for (auto& m : msgs) {
      std::memset(m.raw, 0, 32);
      int k = rnd(0, 99);
      if (k < 25 && !live.empty()) {             // cancel one of the known refs (maybe another user's)
        auto& lv = live[size_t(rnd(0, int(live.size()) - 1))];
        m.raw[0] = 'X';
        uint16_t sym = 0, user = ss[s].user;
        if (rnd(0, 3) != 0) user = ss[lv.second].user;
        for (auto& o : eng(0).book(0)) if (o.ref == lv.first) sym = 0;
        for (auto& o : eng(1).book(1)) if (o.ref == lv.first) sym = 1;
        std::memcpy(m.raw + 4, &sym, 2); std::memcpy(m.raw + 6, &user, 2);
        std::memcpy(m.raw + 8, &tok, 4); std::memcpy(m.raw + 16, &lv.first, 4);
      } else {
        m.raw[0] = 'O';
        m.raw[1] = rnd(0, 1) ? 'B' : 'S';
        m.raw[2] = rnd(0, 4) == 0 ? 1 : 0;
        uint16_t sym = uint16_t(rnd(0, 19) == 0 ? 7 : rnd(0, 1)), user = ss[s].user;
        uint32_t px = uint32_t(rnd(10090, 10110)), qty = uint32_t(rnd(0, 29) == 0 ? 0 : rnd(1, 20));
        std::memcpy(m.raw + 4, &sym, 2); std::memcpy(m.raw + 6, &user, 2);
        std::memcpy(m.raw + 8, &tok, 4); std::memcpy(m.raw + 12, &px, 4); std::memcpy(m.raw + 16, &qty, 4);
      }
      ++tok;
    }
    std::fprintf(fin, "I %d %u %d", ss[s].lane, unsigned(ss[s].port), cnt);
    for (auto& m : msgs) { std::fprintf(fin, " "); hexmsg(fin, m.raw); }
    std::fprintf(fin, "\n");
    for (auto& m : msgs) {
      uint16_t sym; std::memcpy(&sym, m.raw + 4, 2);
      eng(sym).process(m, tx::Tag(ss[s].port), now, out); emit(); now += 10;
    }
  }
  std::fclose(fin); std::fclose(foe); std::fclose(fmd);
  uint32_t lv = 0, fl = 0, rj = 0;
  for (auto& e : mes) { lv += e.live(); fl += e.stats().fills; rj += e.stats().rejects; }
  std::printf("model_gen: %d inputs, NENG %u, live %u, fills %u, rejects %u\n", n, neng, lv, fl, rj);
  return 0;
}
