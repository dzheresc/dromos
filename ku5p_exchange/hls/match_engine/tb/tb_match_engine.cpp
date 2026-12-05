// tb_match_engine.cpp - randomized C-sim / co-sim testbench for match_engine.
// Every input message goes to the DUT and to two references: ref_lite (tb/ref_lite.h) and, with
// -DME_GOLDEN (default), verif's golden model (ku5p_exchange/model via tb/model_adapter.h). All three
// output streams are compared word by word against both, sideband bits and ts included (both
// references get the same now_ns), and all outputs of one input must share one ts.
// Exits nonzero on the first mismatch.
// Environment: ME_N (messages, default 300000), ME_SEED (default 1).
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <random>
#include <string>
#include <vector>
#include "../me_types.h"
#include "model_adapter.h"
#include "ref_lite.h"

using namespace me;

static ref_lite::Engine REF;  // large: keep off the stack

struct Gen {
  std::mt19937_64 rng;
  uint32_t base[NSYM], mid[NSYM];
  bool halted[NSYM] = {};
  std::vector<uint32_t> refs;  // recent refs that rested (some are stale by now)
  uint32_t token = 1;
  int lane_of[16];  // a session lives on one lane (the front end keys sessions by lane, ip, port)
  explicit Gen(uint64_t seed) : rng(seed) {
    for (int s = 0; s < NSYM; s++) { base[s] = DEFAULT_BASE; mid[s] = DEFAULT_BASE + 2048; }
    for (int i = 0; i < 16; i++) lane_of[i] = (int)(rng() % 4);
  }
  uint32_t r(uint32_t n) { return (uint32_t)(rng() % n); }
  bool p(double x) { return std::uniform_real_distribution<double>(0, 1)(rng) < x; }

