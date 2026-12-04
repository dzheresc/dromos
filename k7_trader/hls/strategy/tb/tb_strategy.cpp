// tb_strategy.cpp - randomized C-sim / co-sim testbench for the strategy core.
// Every event (a parameter beat or an input word) goes to the DUT and to tr::Strategy (model_adapter.h).
// Compared after every event: orders (with aux/auxv) and log records word by word, the evaluation beats (count
// per decision code), and the status outputs (pos, realised edges, timeout/late/unmatched counters).
// now_ms comes from a TB counter built like the shell's (incremented at each 1 ms boundary), and is asserted
// equal to floor(now_ns / 1e6). Exits nonzero on the first mismatch.
// A small exchange in the TB answers the core's own orders ('A', partial 'E's, 'C', 'J') after random
// delays, sometimes too late (ack timeout) or never, and sends stray responses.
// Environment: ST_N (events, default 300000), ST_SEED (default 1), ST_NOW0 (start time ns, default 0),
// ST_QLAT=1 (latency mode: every 'Q' fires, each order is canceled right away; for co-sim cycle counts),
// ST_TOK0=<n> (the first order token, core and model; e.g. 0xFFFFFFFE with ST_QLAT=1 crosses the token wrap; the
// vector file starts with an `N <n>` line so the RTL TB presets its core the same way).
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <random>
#include <string>
#include <vector>
#include "../st_types.h"
#include "model_adapter.h"

using namespace st;

struct Resp { long due; msg_t m; };

struct Tb {
  std::mt19937_64 rng;
  bool qlat;
  uint32_t fv[NSYM], edge[NSYM];
  uint64_t now, rx;
  long ev = 0;
  std::vector<Resp> pend;  // exchange responses waiting for their event index
  uint64_t ack_ns = 1000000;          // tracked from P_ACK writes
  std::vector<uint64_t> probes;       // exact times to land on: sent + ack (the timeout boundary) and +1
  explicit Tb(uint64_t seed, uint64_t now0, bool ql) : rng(seed), qlat(ql), now(now0), rx(1000) {
    for (int s = 0; s < NSYM; s++) { fv[s] = 100000 + 1000 * s; edge[s] = 2; }
  }
  uint32_t r(uint32_t n) { return n ? (uint32_t)(rng() % n) : 0; }
  bool p(double x) { return std::uniform_real_distribution<double>(0, 1)(rng) < x; }

  prm_word prm(unsigned id, unsigned sym, uint32_t v) {
    prm_word w = 0; w(7, 0) = id; w(15, 8) = sym; w(47, 16) = v;
    if (id == P_FV && sym < (unsigned)NSYM) fv[sym] = v;
    if (id == P_EDGE && sym < (unsigned)NSYM) edge[sym] = v;
    if (id == P_ACK) ack_ns = (uint64_t)v * 1000;
    return w;
  }
  prm_word rand_prm() {
    unsigned sym = p(0.02) ? NSYM + r(250) : r(NSYM);
    switch (r(12)) {
      case 0: return prm(P_FV, sym, p(0.01) ? (p(0.5) ? 0 : 0xFFFFFFFFu - r(3)) : 90000 + r(20000));
      case 1: return prm(P_EDGE, sym, p(0.01) ? 0xFFFFFFF0u + r(16) : r(5));
      case 2: return prm(P_CLIP, sym, p(0.04) ? (p(0.25) ? 0 : MAXQTY + r(3000)) : 1 + r(300));
      case 3: return prm(P_MAXPOS, sym, p(0.05) ? (p(0.5) ? 0 : 0x80000000u + r(10)) : r(2000));
      case 4: case 5: return prm(P_ENABLE, sym, p(0.95) ? 1 + r(3) : 0);
      case 6: return prm(P_KILL, 0, p(0.1) ? 1 + r(5) : 0);  // mostly off: kill dominates otherwise
      case 7: return prm(P_USER, 0, p(0.1) ? 0x10000 + r(1000) : 100 + r(10));
      case 8: return prm(P_RATE, 0, p(0.05) ? 0 : 1 + r(6));
      case 9: { static const uint32_t a[] = {0, 50, 200, 1000, 5000, 20000}; return prm(P_ACK, 0, a[r(6)]); }
      case 10: return prm(p(0.5) ? 0 : 6 + r(9), sym, r(1000));                // bad id
      default: return prm(20 + r(200), sym, r(1000));                           // bad id
    }
  }
  in_word word(msg_t m, uint16_t flags) {
    in_word w = 0;
    // tag per the shell contract: {rx_ts[63:0], peer_ip[31:0], peer_port[15:0], dgram_id[15:0]}, MSB first
    w(383, 320) = rx; w(319, 288) = 0x0A140002; w(287, 272) = 9100; w(271, 256) = ev & 0xFFFF;
    w(255, 0) = m;
    w(399, 384) = flags;
    return w;
  }
  msg_t q_msg(unsigned sym) {
    msg_t q = 0;
    unsigned s = sym % NSYM;
    int64_t a = (int64_t)fv[s] - edge[s] + (int64_t)r(14) - 3, b = (int64_t)fv[s] + edge[s] - (int64_t)r(14) + 3;
    if (qlat) { a = (int64_t)fv[s] - edge[s] - 1; b = 0; }
    bool av = qlat || p(0.9), bv = !qlat && p(0.9);
    unsigned flags = (bv ? 1 : 0) | (av ? 2 : 0);
    setf<0, 1>(q, 'Q'); setf<1, 1>(q, flags); setf<4, 2>(q, sym);
    if (bv) { setf<8, 4>(q, (uint32_t)b); setf<12, 4>(q, p(0.03) ? 0 : 1 + r(3000)); }
    if (av) { setf<16, 4>(q, (uint32_t)a); setf<20, 4>(q, p(0.03) && !qlat ? 0 : 1 + r(3000)); }
    setf<24, 8>(q, now);
    return q;
  }
  // MD datagram (1..4 messages, or a 4-'Q' snapshot)
  std::vector<in_word> md_dgram() {
    std::vector<in_word> v;
    bool snap = !qlat && p(0.1);
    int n = snap ? NSYM : 1 + (p(0.7) ? 0 : r(4));
    uint16_t f0 = IN_MD | (snap ? IN_SNAP : 0);
    if (!qlat && p(0.02)) f0 |= IN_GAP;
    if (!qlat && p(0.01)) f0 |= IN_EPOCH;
    for (int i = 0; i < n; i++) {
      msg_t m;
      if (snap) m = q_msg(i);
      else if (!qlat && p(0.3)) { m = 0; setf<0, 1>(m, "AEX"[r(3)]); setf<4, 2>(m, r(NSYM)); setf<8, 4>(m, r(100000)); }
      else m = q_msg(p(0.01) && !qlat ? NSYM + r(10) : r(NSYM));
      uint16_t f = (i == 0 ? (f0 | IN_FIRST) : (f0 & (IN_MD | IN_SNAP))) | (i == n - 1 ? IN_LAST : 0);
      f |= (uint16_t)((ev / 1000) & 0xFF) << 8;  // epoch byte (the core ignores it)
      v.push_back(word(m, f));
    }
    return v;
  }
  // The exchange's answers to an order the core sent.
  void answer(const ord_word& ow) {
    msg_t o = ow(255, 0);
    unsigned side = fld<1, 1>(o), sym = fld<4, 2>(o), user = fld<6, 2>(o);
    uint32_t tok = fld<8, 4>(o), px = fld<12, 4>(o), qty = fld<16, 4>(o);
    auto mk = [&](unsigned type) {
      msg_t m = 0; setf<0, 1>(m, type); setf<1, 1>(m, side); setf<4, 2>(m, sym); setf<6, 2>(m, user);
      setf<8, 4>(m, tok); return m;
    };
    long t = ev + 1 + (qlat ? 0 : r(p(0.1) ? 400 : 20));
    if (qlat) { msg_t c = mk('C'); setf<1, 1>(c, 'I'); setf<16, 4>(c, qty); pend.push_back({ev + 1, c}); return; }
    if (ack_ns && p(0.2)) { probes.push_back(now + ack_ns); probes.push_back(now + ack_ns + 1); }
    if (p(0.05)) return;  // never answered: the ack timeout handles it
    if (p(0.1)) {
      msg_t j = mk('J'); setf<1, 1>(j, 'R'); setf<2, 1>(j, 'O'); pend.push_back({t, j});
      // a second final after the 'J': unmatched, also when the 'J' was late (it must end the late state)
      if (p(0.3)) { msg_t d = mk('C'); setf<16, 4>(d, 1); pend.push_back({t + 1 + r(3), d}); }
      return;
    }
    msg_t a = mk('A'); setf<12, 4>(a, px); setf<16, 4>(a, qty); setf<20, 4>(a, r(1 << 20));
    pend.push_back({t, a});
    uint32_t left = qty;
    int nf = r(4);
    for (int i = 0; i < nf && left; i++) {
      uint32_t q = i == nf - 1 && p(0.5) ? left : 1 + r(left);
      left -= q;
      msg_t e = mk('E'); setf<2, 1>(e, 'R'); setf<12, 4>(e, px); setf<16, 4>(e, q); setf<28, 4>(e, left);
      t += 1 + r(5);
      pend.push_back({t, e});
    }
    if (left) { msg_t c = mk('C'); setf<1, 1>(c, 'I'); setf<16, 4>(c, left); t += 1 + r(3); pend.push_back({t, c}); }
    if (p(0.03)) { msg_t d = mk('C'); setf<16, 4>(d, 1); pend.push_back({t + 2, d}); }  // duplicate final: unmatched
  }
};