  // Pseudo-datagrams: OE messages are grouped into datagrams of 1..40 messages, each with its own
  // dgram_id and the first-message flag on its first message (the engine just passes the id on).
  uint32_t dgram = 0, dgram_left = 0;
  in_word word(msg_t m, int src, int sess, int lane) {
    in_word w = 0;
    w(255, 0) = m; w(257, 256) = src; w(261, 258) = sess; w(265, 262) = lane;
    if (src == SRC_CTRL) { w(265, 262) = r(4); w(281, 266) = 0; w[282] = 1; return w; }
    bool first = dgram_left == 0;
    if (first) { dgram = (dgram + 1) & 0xFFFF; dgram_left = 1 + r(p(0.7) ? 3 : 40); }
    dgram_left--;
    w(281, 266) = dgram; w[282] = first;
    return w;
  }
  in_word ctrl(unsigned type, unsigned sym = 0, uint32_t v = 0, unsigned b1 = 0) {
    msg_t m = 0;
    setf<0, 1>(m, type); setf<1, 1>(m, b1); setf<4, 2>(m, sym); setf<12, 4>(m, v);
    return word(m, SRC_CTRL, 0, 0);
  }
  uint32_t qty() {
    if (p(0.01)) return 1 + r(MAXQTY);
    if (p(0.003)) return p(0.5) ? 0 : MAXQTY + 1 + r(1000);
    return 1 + r(p(0.8) ? 100 : 2000);
  }
  in_word enter(int sym, unsigned side, unsigned tif, uint32_t price, uint32_t q, int sess) {
    msg_t m = 0;
    setf<0, 1>(m, 'O'); setf<1, 1>(m, side); setf<2, 1>(m, tif); setf<4, 2>(m, sym);
    setf<6, 2>(m, 1 + sess); setf<8, 4>(m, token++); setf<12, 4>(m, price); setf<16, 4>(m, q);
    return word(m, SRC_OE, sess, lane_of[sess]);
  }
  // One random input. fill = book-filling phase (passive orders far from the touch).
  in_word next(bool fill) {
    int sym = r(NSYM), sess = r(16);
    for (int s = 0; s < NSYM; s++)
      if (p(0.05)) {
        int nm = (int)mid[s] + (p(0.5) ? 1 : -1);
        if (nm > (int)base[s] + 200 && nm < (int)base[s] + 3900) mid[s] = nm;
      }
    if (fill) {
      bool buy = p(0.5);
      uint32_t px = buy ? base[sym] + r(150) : base[sym] + 3946 + r(150);
      return enter(sym, buy ? 'B' : 'S', 0, px, 1 + r(50), sess);
    }
    double x = std::uniform_real_distribution<double>(0, 1)(rng);
    if (x < 0.45) {  // passive
      bool buy = p(0.5);
      uint32_t d = 1 + r(p(0.7) ? 8 : 60);
      return enter(sym, buy ? 'B' : 'S', 0, buy ? mid[sym] - d : mid[sym] + d, qty(), sess);
    }
    if (x < 0.65) {  // aggressive, DAY or IOC
      bool buy = p(0.5);
      uint32_t d = r(p(0.8) ? 6 : 40);
      return enter(sym, buy ? 'B' : 'S', p(0.5), buy ? mid[sym] + d : mid[sym] - d, qty(), sess);
    }
    if (x < 0.92 && !refs.empty()) {  // cancel a (maybe stale) resting order
      size_t i = r(refs.size());
      uint32_t ref = refs[i];
      int rs = (ref & (NSLOT - 1)) / NENG;      // refs come from this engine's MD 'A's: local slot
      const ref_lite::Ord& o = REF.ord[rs];
      msg_t m = 0;
      int csym = o.sym, csess = o.sess, user = o.user;
      if (p(0.02)) csym = (csym + 1) % NSYM;      // symbol mismatch -> 'R'
      if (p(0.02)) user = user + 1;               // not the owner -> 'W'
      if (p(0.01)) ref ^= 1u << (14 + r(18));     // wrong generation -> 'R'
      if (p(0.005)) csym = NSYM + r(10);          // bad symbol -> 'S'
      if (NENG > 1 && p(0.02)) ref ^= 1u + r(NENG - 1);  // another engine's slot (same symbol) -> 'R'
      if (p(0.03)) csess = r(16);                  // same user, other session: C-U goes to the sender
      setf<0, 1>(m, 'X'); setf<4, 2>(m, csym); setf<6, 2>(m, user); setf<8, 4>(m, token++);
      setf<16, 4>(m, ref);
      refs[i] = refs.back(); refs.pop_back();
      return word(m, SRC_OE, csess, lane_of[csess]);
    }
    // invalid or odd orders
    uint32_t y = r(6);
    if (y == 0) return enter(NSYM + r(100), 'B', 0, mid[sym], 10, sess);
    if (y == 1) return enter(sym, p(0.5) ? 'b' : 0, 0, mid[sym], 10, sess);
    if (y == 2) return enter(sym, 'S', 2 + r(5), mid[sym], 10, sess);
    if (y == 3) return enter(sym, 'B', 0, p(0.5) ? base[sym] - 1 - r(5) : base[sym] + NLVL + r(5), 10, sess);
    if (y == 4) return enter(sym, 'B', 0, p(0.5) ? base[sym] : base[sym] + NLVL - 1, 10, sess);  // band edges
    msg_t m = 0;
    setf<0, 1>(m, "ZqA0"[r(4)]); setf<4, 2>(m, sym); setf<8, 4>(m, token++);
    return word(m, SRC_OE, sess, lane_of[sess]);
  }
};

// Per-symbol engines (doc/symeng.md): ex_disp's routing. With NENG > 1 the TB generates the whole exchange's
// input stream and feeds this engine (ENG) only what ex_disp would send it: 'O' / 'X' / band / halt by symbol
// (s % NENG), anything without a valid symbol to engine 0, CLEAR and snapshot to every engine.
static bool for_me(const in_word& w) {
  if (NENG == 1) return true;
  msg_t m = w(255, 0);
  unsigned type = fld<0, 1>(m), sym = fld<4, 2>(m);
  int e;
  if ((unsigned)w(257, 256) == SRC_CTRL) {
    if (type == CTL_CLEAR || type == CTL_SNAP) return true;
    e = (type == CTL_BAND || type == CTL_HALT) && sym < (unsigned)NSYM ? (int)(sym % NENG) : 0;
  } else {
    e = (type == 'O' || type == 'X') && sym < (unsigned)NSYM ? (int)(sym % NENG) : 0;
  }
  return e == ENG;
}

// rev 3: every output of one input carries the same ts (the engine's clock latched at the start).
// This check does not rely on any reference; ts stays masked when comparing with verif's model.
static bool ts_ok(long n, uint64_t now, const std::vector<oe_word>& oe, const std::vector<md_word>& md,
                  const std::vector<log_word>& lg) {
  bool ok = true;
  for (auto& w : oe) {
    unsigned t = w(7, 0);
    if (!w[261] && t != 'E' && (uint64_t)w(255, 192) != now) ok = false;  // OE 'E' has no ts
  }
  for (auto& w : md)
    if (!w[258] && (uint64_t)w(255, 192) != now) ok = false;
  for (auto& w : lg)
    if ((uint64_t)w(63, 0) != now) ok = false;
  if (!ok) printf("TS MISMATCH at input %ld: outputs of one input carry different ts\n", n);
  return ok;
}

static std::string hex(const ap_uint<512>& v, int bytes) {
  std::string s;
  char b[4];
  for (int i = bytes - 1; i >= 0; i--) { snprintf(b, sizeof b, "%02x", (unsigned)v(8 * i + 7, 8 * i)); s += b; }
  return s;
}

template <int W>
static bool cmp(const char* what, long n, const std::vector<ap_uint<W>>& dut, const std::vector<ap_uint<W>>& ref) {
  if (dut.size() == ref.size()) {
    bool ok = true;
    for (size_t i = 0; i < dut.size(); i++) ok = ok && dut[i] == ref[i];
    if (ok) return true;
  }
  printf("MISMATCH at input %ld on %s: dut %zu words, ref %zu words\n", n, what, dut.size(), ref.size());
  for (size_t i = 0; i < dut.size() || i < ref.size(); i++) {
    ap_uint<512> d = i < dut.size() ? ap_uint<512>(dut[i]) : ap_uint<512>(0);
    ap_uint<512> r = i < ref.size() ? ap_uint<512>(ref[i]) : ap_uint<512>(0);
    printf("  [%zu] dut %s%s\n       ref %s\n", i, i < dut.size() ? "" : "(none) ", hex(d, W / 8).c_str(), hex(r, W / 8).c_str());
  }
  return false;
}