// hex of the low `bits` bits, most significant digit first (for $fscanf %h in the RTL TB)
template <int W>
static std::string hexw(const ap_uint<W>& v, int bits) {
  std::string s;
  char b[2] = {0, 0};
  for (int i = (bits + 3) / 4 - 1; i >= 0; i--) {
    unsigned d = 0;
    for (int k = 0; k < 4; k++) if (4 * i + k < bits && v[4 * i + k]) d |= 1u << k;
    b[0] = "0123456789abcdef"[d]; s += b;
  }
  return s;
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
  printf("MISMATCH at event %ld on %s: dut %zu words, ref %zu words\n", n, what, dut.size(), ref.size());
  for (size_t i = 0; i < dut.size() || i < ref.size(); i++) {
    ap_uint<512> d = i < dut.size() ? ap_uint<512>(dut[i]) : ap_uint<512>(0);
    ap_uint<512> r = i < ref.size() ? ap_uint<512>(ref[i]) : ap_uint<512>(0);
    printf("  [%zu] dut %s%s\n       ref %s\n", i, i < dut.size() ? "" : "(none) ", hex(d, W / 8).c_str(),
           hex(r, W / 8).c_str());
  }
  return false;
}

void strategy_test_set_token(unsigned t);
int main() {
  long N = getenv("ST_N") ? atol(getenv("ST_N")) : 300000;
  uint64_t seed = getenv("ST_SEED") ? strtoull(getenv("ST_SEED"), 0, 0) : 1;
  uint64_t now0 = getenv("ST_NOW0") ? strtoull(getenv("ST_NOW0"), 0, 0) : 0;
  bool qlat = getenv("ST_QLAT") && atoi(getenv("ST_QLAT"));
  bool burst = getenv("ST_BURST") && atoi(getenv("ST_BURST"));
  Tb tb(seed, now0, qlat);
  static Golden gold;
  hls::stream<in_word> in;
  hls::stream<prm_word> prm;
  hls::stream<ord_word> ordq;
  hls::stream<log_word> lg;
  hls::stream<ev_word> evq;
  ap_uint<128> pos_o = 0; ap_uint<256> eb_o = 0, es_o = 0; ap_uint<32> n_to = 0, n_late = 0, n_unm = 0;  // the core writes them when they change
  uint64_t ms = tb.now / 1000000, ms_next = (ms + 1) * 1000000;  // the shell's now_ms counter
  std::map<std::string, long> st;
  std::deque<in_word> mdq;

  // setup: every symbol enabled and tradable
  std::vector<prm_word> setup;
  for (int s = 0; s < NSYM; s++) {
    setup.push_back(tb.prm(P_FV, s, tb.fv[s])); setup.push_back(tb.prm(P_EDGE, s, tb.edge[s]));
    setup.push_back(tb.prm(P_CLIP, s, 100)); setup.push_back(tb.prm(P_MAXPOS, s, qlat ? 0x7FFFFFFF : 500));
    setup.push_back(tb.prm(P_ENABLE, s, 1));
  }
  setup.push_back(tb.prm(P_RATE, 0, qlat ? 0xFFFFFFFFu : 3));
  if (qlat) setup.push_back(tb.prm(P_ACK, 0, 0));

  const size_t ndir = 11 + 31;  // R3's gap/param block, then review's per-symbol-after-param-write block (#46)
  uint32_t last_tok[NSYM] = {}, last_qty[NSYM] = {};  // the last order the model sent per symbol (directed responses)
  FILE* vec = getenv("ST_VEC") ? fopen(getenv("ST_VEC"), "w") : nullptr;
  if (getenv("ST_TOK0")) {
    uint32_t t0 = (uint32_t)strtoul(getenv("ST_TOK0"), 0, 0);
    strategy_test_set_token(t0); gold.set_next_token(t0);
    if (vec) fprintf(vec, "N %08x\n", t0);
  }
  for (long n = 0; n < N; n++) {
    tb.ev = n;
    uint64_t step = qlat ? 640 : (tb.p(0.01) ? tb.r(30000000) : 50 + tb.r(40000));
    // ST_BURST=1 (vectors for the RTL stress mode): the time moves only every 6th event, so runs of events share one
    // now and the RTL TB can feed them back to back (it changes now_ns only when the core is idle)
    if (burst && n >= (long)setup.size() && n % 6) step = 0;
    {  // review block: a fresh 1 ms rate window before the writes that must fire (FV, KILL 0, MAXPOS 15)
      long rd = n - (long)setup.size() - 11;
      if (!qlat && (rd == 9 || rd == 20 || rd == 27)) step = 2000000;
    }
    for (size_t i = 0; i < tb.probes.size(); i++)  // land exactly on a timeout boundary when one is crossed
      if (tb.probes[i] > tb.now && tb.probes[i] <= tb.now + step) { step = tb.probes[i] - tb.now; break; }
    tb.now += step;
    for (size_t i = 0; i < tb.probes.size();)
      if (tb.probes[i] <= tb.now) tb.probes.erase(tb.probes.begin() + i); else i++;
    tb.rx += 4 + tb.r(1000);
    bool is_prm = false;
    prm_word pw = 0;
    in_word iw = 0;
    long dn = n - (long)setup.size();
    if (n < (long)setup.size()) { is_prm = true; pw = setup[n]; }
    else if (!qlat && dn < (long)ndir) {
      // Directed: a gap / epoch makes every top unknown, also for evaluations a parameter write triggers
      // (R3's integration case: gap with a 'Q' for symbol 1, then EDGE[0] = 4 must give 0x10/8 for symbol 0).
      auto quiet_q = [&](unsigned sym) {  // a 'Q' that meets no edge
        msg_t q = 0; unsigned k = sym % NSYM;
        setf<0, 1>(q, 'Q'); setf<1, 1>(q, 3); setf<4, 2>(q, sym);
        setf<8, 4>(q, tb.fv[k] - 100); setf<12, 4>(q, 10); setf<16, 4>(q, tb.fv[k] + 100); setf<20, 4>(q, 10);
        setf<24, 8>(q, tb.now);
        return q;
      };
      uint16_t one = IN_MD | IN_FIRST | IN_LAST;
      switch (dn) {
        case 0: iw = tb.word(quiet_q(0), one); break;
        case 1: iw = tb.word(quiet_q(1), one); break;
        case 2: iw = tb.word(quiet_q(1), one | IN_GAP); break;                  // gap, 'Q' for symbol 1
        case 3: is_prm = true; pw = tb.prm(P_EDGE, 0, 4); break;               // per-symbol write: sym 0 unknown
        case 4: is_prm = true; pw = tb.prm(P_RATE, 0, 3); break;               // global write: 0, 2, 3 unknown
        case 5: iw = tb.word(quiet_q(0), one); break;
        case 6: iw = tb.word(quiet_q(2), one | IN_EPOCH); break;                // epoch change, 'Q' for symbol 2
        case 7: is_prm = true; pw = tb.prm(P_FV, 0, tb.fv[0]); break;          // sym 0 unknown again
        case 8: is_prm = true; pw = tb.prm(P_KILL, 0, 0); break;               // global write
        case 9: iw = tb.word(quiet_q(3), one | IN_GAP | IN_EPOCH); break;       // both, 'Q' for symbol 3
        case 10: is_prm = true; pw = tb.prm(P_ENABLE, 1, 1); break;           // sym 1 unknown now too
        default: {
          // review's sequences (#46): per-symbol state written by a param write and read in the same or the next
          // event. cross(s, q): a 'Q' whose ask crosses fv - edge; resp(s, t): a final response for s's last order.
          auto cross = [&](unsigned sym, uint32_t q) {
            msg_t m = 0; unsigned k = sym % NSYM;
            setf<0, 1>(m, 'Q'); setf<1, 1>(m, 2); setf<4, 2>(m, sym);
            setf<16, 4>(m, tb.fv[k] - tb.edge[k] - 1); setf<20, 4>(m, q); setf<24, 8>(m, tb.now);
            return m;
          };
          auto resp = [&](unsigned sym, unsigned type, uint32_t fillq, uint32_t leaves) {
            msg_t m = 0;
            setf<0, 1>(m, type); setf<1, 1>(m, type == 'C' ? 'I' : 'B'); setf<4, 2>(m, sym); setf<6, 2>(m, 100);
            setf<8, 4>(m, last_tok[sym]);
            if (type == 'E') { setf<2, 1>(m, 'R'); setf<12, 4>(m, tb.fv[sym] - tb.edge[sym] - 1); setf<16, 4>(m, fillq); setf<28, 4>(m, leaves); }
            else setf<16, 4>(m, leaves);
            return tb.word(m, IN_FIRST | IN_LAST);
          };
          switch (dn - 11) {
            // 1) MAXPOS small -> D_POS; the write's own evaluate fires clipped; large -> the next 'Q' fires
            case 0: is_prm = true; pw = tb.prm(P_MAXPOS, 2, 0); break;
            case 1: iw = tb.word(cross(2, 50), one); break;                       // D_POS (room 0)
            case 2: is_prm = true; pw = tb.prm(P_MAXPOS, 2, 5); break;            // fires qty 5 in its own evaluate
            case 3: iw = resp(2, 'C', 0, 5); break;
            case 4: is_prm = true; pw = tb.prm(P_MAXPOS, 2, 400); break;          // fires again (top still crossing)
            case 5: iw = resp(2, 'C', 0, last_qty[2]); break;
            case 6: iw = tb.word(cross(2, 50), one); break;                       // fires
            case 7: iw = resp(2, 'C', 0, last_qty[2]); break;
            // 2) FV / EDGE write that makes a resting top cross: fires in the write's own evaluate
            case 8: iw = tb.word(quiet_q(3), one); break;
            case 9: is_prm = true; pw = tb.prm(P_FV, 3, tb.fv[3] + 200); break;    // ask fv+100 now crosses: fires
            case 10: iw = resp(3, 'C', 0, last_qty[3]); break;
            case 11: is_prm = true; pw = tb.prm(P_EDGE, 3, 500); break;            // edge not met
            case 12: is_prm = true; pw = tb.prm(P_EDGE, 3, 2); break;              // fires
            case 13: iw = resp(3, 'C', 0, last_qty[3]); break;
            // 3) RATE 3, all 4 symbols crossing under KILL, then KILL 0 (new 1 ms window): 3 orders + one D_RATE
            case 14: is_prm = true; pw = tb.prm(P_KILL, 0, 1); break;
            case 15: case 16: case 17: case 18: iw = tb.word(cross(dn - 11 - 15, 50), one); break;
            case 19: is_prm = true; pw = tb.prm(P_RATE, 0, 3); break;
            case 20: is_prm = true; pw = tb.prm(P_KILL, 0, 0); break;             // the 4 unrolled evaluations
            case 21: iw = resp(1, 'C', 0, last_qty[1]); break;
            case 22: iw = resp(2, 'C', 0, last_qty[2]); break;
            // 4) fill, then MAXPOS, then 'Q': room after a fill
            case 23: iw = resp(0, 'E', 10, last_qty[0] - 10); break;              // pos0 = +10
            case 24: iw = resp(0, 'C', 0, last_qty[0] - 10); break;
            case 25: is_prm = true; pw = tb.prm(P_MAXPOS, 0, 10); break;          // room_b 0: D_POS
            case 26: iw = tb.word(cross(0, 50), one); break;                      // D_POS
            case 27: is_prm = true; pw = tb.prm(P_MAXPOS, 0, 15); break;          // room 5: fires qty 5
            case 28: iw = resp(0, 'C', 0, 5); break;
            case 29: is_prm = true; pw = tb.prm(P_MAXPOS, 0, 500); break;         // fires
            default: iw = resp(0, 'C', 0, last_qty[0]); break;
          }
        }
      }
    } else {
      // due exchange responses first, then queued MD, then a new event
      size_t due = tb.pend.size();
      for (size_t i = 0; i < tb.pend.size(); i++)
        if (tb.pend[i].due <= n) { due = i; break; }
      if (due < tb.pend.size()) {
        iw = tb.word(tb.pend[due].m, IN_FIRST | IN_LAST);
        tb.pend.erase(tb.pend.begin() + due);
      } else if (!mdq.empty()) {
        iw = mdq.front(); mdq.pop_front();
      } else if (!qlat && tb.p(0.06)) {
        is_prm = true; pw = tb.rand_prm();
      } else if (!qlat && tb.p(0.01)) {  // stray OE response (unknown token or symbol)
        msg_t m = 0; setf<0, 1>(m, "AECJZE"[tb.r(6)]); setf<4, 2>(m, tb.r(NSYM + 2)); setf<8, 4>(m, tb.r(1u << 31));
        setf<1, 1>(m, "BSBSx"[tb.r(5)]); setf<12, 4>(m, 90000 + tb.r(20000)); setf<16, 4>(m, 1 + tb.r(50));  // stray fill
        if (tb.p(0.2)) {  // extreme stray fill: the 64-bit position / edge sums wrap (two's complement)
          setf<12, 4>(m, tb.p(0.5) ? 0u : 0xFFFFFFFFu); setf<16, 4>(m, 0xFFFFFFFFu - tb.r(3));
        }
        iw = tb.word(m, IN_FIRST | IN_LAST);
      } else {
        auto v = tb.md_dgram();
        iw = v[0];
        for (size_t i = 1; i < v.size(); i++) mdq.push_back(v[i]);
      }
    }

    while (tb.now >= ms_next) { ms++; ms_next += 1000000; }
    if (ms != tb.now / 1000000) { printf("now_ms %llu != floor(now_ns / 1e6) at event %ld\nTEST FAILED\n", (unsigned long long)ms, n); return 1; }
    if (is_prm) prm.write(pw); else in.write(iw);
    strategy(in, prm, ordq, lg, evq, tb.now, ms, &pos_o, &eb_o, &es_o, &n_to, &n_late, &n_unm
#ifdef ST_CTRL_HS
             , is_prm
#endif
    );
    std::vector<ord_word> dor; std::vector<log_word> dlg;
    uint32_t dev[9] = {};
    while (!ordq.empty()) dor.push_back(ordq.read());
    while (!lg.empty()) dlg.push_back(lg.read());
    while (!evq.empty()) { unsigned c = evq.read(); dev[c < 9 ? c : 0]++; }

    RefOut ro;
    if (is_prm) gold.param(pw, tb.now, ro); else gold.word(iw, tb.now, ro);
    if (vec) {  // ST_VEC: the event and the model's expected outputs, for the ap_ctrl_none RTL check (rtl/)
      if (is_prm) fprintf(vec, "P %s %s %s\n", hexw<64>(tb.now, 64).c_str(), hexw<64>(ms, 64).c_str(), hexw<48>(pw, 48).c_str());
      else fprintf(vec, "I %s %s %s\n", hexw<64>(tb.now, 64).c_str(), hexw<64>(ms, 64).c_str(), hexw<409>(iw, 400).c_str());
      for (auto& o : ro.orders) fprintf(vec, "O %s\n", hexw<298>(o, 289).c_str());
      for (auto& l : ro.log) fprintf(vec, "L %s\n", hexw<512>(l, 512).c_str());
      fprintf(vec, "V");
      for (int c = 1; c < 9; c++) fprintf(vec, " %x", ro.ev_count[c]);
      const tr::Strategy& M0 = gold.model();
      ap_uint<128> po = 0; ap_uint<256> b = 0, e = 0;
      for (int k = 0; k < NSYM; k++) {
        po(32 * k + 31, 32 * k) = (uint32_t)(int32_t)M0.position(k);
        b(64 * k + 63, 64 * k) = (uint64_t)M0.edge_buy(k); e(64 * k + 63, 64 * k) = (uint64_t)M0.edge_sell(k);
      }
      fprintf(vec, "\nS %s %s %s %08x %08x %08x\nX\n", hexw<128>(po, 128).c_str(), hexw<256>(b, 256).c_str(),
              hexw<256>(e, 256).c_str(), M0.stats().timeouts, M0.stats().late, M0.stats().unmatched);
    }
    bool ok = cmp<298>("orders", n, dor, ro.orders) & cmp<512>("log", n, dlg, ro.log);
    for (int c = 0; c < 9; c++)
      if (dev[c] != ro.ev_count[c]) { printf("MISMATCH at event %ld: ev code %d x%u, model x%u\n", n, c, dev[c], ro.ev_count[c]); ok = false; }
    // aux = the triggering input's rx_ts_cycles[31:0] (auxv 1) for an order from a market input, 0 / auxv 0 for one
    // from a parameter write (checked against what the TB put in the tag, not against the model)
    for (auto& o : dor) {
      bool want_v = !is_prm;
      uint32_t want_aux = is_prm ? 0u : (uint32_t)iw(351, 320);  // rx_ts_cycles[31:0] as the TB packed it (tag[95:64])
      if ((bool)o[288] != want_v || (uint32_t)o(287, 256) != want_aux) {
        printf("MISMATCH at event %ld: order aux %08x auxv %d, the input's rx_ts[31:0] %08x\n", n, (unsigned)o(287, 256),
               (int)o[288], want_aux);
        ok = false;
      }
    }
    const tr::Strategy& M = gold.model();
    for (int k = 0; k < NSYM; k++) {
      if ((uint32_t)pos_o(32 * k + 31, 32 * k) != (uint32_t)(int32_t)M.position(k) ||
          (int64_t)(uint64_t)eb_o(64 * k + 63, 64 * k) != M.edge_buy(k) ||
          (int64_t)(uint64_t)es_o(64 * k + 63, 64 * k) != M.edge_sell(k)) {
        printf("MISMATCH at event %ld: pos/edge of symbol %d: dut pos %d eb %lld es %lld, model pos %d eb %lld es %lld\n", n, k,
               (int)(uint32_t)pos_o(32 * k + 31, 32 * k), (long long)(uint64_t)eb_o(64 * k + 63, 64 * k),
               (long long)(uint64_t)es_o(64 * k + 63, 64 * k), (int)M.position(k), (long long)M.edge_buy(k),
               (long long)M.edge_sell(k));
        ok = false;
      }
    }
    if ((uint32_t)n_to != M.stats().timeouts || (uint32_t)n_late != M.stats().late || (uint32_t)n_unm != M.stats().unmatched) {
      printf("MISMATCH at event %ld: counters %u/%u/%u, model %u/%u/%u\n", n, (unsigned)n_to, (unsigned)n_late,
             (unsigned)n_unm, M.stats().timeouts, M.stats().late, M.stats().unmatched);
      ok = false;
    }
    if (!ok) {
      printf("event %ld (%s): %s\nTEST FAILED\n", n, is_prm ? "param" : "input",
             is_prm ? hex(ap_uint<512>(pw), 6).c_str() : hex(ap_uint<512>(iw), 50).c_str());
      return 1;
    }
    if (getenv("ST_DIRDBG") && n - (long)setup.size() < (long)ndir) {  // directed block: what each event did
      printf("dir %ld:%s", n - (long)setup.size(), is_prm ? " P" : " I");
      for (auto& x : ro.log) if ((unsigned)x(79, 72) == 0x10) printf(" dec%u/s%u", (unsigned)x(111, 96), (unsigned)x(199, 192));
      for (int c = 1; c < 9; c++) if (ro.ev_count[c]) printf(" ev%dx%u", c, ro.ev_count[c]);
      printf(" orders %zu\n", ro.orders.size());
    }
    for (auto& o : ro.orders) {
      unsigned osym = (unsigned)o(47, 32);
      if (osym < (unsigned)NSYM) { last_tok[osym] = (uint32_t)o(95, 64); last_qty[osym] = (uint32_t)o(159, 128); }
      if (n - (long)setup.size() >= 11 && n - (long)setup.size() < (long)ndir) { st["directed orders"]++; continue; }
      tb.answer(o); st["orders"]++;
    }
    for (auto& x : ro.log) st["log " + std::to_string((unsigned)x(79, 72)) + "/" + std::to_string((unsigned)x(111, 96))]++;
    for (int c = 1; c < 9; c++) st["ev " + std::to_string(c)] += ro.ev_count[c];
  }
  printf("%ld events, seed %llu, now0 %llu%s\n", N, (unsigned long long)seed, (unsigned long long)now0,
         qlat ? ", latency mode" : "");
  for (auto& kv : st) printf("  %-12s %ld\n", kv.first.c_str(), kv.second);
  if (vec) fclose(vec);
  printf("reference: tr::Strategy (k7_trader/model), bit-exact\nTEST PASSED\n");
  return 0;
}