int main() {
  long N = getenv("ME_N") ? atol(getenv("ME_N")) : 300000;
  uint64_t seed = getenv("ME_SEED") ? strtoull(getenv("ME_SEED"), 0, 0) : 1;
  Gen g(seed);
  static Golden golden;  // large: keep off the stack
  hls::stream<in_word> in;
  hls::stream<oe_word> oe;
  hls::stream<md_word> md;
  hls::stream<log_word> lg;
  uint64_t now = 1000;
  std::map<std::string, long> st;
  long fill_from = N / 2, fills_f = 0;
  // ME_GENWRAP=1: before the random run, 2^18+50 IOC orders that never cross, each allocating and
  // freeing the same LIFO slot, so its generation wraps 2^18-1 -> 1 (compared like everything else).
  long genwrap = getenv("ME_GENWRAP") && atoi(getenv("ME_GENWRAP")) ? (long)GENMAX + 50 : 0;
  N += genwrap;
  bool filling = false;
  int max_rest = 0;
  long skipped = 0;  // inputs ex_disp would send to another engine (NENG > 1)

  for (long n = 0; n < N; n++) {
    in_word w;
    if (n < genwrap) {
      w = g.enter(ENG, 'B', 1, DEFAULT_BASE, 1, 0);  // IOC buy at the band floor: nothing to hit (own symbol)
      goto run;
    }
    if (n - genwrap == fill_from) filling = true;
    if (filling && fills_f >= 40) {
      filling = false; fills_f = 0;
      w = g.ctrl(CTL_CLEAR);
    } else if (n % 1000 == 999) {
      w = g.ctrl(CTL_SNAP);
    } else if (n % 50000 == 25000) {
      w = g.ctrl(CTL_CLEAR);
    } else if (n % 50000 == 25001) {  // book empty right after CLEAR: move one band (applied)
      int s = g.r(NSYM);
      uint32_t b = g.p(0.3) ? 0 : g.p(0.2) ? 0xFFFFF000u : 5000 + g.r(100000);  // 0xFFFFF000: top edge
      g.base[s] = b; g.mid[s] = b + 2048;
      w = g.ctrl(CTL_BAND, s, b);
    } else if (n % 50000 == 25002) {  // band whose top would pass 2^32-1: ignored (books are empty)
      w = g.ctrl(CTL_BAND, g.r(NSYM), 0xFFFFF001u + g.r(4000));
    } else if (n % 7919 == 7000) {  // band change with orders resting (ignored), or bad symbol
      w = g.ctrl(CTL_BAND, g.p(0.8) ? g.r(NSYM) : NSYM + 3, 77777);
    } else if (n % 9973 == 5000 || n % 9973 == 5300) {  // halt one symbol for 300 inputs
      static int hs = 0;
      if (n % 9973 == 5000) hs = g.r(NSYM);
      g.halted[hs] = !g.halted[hs];
      w = g.ctrl(CTL_HALT, hs, 0, g.halted[hs] ? 1 + g.r(255) : 0);  // any nonzero byte halts
    } else if (n % 9973 == 7777) {  // halt for a symbol >= NSYM: 0x30/2
      w = g.ctrl(CTL_HALT, NSYM + g.r(60000), 0, 1);
    } else if (n % 33331 == 3) {
      w = g.ctrl("Zk?b"[g.r(4)], g.r(70000));  // unknown CTRL type, with a symbol (logged in peer_port)
    } else {
      w = g.next(filling);
    }
  run:
    now += 64;
    if (!for_me(w)) { skipped++; continue; }

    in.write(w);
    match_engine(in, oe, md, lg, now);
    std::vector<oe_word> doe; std::vector<md_word> dmd; std::vector<log_word> dlg;
    while (!oe.empty()) doe.push_back(oe.read());
    while (!md.empty()) dmd.push_back(md.read());
    while (!lg.empty()) dlg.push_back(lg.read());

    ref_lite::Out ro;
    REF.process(w, now, ro);
    bool ok = cmp<280>("oe_out", n, doe, ro.oe) & cmp<264>("md_out", n, dmd, ro.md) &
              cmp<512>("log_out", n, dlg, ro.log) & ts_ok(n, now, doe, dmd, dlg);
    if (!ok) {
      printf("input %ld: %s\nTEST FAILED\n", n, hex(ap_uint<512>(w), 36).c_str());
      return 1;
    }
    if (golden.available()) {
      GoldenOut go;
      golden.process(w, now, go);
      bool gok = cmp<280>("oe_out vs golden", n, doe, go.oe) & cmp<264>("md_out vs golden", n, dmd, go.md) &
                 cmp<512>("log_out vs golden", n, dlg, go.log);
      if (!gok) {
        printf("input %ld: %s\nTEST FAILED (golden model)\n", n, hex(ap_uint<512>(w), 36).c_str());
        return 1;
      }
    }

    // stats and generator feedback
    for (auto& x : ro.oe) {
      if (x[261]) { st["epoch"]++; continue; }
      char t = (char)(unsigned)x(7, 0);
      std::string k = std::string("oe ") + t;
      if (t == 'J' || t == 'C') k += (char)(unsigned)x(15, 8);
      st[k]++;
      if (t == 'J' && (unsigned)x(15, 8) == 'F') fills_f++;
    }
    for (auto& x : ro.md) {
      if (x[258]) continue;
      char t = (char)(unsigned)x(7, 0);
      st[std::string("md ") + t + (x[257] ? " snap" : "")]++;
      if (t == 'A') { if (g.refs.size() < 20000) g.refs.push_back((uint32_t)x(95, 64)); else g.refs[g.r(g.refs.size())] = (uint32_t)x(95, 64); }
    }
    for (auto& x : ro.log) st["log " + std::to_string((unsigned)x(79, 72)) + "/" + std::to_string((unsigned)x(111, 96))]++;
    if (REF.resting() > max_rest) max_rest = REF.resting();
  }
  printf("%ld inputs (%ld to other engines), seed %llu, engine %d of %d, max resting %d\n", N - skipped, skipped,
         (unsigned long long)seed, ENG, NENG, max_rest);
  for (auto& kv : st) printf("  %-12s %ld\n", kv.first.c_str(), kv.second);
  printf("references: ref_lite%s\n", golden.available() ? " + golden model (ku5p_exchange/model)" : " only (built without -DME_GOLDEN)");
  printf("TEST PASSED\n");
  return 0;
}
