// simcheck.cpp - system-level summary and invariant checker for trading-sim logs (64-byte records, protocol.md
// "Logging"). It reads any mix of exchange (component 1), trader (2) and client (3) logs - from exsim / trsim / oec or,
// unchanged, from exlog / trlog on the FPGAs - and prints fills, positions, realised edge, counters, latency
// distributions and every invariant. Exit 0 = all invariants hold, 1 = at least one violation, 2 = usage / I/O.
//
//   simcheck [--trader-port 9200] [--t2t-scale 1.0] [--stall-ms 10] [--max-violations 20] [--json FILE] [--expect FILE] LOG...
//
// --expect FILE (scenarios): lines `check "NAME" RANGE|any` and `metric NAME RANGE`, RANGE = N, MIN.., ..MAX or
// MIN..MAX; '#' comments. With it, a run passes when every listed range holds and every check NOT listed has 0
// violations (a listed check may have the count in its range). Metric names: see `simcheck --list-metrics`.
//
// --stall-ms N (default 10; 0 = off; default off when --t2t-scale is not 1, i.e. FPGA logs, where each card has its
// own clock; pass 0 yourself whenever ANY log is from a card, e.g. exlog + trsim): a stretch of more than N ms in
// which NO log has a record (within the time range all logs cover) is a host stall (VM / container freeze): in a
// sim exsim alone logs a snapshot every 1 ms. A trader timeout (0x30/3)
// counts as trader.timeouts_stall only if (a) its order's response did arrive, late (0x30/4, same token), and (b)
// that response latency minus the stall time inside it is <= the ack timeout in force (without the freeze it
// would not have timed out). Every other timeout, a lost order or response included, is trader.timeouts_real.
// --t2t-scale converts the trader's tick-to-trade aux to ns: 1.0 for trsim (it logs ns), `k7` = 6.4 for the K7 (it
// logs counted cycles of its gated clock, 156.25 M per second, so ns = cycles * 32 / 5).
#include <algorithm>
#include <cstdarg>
#include <cinttypes>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <set>
#include <unistd.h>
#include <string>
#include <vector>

#include "../ku5p_exchange/include/trading_proto.h"

namespace {

using Rec = tp::LogRecord;

// ---- small helpers ----
template <class T>
T get(const uint8_t* p) { T v; std::memcpy(&v, p, sizeof v); return v; }
tp::Msg msg_of(const Rec& r) { tp::Msg m; std::memcpy(m.raw, r.msg, 32); return m; }
tp::Header hdr_of(const Rec& r) { tp::Header h; std::memcpy(&h, r.msg, sizeof h); return h; }

struct Dist {
  std::vector<double> v;
  void add(double x) { v.push_back(x); }
  std::string str(const char* unit) {
    if (v.empty()) return "n 0";
    std::sort(v.begin(), v.end());
    auto q = [&](double p) { return v[std::min(v.size() - 1, size_t(p * double(v.size())))]; };
    char b[200];
    std::snprintf(b, sizeof b, "n %zu  min %.0f  p50 %.0f  p90 %.0f  p99 %.0f  max %.0f %s", v.size(), v.front(), q(0.5),
                  q(0.9), q(0.99), v.back(), unit);
    return b;
  }
};

struct Violations {
  int max_print = 20;
  std::map<std::string, uint64_t> count;
  void add(const std::string& what, const char* fmt, ...) __attribute__((format(printf, 3, 4))) {
    if (++count[what] <= uint64_t(max_print)) {
      va_list ap;
      va_start(ap, fmt);
      std::printf("  VIOLATION %s: ", what.c_str());
      std::vprintf(fmt, ap);
      std::printf("\n");
      va_end(ap);
    }
  }
  uint64_t total() const { uint64_t t = 0; for (auto& kv : count) t += kv.second; return t; }
};
Violations V;

struct File {
  std::string path;
  std::vector<Rec> recs;
  int comp = 0;
};

// ---- L3 book replica (from the exchange's MD out, independent of every model) ----
struct Book {
  struct O { uint8_t side; uint16_t sym; uint32_t px, qty; };
  std::map<uint32_t, O> ords;
  std::map<uint32_t, uint64_t> lv[tp::kNumSymbols][2];  // [sym][0 bid / 1 ask] price -> qty
  static uint32_t sat(uint64_t q) { return q > 0xFFFFFFFFull ? 0xFFFFFFFFu : uint32_t(q); }
  bool apply(const tp::Msg& m, std::string& err) {
    char e[160];
    if (m.type == tp::kMdAdd) {
      const auto& a = m.md_add;
      if (a.symbol >= tp::kNumSymbols || ords.count(a.order_ref)) { std::snprintf(e, sizeof e, "bad MD A ref %08x", a.order_ref); err = e; return false; }
      ords[a.order_ref] = {a.side, a.symbol, a.price, a.qty};
      lv[a.symbol][a.side == tp::kSell][a.price] += a.qty;
    } else if (m.type == tp::kMdExec || m.type == tp::kMdCancel) {
      const uint32_t ref = m.type == tp::kMdExec ? m.md_exec.order_ref : m.md_cancel.order_ref;
      const uint32_t q = m.type == tp::kMdExec ? m.md_exec.qty : m.md_cancel.canceled;
      auto it = ords.find(ref);
      if (it == ords.end() || q == 0 || q > it->second.qty) { std::snprintf(e, sizeof e, "MD %c for ref %08x qty %u not in the book", m.type, ref, q); err = e; return false; }
      auto& L = lv[it->second.sym][it->second.side == tp::kSell];
      auto l = L.find(it->second.px);
      if ((l->second -= q) == 0) L.erase(l);
      if ((it->second.qty -= q) == 0) ords.erase(it);
    } else if (m.type == tp::kMdTop) {
      const auto& q = m.md_top;
      if (q.symbol >= tp::kNumSymbols) { err = "Q symbol"; return false; }
      auto& B = lv[q.symbol][0];
      auto& A = lv[q.symbol][1];
      uint8_t f = uint8_t((B.empty() ? 0 : 1) | (A.empty() ? 0 : 2));
      uint32_t bp = B.empty() ? 0 : B.rbegin()->first, bq = B.empty() ? 0 : sat(B.rbegin()->second);
      uint32_t ap = A.empty() ? 0 : A.begin()->first, aq = A.empty() ? 0 : sat(A.begin()->second);
      if (f != q.flags || bp != q.bid_px || bq != q.bid_qty || ap != q.ask_px || aq != q.ask_qty) {
        std::snprintf(e, sizeof e, "Q sym %u f%u %u x%u / %u x%u, L3 book f%u %u x%u / %u x%u", q.symbol, q.flags, q.bid_px,
                      q.bid_qty, q.ask_px, q.ask_qty, f, bp, bq, ap, aq);
        err = e;
        return false;
      }
    }
    return true;
  }
};

bool crossed(const tp::MdTop& q) { return (q.flags & 3) == 3 && q.bid_px >= q.ask_px; }

void check_log_seq(const File& f) {
  uint64_t gaps = 0, lost = 0;
  for (size_t i = 1; i < f.recs.size(); i++) {
    const uint32_t a = f.recs[i - 1].log_seq, b = f.recs[i].log_seq;
    if (b != a + 1) { gaps++; lost += b > a ? b - a - 1 : 0; }
  }
  if (gaps) V.add("log records lost", "%s: %" PRIu64 " log_seq gaps, %" PRIu64 " records missing", f.path.c_str(), gaps, lost);
}

}  // namespace

int main(int argc, char** argv) {
  uint16_t trader_port = tp::kTraderSrcPort;
  double t2t_scale = 1.0;
  std::string json, expect;
  double stall_ms = -1;  // -1: default (10, or 0 for FPGA logs)
  bool list_metrics = false;
  std::vector<File> files;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i];
    auto val = [&]() -> std::string { if (i + 1 >= argc) { std::fprintf(stderr, "%s needs a value\n", a.c_str()); std::exit(2); } return argv[++i]; };
    if (a == "--trader-port") trader_port = uint16_t(std::strtoul(val().c_str(), nullptr, 0));
    else if (a == "--t2t-scale") { std::string v = val(); t2t_scale = v == "k7" ? 32.0 / 5.0 : std::strtod(v.c_str(), nullptr); }
    else if (a == "--max-violations") V.max_print = std::atoi(val().c_str());
    else if (a == "--json") json = val();
    else if (a == "--stall-ms") stall_ms = std::strtod(val().c_str(), nullptr);
    else if (a == "--expect") expect = val();
    else if (a == "--list-metrics") list_metrics = true;
    else if (a[0] == '-') { std::fprintf(stderr, "usage: simcheck [--trader-port P] [--t2t-scale F] [--stall-ms N] [--max-violations N] [--json FILE] [--expect FILE] LOG...\n"); return 2; }
    else files.push_back({a, {}, 0});
  }
  if (stall_ms < 0) stall_ms = t2t_scale == 1.0 ? 10 : 0;
  if (files.empty() && !list_metrics) { std::fprintf(stderr, "simcheck: no logs\n"); return 2; }
  for (auto& f : files) {
    FILE* fp = std::fopen(f.path.c_str(), "rb");
    if (!fp) { std::perror(f.path.c_str()); return 2; }
    Rec r;
    std::map<int, size_t> comps;
    while (std::fread(&r, sizeof r, 1, fp) == 1) { f.recs.push_back(r); comps[r.component]++; }
    std::fclose(fp);
    size_t best = 0;
    for (auto& kv : comps) if (kv.second > best) { best = kv.second; f.comp = kv.first; }
    if (comps.size() > 1) V.add("mixed components", "%s holds records of %zu components", f.path.c_str(), comps.size());
  }
  int saved_stdout = -1;
  if (list_metrics) { std::fflush(stdout); saved_stdout = dup(1); if (!std::freopen("/dev/null", "w", stdout)) return 2; }
  std::printf("simcheck: %zu logs\n", files.size());
  for (auto& f : files) std::printf("  %-40s component %d, %zu records\n", f.path.c_str(), f.comp, f.recs.size());
  std::printf("\nchecks (violations are printed as found)\n");
  for (auto& f : files) check_log_seq(f);

  // ================= OE response order (protocol.md "Order entry: exchange -> client") =================
  // Responses to different symbols may interleave on one session; per token and per symbol the order must hold.
  // Streams: the exchange's OE-out copies per destination peer (send order = session seq order), and each trader /
  // client log's OE-in records (receive order). Per stream:
  //  "OE token order": per (session, symbol, token) (tokens are unique per session, protocol.md), the first response is 'A' / 'J' (to an 'O') or 'C' 'U' / 'J' (to an 'X'); 'E' and
  //    'C' 'I'/'K' only after the token's 'A' (an 'A' arriving while the token is open = it came after its 'E'; a
  //    token whose first record is an 'E' / 'C' is taken as opened before the log started); nothing after its final
  //    ('J', 'C', 'E' with leaves 0) until a new first response (a token reused, e.g. the K7 after a shell reset);
  //    'E' leaves strictly decreasing.
  //  "OE symbol order": per symbol, the tokens of first responses ('A' / 'J' / 'C' 'U') increase (the session's
  //    inputs are answered in input order per symbol; a token restart starts afresh, printed as a note: a drop of more
  //    than 1024 to a token < 1024 (the K7 after a shell reset) or by more than 2^24 (a restarted oec's new base)), and on
  //    the exchange stream the 'E' match ids do not decrease (equal: a self-cross; reset at a CLEAR).
  // Not checkable from logs: a resting-order 'E' (liquidity 'A', caused by another session's input) overtaking the
  // same session's own later 'A' on that symbol; tb_model covers it against the golden model.
  {
    struct TokSt { int st = 0; uint32_t leaves = 0; bool no_a = false; };  // st 0 none, 1 open, 2 final; no_a: opened by an 'E'/'C'
    struct Stream { std::map<uint64_t, TokSt> tok; std::map<uint16_t, uint32_t> last_first, last_match, last_match_tok; std::map<uint16_t, uint8_t> last_match_liq; uint32_t last_any = 0; };
    auto feed = [&](Stream& S, const tp::Msg& m, const char* where, bool exch) {
      uint16_t sym; uint32_t token; std::memcpy(&sym, m.raw + 4, 2); std::memcpy(&token, m.raw + 8, 4);
      const char t = char(m.type);
      const bool cu = t == tp::kCanceled && m.canceled.reason == 'U';
      const bool firstr = t == tp::kAccepted || t == tp::kRejected || cu;
      if (t == tp::kCanceled && m.canceled.reason == 'V') return;  // the K7 shell's synthetic cancel, not the exchange's
      TokSt& k = S.tok[uint64_t(sym) << 32 | token];  // per (session, symbol, token)
      if (firstr) {
        if (k.st == 1 || k.no_a) V.add("OE token order", "%s: token %u: '%c' after its %s", where, token, t, k.no_a ? "'E' / 'C' (its first response came later)" : "first response, while open");
        k.no_a = false;
        k.st = t == tp::kAccepted ? 1 : 2;
        if (t == tp::kAccepted) k.leaves = m.accepted.qty;
        // a 'J' 'T' (unknown message type: its symbol field means nothing) may come from another engine than its
        // symbol field's and cross that symbol's responses (protocol.md): no symbol-order check for it. 'S' and 'R'
        // are answered by the engine of their own symbol field, in that symbol's order: checked.
        if (t == tp::kRejected && m.rejected.reason == 'T') return;
        // a token restart: a drop of more than 1024 to either a small token (< 1024: the K7 restarts at 1 after a shell
        // reset) or by more than 2^24 (a restarted oec's new clock-based base, when it wraps). Anything else going back
        // is an order error.
        if (uint64_t(token) + 1024 < S.last_any && (token < 1024 || uint64_t(token) + (1u << 24) < S.last_any)) {
          std::printf("  note: %s: token restart assumed (token %u after %u): symbol order starts afresh\n", where, token, S.last_any);
          S.last_first.clear();
        }
        S.last_any = token;
        auto it = S.last_first.find(sym);
        if (it != S.last_first.end() && token <= it->second)
          V.add("OE symbol order", "%s: sym %u: first response for token %u after token %u", where, sym, token, it->second);
        S.last_first[sym] = token;
      } else if (t == tp::kExecuted || t == tp::kCanceled) {
        if (k.st == 0) { k.st = 1; k.leaves = ~0u; k.no_a = true; }  // first seen mid-life (the log started after its 'A'): open
        else if (k.st != 1) { V.add("OE token order", "%s: token %u: '%c' after its final response", where, token, t); return; }
        if (t == tp::kExecuted) {
          const auto& e = m.executed;
          if (e.leaves >= k.leaves) V.add("OE token order", "%s: token %u: 'E' leaves %u not below %u", where, token, e.leaves, k.leaves);
          k.leaves = e.leaves;
          if (e.leaves == 0) k.st = 2;
          if (exch) {
            auto it = S.last_match.find(sym);
            // equal: a self-cross, both 'E's of one match to this session: two different tokens, resting ('A') first,
            // then the aggressor ('R'), in protocol.md's order
            if (it != S.last_match.end() && (e.match_id < it->second ||
                (e.match_id == it->second && (token == S.last_match_tok[sym] || S.last_match_liq[sym] != tp::kLiqAdded || e.liquidity == tp::kLiqAdded))))
              V.add("OE symbol order", "%s: sym %u: 'E' match %u after match %u", where, sym, e.match_id, it->second);
            S.last_match[sym] = e.match_id;  S.last_match_tok[sym] = token;  S.last_match_liq[sym] = e.liquidity;
          }
        } else k.st = 2;
      }
    };
    for (auto& f : files) {
      if (f.comp == tp::kCompExchange) {
        std::map<uint64_t, Stream> peers;
        for (auto& r : f.recs) {
          if (r.kind == tp::kLogState && r.code == 1) for (auto& kv : peers) kv.second.last_match.clear();  // CLEAR: new epoch
          if (r.kind != tp::kLogOeOut) continue;
          char where[64]; std::snprintf(where, sizeof where, "exchange to %u", r.peer_port);
          feed(peers[uint64_t(r.peer_ip) << 16 | r.peer_port], msg_of(r), where, true);
        }
      } else if (f.comp == tp::kCompTrader || f.comp == tp::kCompClient) {
        Stream S;
        for (auto& r : f.recs) if (r.kind == tp::kLogOeIn) feed(S, msg_of(r), f.path.c_str(), false);
      }
    }
  }

  // ================= exchange =================
  struct XFill { uint32_t ref, match, qty, price; uint8_t side; uint16_t sym; };
  std::vector<XFill> ex_to_trader;
  std::map<uint64_t, int> ex_match_a, ex_match_r, ex_match_md;  // (epoch << 32 | match id) -> count
  std::map<uint64_t, uint64_t> ex_match_qp, ex_match_oe_qp;      // qty << 32 | price of the MD 'E' / the OE 'E's
  uint32_t ex_stats[8] = {}, ex_epochs = 0;
  bool have_ex = false, have_ex_stats = false;
  std::map<char, uint64_t> ex_rej;
  uint64_t ex_md_msgs = 0, ex_q = 0, ex_crossed = 0, ex_oe_in = 0;
  std::map<uint32_t, uint64_t> ex_fault;
  uint64_t ex_band_set = 0, ex_band_ignored = 0, ex_halts = 0;
  Dist ex_lat;
  for (auto& f : files) {
    if (f.comp != tp::kCompExchange) continue;
    have_ex = true;
    Book book;
    uint32_t epoch = 1, md_expect = 0;
    bool md_sync = false;
    uint8_t md_epoch = 0;
    int last_md_dgram = -1;
    std::map<uint64_t, std::pair<uint64_t, uint16_t>> pending_in;  // peer (ip << 16 | port) -> (ts, dgram id) of its last OE input header
    for (auto& r : f.recs) {
      if (r.kind == tp::kLogHdr) {
        const tp::Header h = hdr_of(r);
        const uint64_t peer = uint64_t(r.peer_ip) << 16 | r.peer_port;
        if (h.magic == tp::kMagicOE && r.code == 1) { pending_in[peer] = {r.ts, r.dgram_id}; ex_oe_in++; }
        if (h.magic == tp::kMagicOE && r.code == 2) {
          // the first output datagram to that peer CREATED after the input: its dgram id is later (mod 2^16). One
          // created before it (e.g. a fill to a resting order, sent while the input came in) is no response to it.
          auto it = pending_in.find(peer);
          if (it != pending_in.end() && uint16_t(r.dgram_id - it->second.second) - 1u < 0x7FFFu) {
            ex_lat.add(double(r.ts - it->second.first));
            pending_in.erase(it);
          }
        }
        if (h.magic == tp::kMagicMD && r.code == 2 && int(r.dgram_id) != last_md_dgram) {  // one check per datagram
          last_md_dgram = r.dgram_id;
          const bool snap = h.flags & tp::kFlagSnapshot;
          if (!md_sync) { md_sync = true; md_epoch = h.epoch; md_expect = h.seq; }
          if (h.epoch != md_epoch) {
            md_epoch = h.epoch;
            if (h.seq != 1) V.add("exchange MD seq", "epoch %u starts at seq %u", h.epoch, h.seq);
            md_expect = h.seq;
          }
          if (h.seq != md_expect) V.add("exchange MD seq", "datagram seq %u, expected %u%s", h.seq, md_expect, snap ? " (snapshot)" : "");
          md_expect = snap ? h.seq : h.seq + h.count;
        }
        continue;
      }
      if (r.kind == tp::kLogMdOut) {
        const tp::Msg m = msg_of(r);
        ex_md_msgs++;
        std::string err;
        if (!book.apply(m, err)) V.add("exchange MD vs L3 replay", "%s (log_seq %u)", err.c_str(), r.log_seq);
        if (m.type == tp::kMdTop) {
          ex_q++;
          if (crossed(m.md_top)) { ex_crossed++; V.add("crossed book", "exchange Q sym %u bid %u >= ask %u", m.md_top.symbol, m.md_top.bid_px, m.md_top.ask_px); }
        }
        if (m.type == tp::kMdExec) {
          const uint64_t k = uint64_t(epoch) << 32 | m.md_exec.match_id;
          ex_match_md[k]++;
          ex_match_qp[k] = uint64_t(m.md_exec.qty) << 32 | m.md_exec.price;
        }
        continue;
      }
      if (r.kind == tp::kLogOeOut) {
        const tp::Msg m = msg_of(r);
        if (m.type == tp::kRejected) ex_rej[char(m.rejected.reason)]++;
        if (m.type == tp::kExecuted) {
          const auto& e = m.executed;
          const uint64_t k = uint64_t(epoch) << 32 | e.match_id;
          (e.liquidity == tp::kLiqAdded ? ex_match_a : ex_match_r)[k]++;
          const uint64_t qp = uint64_t(e.qty) << 32 | e.price;
          auto it = ex_match_oe_qp.find(k);
          if (it == ex_match_oe_qp.end()) ex_match_oe_qp[k] = qp;
          else if (it->second != qp) V.add("fill consistency", "match %u: the two OE E differ (%u@%u)", e.match_id, e.qty, e.price);
          if (r.peer_port == trader_port) ex_to_trader.push_back({e.order_ref, e.match_id, e.qty, e.price, e.side, e.symbol});
        }
        continue;
      }
      if (r.kind == tp::kLogState && r.code == 1) {  // engine CLEAR done: the book must be empty, a new epoch starts
        if (!book.ords.empty()) V.add("exchange CLEAR", "%zu orders left in the L3 replay after CLEAR", book.ords.size());
        epoch++;
        ex_epochs++;
      }
      if (r.kind == tp::kLogError && r.code == 0x0130) {  // exsim test fault: a violation unless the scenario expects it
        ex_fault[r.aux]++;
        V.add("test faults injected", "exsim injected a test fault (aux %u: 1 OE drop, 2 OE delay, 3 MD drop)", r.aux);
      }
      if (r.kind == tp::kLogState && r.code == 2) ex_band_set++;            // engine: band base applied
      if (r.kind == tp::kLogState && r.code == 3) ex_halts++;               // engine: halt changed
      if (r.kind == tp::kLogError && r.code == 1) ex_band_ignored++;        // engine: band write ignored
      if (r.kind == tp::kLogError && r.code >= 0x0110 && r.code <= 0x0117)
        V.add("exchange transport drop", "code 0x%04x from port %u", r.code, r.peer_port);
      if (r.kind == tp::kLogStats && r.code == 1) { std::memcpy(ex_stats, r.msg, sizeof ex_stats); have_ex_stats = true; }
    }
  }
  uint64_t ex_fills = 0;
  for (auto& kv : ex_match_md) {
    ex_fills++;
    const int a = ex_match_a[kv.first], rr = ex_match_r[kv.first];
    if (ex_match_oe_qp.count(kv.first) && ex_match_oe_qp[kv.first] != ex_match_qp[kv.first])
      V.add("fill consistency", "match %u: OE E and MD E differ in qty/price", uint32_t(kv.first));
    if (kv.second != 1 || a != 1 || rr != 1)
      V.add("fill consistency", "epoch %u match %u: %d MD E, %d resting E, %d aggressor E (want 1/1/1)",
            uint32_t(kv.first >> 32), uint32_t(kv.first), kv.second, a, rr);
  }
  for (auto& kv : ex_match_a)
    if (!ex_match_md.count(kv.first)) V.add("fill consistency", "match %u has an OE E but no MD E", uint32_t(kv.first));

  // ================= trader =================
  bool have_tr = false;
  int64_t tr_pos[tp::kNumSymbols] = {}, tr_maxabs[tp::kNumSymbols] = {};
  uint32_t tr_maxpos[tp::kNumSymbols] = {};
  int64_t slack[tp::kNumSymbols] = {};
  int64_t edge_b[tp::kNumSymbols] = {}, edge_s[tp::kNumSymbols] = {};
  uint64_t tr_orders = 0, tr_fills = 0, tr_fill_qty = 0, tr_md_gap = 0, tr_oe_dup = 0, tr_oe_gap = 0, tr_late = 0, tr_unm = 0,
           tr_timeouts = 0, tr_crossed = 0, tr_dec_records = 0, tr_rejects = 0;
  // K7 FCS speculation (k7_trader README "FCS speculation"): 0x30/0x0121 a speculative MD datagram rolled back,
  // 0x30/0x0122 an order that depended on one, dropped or killed on the wire (never seen by the exchange; the
  // shell gives the core a synthetic 'C', reason 'V', logged as OE in under a header record of code 3; a killed
// order's 0x02 copy stays: it counts as an order and for the rate check, not for tick-to-trade). Counted,
  // not violations: the failed datagram itself is (its 0x011B / 0x0112 / 0x011D record, "trader transport drop").
  uint64_t tr_spec_rb = 0, tr_spec_ab = 0;
  uint64_t tr_ack_ns = 1000000;
  struct Timeout { uint64_t ts, ack, sent; uint32_t token; };  // sent = order send ts, 0 if not seen
  std::vector<Timeout> tr_timeout_at;
  std::vector<std::pair<uint32_t, uint64_t>> tr_late_at;  // (token, ts) of each late response (0x30/4)
  uint32_t tr_stats[8] = {}, tr_dec[8] = {};
  bool have_tr_dec = false;
  Dist t2t, rtt;
  std::map<std::pair<uint32_t, uint32_t>, int> tr_seen;  // (order ref, match id) -> times received
  std::multiset<std::pair<uint32_t, uint32_t>> tr_fills_set;
  for (auto& f : files) {
    if (f.comp != tp::kCompTrader) continue;
    have_tr = true;
    // Pre-pass. (1) The output header record (0x05/2) of each datagram, by dgram id. The id is 16 bits and wraps
    // after 65536 datagrams, and the order of a datagram's two records differs: trsim logs the header first, the K7
    // (tr_tx) the OE-out copy first. So an OE-out copy is paired with the header record of its id that is NEAREST
    // in the file, before or after; the same id's previous / next use is >= 65535 datagrams (and as many header
    // records) away, so a candidate more than kHdrReach records away is not this datagram's (no header logged).
    // (2) Each fired 0x10 record, by token, in file order (the k-th order of a token pairs with its k-th): its ts and
    // the ts of its trigger, the MD-in 'Q' record of the order's symbol in the record's datagram (the K7 core
    // wrapper and trsim put the dgram id of the input being processed into the core's records). With several such
    // 'Q's the earliest is taken; it was popped no later than the trigger, so it stays a lower bound.
    // (3) For an order fired by a parameter write (no t2t): the register-write record (0x20/0x0100) of the
    // parameter whose core record (0x20/1, or 0x30/2 bad param) last precedes the 0x10 record: the shell logs the
    // write as it queues the parameter for the core, so it is no later than the core's pop. With several writes of
    // that parameter, the latest one at or before the 0x10 record.
    constexpr size_t kHdrReach = 32768, kTrigReach = 512;
    std::vector<std::vector<size_t>> hdr_out_at(65536);   // dgram id -> indices of 0x05/2 records
    struct Fired { uint64_t ts, trig, ptrig; uint32_t pkey; };  // trig / ptrig 0: not found; pkey: last param
    std::map<uint32_t, std::vector<Fired>> fired;         // token -> its 0x10/1 records
    std::map<uint32_t, std::vector<uint64_t>> reg_wr;     // param key (id << 16 | sym) -> ts of its BAR0 writes
    auto reg_key = [](uint32_t off) -> uint32_t {         // BAR0 offset -> param key; ~0: not a core parameter
      if (off == 0xE10 || off == 0xE14 || off == 0xE18) return (16 + (off - 0xE10) / 4) << 16;  // kill, user, rate
      if (off == 0xE3C) return 19u << 16;                                                       // ack timeout
      if (off >= 0xE40 && off < 0xEC0 && (off & 3) == 0) return ((off - 0xE40) % 0x20 / 4 + 1) << 16 | (off - 0xE40) / 0x20;
      return ~0u;
    };
    uint32_t last_param = ~0u;
    std::set<uint32_t> killed;  // tokens of orders killed on the wire (0x30/0x0122 aux 2): no t2t sample
    for (size_t i = 0; i < f.recs.size(); i++) {
      const Rec& r = f.recs[i];
      if (r.kind == tp::kLogError && r.code == 0x0122 && (r.aux & 0xFFFF) == 2) killed.insert(msg_of(r).enter.token);
      if (r.kind == tp::kLogHdr && r.code == 2) hdr_out_at[r.dgram_id].push_back(i);
      if (r.kind == tp::kLogState && r.code == 0x0100 && reg_key(r.peer_ip) != ~0u) reg_wr[reg_key(r.peer_ip)].push_back(r.ts);
      if ((r.kind == tp::kLogState && r.code == 1) || (r.kind == tp::kLogError && r.code == 2))
        last_param = r.peer_ip << 16 | (r.peer_ip < 16 ? r.peer_port : 0u);
      if (r.kind == tp::kLogDecision && r.code == 1) {
        const tp::Msg o = msg_of(r);
        uint64_t trig = 0;
        for (size_t k = i, n = 0; k-- > 0 && n < kTrigReach; n++) {
          const Rec& q = f.recs[k];
          if (q.kind != tp::kLogMdIn || q.dgram_id != r.dgram_id || q.ts > r.ts) continue;
          const tp::Msg m = msg_of(q);
          if (m.type == tp::kMdTop && m.md_top.symbol == o.enter.symbol) trig = q.ts;  // walking back: ends at the earliest
        }
        fired[o.enter.token].push_back({r.ts, trig, 0, last_param});
      }
    }
    for (auto& kv : reg_wr) std::sort(kv.second.begin(), kv.second.end());
    for (auto& kv : fired)
      for (auto& d : kv.second) {
        auto w = reg_wr.find(d.pkey);
        if (w == reg_wr.end()) continue;
        auto it = std::upper_bound(w->second.begin(), w->second.end(), d.ts);
        if (it != w->second.begin()) d.ptrig = *(it - 1);
      }
    std::map<uint32_t, size_t> fired_used;
    auto send_ts = [&](size_t i) -> uint64_t {  // the datagram's send ts (its header record), else the copy's own
      const auto& v = hdr_out_at[f.recs[i].dgram_id];
      auto it = std::lower_bound(v.begin(), v.end(), i);
      size_t best = 0, dist = ~size_t(0);
      if (it != v.end()) { best = *it; dist = *it - i; }
      if (it != v.begin() && i - *(it - 1) < dist) { best = *(it - 1); dist = i - best; }
      return dist <= kHdrReach ? f.recs[best].ts : f.recs[i].ts;
    };
    std::map<uint32_t, std::pair<uint32_t, uint8_t>> tok;  // token -> (fv at order, side)
    std::map<uint32_t, uint64_t> tok_sent;
    uint32_t rate = 1;                      // trader rate param timeline (id 18), reset value 1
    tr_ack_ns = 1000000;                    // ack_timeout_us timeline (id 19), reset 1000 us
    struct Ord { uint64_t lo, hi; uint32_t rate, token; };  // decision time is in [lo, hi]; rate in force
    std::vector<Ord> ords;
    for (size_t ri = 0; ri < f.recs.size(); ri++) {
      const Rec& r = f.recs[ri];
      if (r.kind == tp::kLogHdr) continue;
      if (r.kind == tp::kLogDecision) {
        tr_dec_records++;
        if (r.code == 1) {
          const tp::Msg o = msg_of(r);
          tok[o.enter.token] = {r.peer_ip, o.enter.side};
        }
        continue;
      }
      if (r.kind == tp::kLogOeOut) {
        const tp::Msg o = msg_of(r);
        if (o.type != tp::kEnter) continue;
        tr_orders++;
        if (o.enter.tif != tp::kIoc) V.add("trader order", "token %u is not IOC", o.enter.token);
        // decision time bounds (see "trader rate" below): hi = its fired 0x10 record (written after the decision),
        // else this copy. lo = its trigger 'Q' record (stamped when the core was handed that message), else the
        // rx of the trigger's datagram = this ts - t2t (on the K7 the copy is stamped one cycle after its t2t is
        // taken and both ns values are floors, hence + 1 cycle + 1 ns). With no t2t (fired by a parameter
        // write): its register-write record and its trigger record if found, else the previous order's lo
        // (decisions come in order).
        uint64_t hi = r.ts, trig = 0, ptrig = 0;
        auto fr = fired.find(o.enter.token);
        if (fr != fired.end() && fired_used[o.enter.token] < fr->second.size()) {
          const Fired& d = fr->second[fired_used[o.enter.token]++];
          hi = std::min(hi, d.ts);
          trig = d.trig;
          ptrig = d.ptrig;
        }
        // The K7 core samples now_ms (an ap_none port) at least one cycle before it pops the message whose pop
        // stamps the trigger record (R3's soak: a trigger at ms + 0 decided in the previous ms), so a trigger or
        // register-write bound is moved one cycle (7 ns) earlier.
        constexpr uint64_t kLatchSlack = 7;
        uint64_t lo;
        if (r.aux) {
          const uint64_t back = uint64_t(std::ceil(double(r.aux + 1) * t2t_scale)) + 1;
          lo = std::min(hi, r.ts > back ? r.ts - back : 0);
          if (trig >= lo && trig <= hi) lo = std::max(lo, trig - std::min(trig, kLatchSlack));
        } else {
          lo = std::min(hi, ords.empty() ? 0 : ords.back().lo);
          if (ptrig >= lo && ptrig <= hi) lo = std::max(lo, ptrig - std::min(ptrig, kLatchSlack));
          if (trig >= lo && trig <= hi) lo = std::max(lo, trig - std::min(trig, kLatchSlack));  // whatever fired it
        }
        ords.push_back({lo, hi, rate, o.enter.token});
        if (r.aux && !killed.count(o.enter.token)) t2t.add(double(r.aux) * t2t_scale);
        tok_sent[o.enter.token] = send_ts(ri);
        continue;
      }
      if (r.kind == tp::kLogOeIn) {
        const tp::Msg m = msg_of(r);
        uint32_t token;
        std::memcpy(&token, m.raw + 8, 4);
        auto ts = tok_sent.find(token);
        const bool synth = m.type == tp::kCanceled && m.canceled.reason == 'V';  // the shell's, not the exchange's
        if (ts != tok_sent.end()) { if (!synth) rtt.add(double(r.ts - ts->second)); tok_sent.erase(ts); }
        if (m.type == tp::kRejected) tr_rejects++;
        if (m.type == tp::kExecuted) {
          const auto& e = m.executed;
          auto key = std::make_pair(e.order_ref, e.match_id);
          if (++tr_seen[key] > 1) V.add("duplicate-counted fill", "trader received ref %08x match %u twice", e.order_ref, e.match_id);
          tr_fills_set.insert(key);
          tr_fills++;
          tr_fill_qty += e.qty;
          auto t = tok.find(e.token);
          if (t != tok.end() && e.symbol < tp::kNumSymbols) {
            if (t->second.second == tp::kBuy) edge_b[e.symbol] += (int64_t(t->second.first) - int64_t(e.price)) * e.qty;
            else edge_s[e.symbol] += (int64_t(e.price) - int64_t(t->second.first)) * e.qty;
          }
        }
        continue;
      }
      if (r.kind == tp::kLogMdIn) {
        const tp::Msg m = msg_of(r);
        if (m.type == tp::kMdTop && crossed(m.md_top)) { tr_crossed++; V.add("crossed book", "trader saw Q sym %u bid %u >= ask %u", m.md_top.symbol, m.md_top.bid_px, m.md_top.ask_px); }
        continue;
      }
      if (r.kind == tp::kLogState && r.code == 1 && r.peer_ip == 4 && r.peer_port < tp::kNumSymbols) tr_maxpos[r.peer_port] = r.aux;
      if (r.kind == tp::kLogState && r.code == 1 && r.peer_ip == 18) rate = r.aux;
      if (r.kind == tp::kLogState && r.code == 1 && r.peer_ip == 19) tr_ack_ns = uint64_t(r.aux) * 1000;
      if (r.kind == tp::kLogState && r.code == 3 && r.peer_port < tp::kNumSymbols) {
        const uint16_t s = r.peer_port;
        const int64_t p = int32_t(r.peer_ip);
        tr_pos[s] = p;
        tr_maxabs[s] = std::max<int64_t>(tr_maxabs[s], p < 0 ? -p : p);
        if ((p < 0 ? -p : p) > int64_t(tr_maxpos[s]) + slack[s])
          V.add("|pos| <= max_pos", "sym %u pos %lld > max_pos %u (+ %lld late/unmatched slack)", s, (long long)p, tr_maxpos[s], (long long)slack[s]);
      }
      if (r.kind == tp::kLogError) {
        if (r.code == 3) {
          tr_timeouts++;
          auto ts = tok_sent.find(r.peer_ip);
          tr_timeout_at.push_back({r.ts, tr_ack_ns, ts != tok_sent.end() ? ts->second : 0, r.peer_ip});
        }
        if (r.code == 4) tr_late_at.push_back({r.peer_ip, r.ts});
        if ((r.code == 4 || r.code == 5) && r.peer_port < tp::kNumSymbols) { slack[r.peer_port] += r.aux; (r.code == 4 ? tr_late : tr_unm)++; }
        if (r.code == 0x0118) { tr_md_gap++; V.add("MD gaps = 0", "trader: MD seq gap, seq %u expected %u", r.peer_ip, r.peer_port); }
        if (r.code == 0x0119) tr_oe_dup++;
        if (r.code == 0x0121) tr_spec_rb++;
        if (r.code == 0x0122) tr_spec_ab++;
        if (r.code == 0x011A) { tr_oe_gap++; V.add("OE responses complete", "trader: OE response seq gap at %u", r.peer_ip); }
        if (r.code == 0x011F) V.add("OE responses complete", "trader: OE response seq restart at %u (exchange restarted?)", r.peer_ip);
        if (r.code >= 0x011B && r.code <= 0x011E)
          V.add("trader transport drop", "shell code 0x%04x (bad FCS / IP fragment / RX buffer full / kill gate)", r.code);
        if (r.code >= 0x0110 && r.code <= 0x0117) V.add("trader transport drop", "code 0x%04x", r.code);
      }
      if (r.kind == tp::kLogStats && r.code == 1) std::memcpy(tr_stats, r.msg, sizeof tr_stats);
      if (r.kind == tp::kLogStats && r.code == 2) { std::memcpy(tr_dec, r.msg, sizeof tr_dec); have_tr_dec = true; }
    }
    // trader rate: the core counts orders per 1 ms window of its decision time, now_ms = floor(now_ns / 1e6) of the
    // same counter that stamps the log ts (k7_trader tr_shell.v; trsim: the strategy's clock), latched once per
    // event. No record holds that latch: the decision lies in [lo, hi] (above), at most one t2t. Orders are
    // decided in order, so their windows are non-decreasing: place each in the earliest window its span and the
    // previous order allow that still has room. That greedy placement is the most favourable one, so an order that
    // finds no room in its span means rate+1 orders whose decisions all fell in one window: a real violation.
    uint64_t cw = 0;  // current window (ms) and orders placed in it
    uint32_t cn = 0;
    bool any = false;
    for (auto& o : ords) {
      const uint64_t lo_ms = o.lo / 1000000, hi_ms = o.hi / 1000000;
      uint64_t w = any ? std::max(lo_ms, cw) : lo_ms;
      if (any && w == cw && cn >= o.rate && w < hi_ms) w++;  // full: the next window, if its span reaches it
      if (!any || w != cw) { cw = w; cn = 0; any = true; }
      if (++cn > o.rate)
        V.add("trader rate", "%u orders in the 1 ms window at %" PRIu64 " ms, rate %u (token %u decided in [%" PRIu64 ", %" PRIu64 "] ns)",
              cn, cw, o.rate, o.token, o.lo, o.hi);
    }
  }
  // cross-check: the trader's fills are exactly the exchange's fills to the trader's session
  if (have_ex && have_tr) {
    std::multiset<std::pair<uint32_t, uint32_t>> ex_set;
    int64_t ex_pos[tp::kNumSymbols] = {};
    for (auto& x : ex_to_trader) {
      ex_set.insert({x.ref, x.match});
      if (x.sym < tp::kNumSymbols) ex_pos[x.sym] += x.side == tp::kBuy ? int64_t(x.qty) : -int64_t(x.qty);
    }
    for (auto& k : ex_set) if (!tr_fills_set.count(k)) V.add("trader fills = exchange fills", "exchange sent ref %08x match %u, trader never got it", k.first, k.second);
    for (auto& k : tr_fills_set) if (!ex_set.count(k)) V.add("trader fills = exchange fills", "trader got ref %08x match %u, the exchange never sent it", k.first, k.second);
    for (int s = 0; s < tp::kNumSymbols; s++)
      if (ex_pos[s] != tr_pos[s]) V.add("position = exchange fills", "sym %d: trader pos %lld, exchange fills to the trader sum to %lld", s, (long long)tr_pos[s], (long long)ex_pos[s]);
  }

  // ================= clients =================
  bool have_cl = false;
  uint64_t cl_md_gap = 0, cl_l3 = 0, cl_drops = 0, cl_timeouts = 0, cl_cleanup = 0, cl_oegap = 0, cl_join = 0, cl_crossed = 0;
  Dist cl_lat;
  for (auto& f : files) {
    if (f.comp != tp::kCompClient) continue;
    have_cl = true;
    for (auto& r : f.recs) {
      if (r.kind == tp::kLogOeIn && r.aux) cl_lat.add(double(r.aux));
      if (r.kind == tp::kLogMdIn) {
        const tp::Msg m = msg_of(r);
        if (m.type == tp::kMdTop && crossed(m.md_top)) { cl_crossed++; V.add("crossed book", "client saw Q sym %u bid %u >= ask %u", m.md_top.symbol, m.md_top.bid_px, m.md_top.ask_px); }
      }
      if (r.kind != tp::kLogError) continue;
      switch (r.code) {
        case 1: cl_timeouts++; V.add("client timeouts", "%s: timeout (token %u)", f.path.c_str(), r.peer_ip); break;
        case 3:
          if (r.peer_port == 2) { cl_join++; std::printf("  note: %s joined MD mid-stream (L3 check off for that epoch)\n", f.path.c_str()); }
          else { cl_md_gap++; V.add("MD gaps = 0", "%s: MD %s at expected seq %u", f.path.c_str(), r.peer_port ? "went backwards" : "gap", r.peer_ip); }
          break;
        case 6: cl_l3++; V.add("client L3 check", "%s: L3 / snapshot mismatch at seq %u", f.path.c_str(), r.peer_ip); break;
        case 8: cl_oegap++; V.add("OE responses complete", "%s: OE response seq gap", f.path.c_str()); break;
        case 10: cl_cleanup++; V.add("client cleanup", "%s: flow cleanup left %u orders open", f.path.c_str(), r.peer_ip); break;
        case 12: cl_drops++; V.add("socket drops", "%s: the kernel dropped %u datagrams (receive buffer)", f.path.c_str(), r.peer_ip); break;
      }
    }
  }

  // ================= summary =================
  std::printf("\nsummary\n");
  if (have_ex) {
    std::printf("  exchange: %" PRIu64 " OE datagrams in, %" PRIu64 " fills (match ids), %" PRIu64 " MD messages (%" PRIu64 " Q), %u CLEARs\n",
                ex_oe_in, ex_fills, ex_md_msgs, ex_q, ex_epochs);
    if (have_ex_stats)
      std::printf("            stats: orders %u fills %u cancels %u rejects %u live %u md_seq %u rx %u tx %u\n", ex_stats[0],
                  ex_stats[1], ex_stats[2], ex_stats[3], ex_stats[4], ex_stats[5], ex_stats[6], ex_stats[7]);
    std::string rj;
    for (auto& kv : ex_rej) rj += std::string(1, kv.first) + "=" + std::to_string(kv.second) + " ";
    std::printf("            rejects: %s\n", rj.empty() ? "none" : rj.c_str());
    std::printf("            OE in -> first response (ns): %s\n", ex_lat.str("ns").c_str());
  }
  if (have_tr) {
    std::printf("  trader:   %" PRIu64 " orders, %" PRIu64 " fills, qty %" PRIu64 ", timeouts %" PRIu64 ", late %" PRIu64 ", unmatched fills %" PRIu64 ", OE dups dropped %" PRIu64 "\n",
                tr_orders, tr_fills, tr_fill_qty, tr_timeouts, tr_late, tr_unm, tr_oe_dup);
    if (tr_spec_rb || tr_spec_ab)
      std::printf("            FCS speculation: %" PRIu64 " datagrams rolled back, %" PRIu64 " orders aborted (dropped / killed on the wire)\n",
                  tr_spec_rb, tr_spec_ab);
    for (int s = 0; s < tp::kNumSymbols; s++)
      if (tr_pos[s] || tr_maxabs[s] || edge_b[s] || edge_s[s])
        std::printf("            sym %d: pos %lld (max |pos| %lld, max_pos %u), realised edge buy %lld sell %lld\n", s,
                    (long long)tr_pos[s], (long long)tr_maxabs[s], tr_maxpos[s], (long long)edge_b[s], (long long)edge_s[s]);
    if (have_tr_dec)
      std::printf("            evaluations: fired %u edge %u poslim %u rate %u outst %u kill %u disabled %u unknown %u (%" PRIu64 " 0x10 records)\n",
                  tr_dec[0], tr_dec[1], tr_dec[2], tr_dec[3], tr_dec[4], tr_dec[5], tr_dec[6], tr_dec[7], tr_dec_records);
    std::printf("            tick-to-trade (ns): %s\n", t2t.str("ns").c_str());
    std::printf("            order -> first response (ns): %s\n", rtt.str("ns").c_str());
  }
  if (have_cl) {
    std::printf("  clients:  request -> first response (ns): %s\n", cl_lat.str("ns").c_str());
    if (cl_join) std::printf("            %" PRIu64 " mid-stream join(s)\n", cl_join);
  }
  std::printf("\ninvariants\n");
  const char* checks[] = {"crossed book", "|pos| <= max_pos", "MD gaps = 0", "duplicate-counted fill",
                          "trader fills = exchange fills", "position = exchange fills", "fill consistency",
                          "exchange MD seq", "exchange MD vs L3 replay", "exchange CLEAR", "OE responses complete",
                          "client L3 check", "client timeouts", "client cleanup", "socket drops", "log records lost",
                          "exchange transport drop", "trader transport drop", "trader order", "trader rate",
                          "test faults injected", "OE token order", "OE symbol order",
                          "mixed components"};
  for (auto c : checks) {
    auto it = V.count.find(c);
    std::printf("  %-32s %s\n", c, it == V.count.end() ? "ok" : (std::to_string(it->second) + " VIOLATION(S)").c_str());
  }
  // ---- host stalls: every log silent for more than --stall-ms at once ----
  std::vector<std::pair<uint64_t, uint64_t>> stalls;  // [from, to] ns
  uint64_t tr_timeouts_stall = 0;
  if (stall_ms > 0 && files.size() > 1) {
    uint64_t lo = 0, hi = ~0ull;
    std::vector<uint64_t> ts;
    for (auto& f : files) {
      if (f.recs.empty()) continue;
      lo = std::max(lo, f.recs.front().ts);
      hi = std::min(hi, f.recs.back().ts);
      for (auto& r : f.recs) ts.push_back(r.ts);
    }
    std::sort(ts.begin(), ts.end());
    const uint64_t th = uint64_t(stall_ms * 1e6);
    for (size_t i = 1; i < ts.size(); i++)
      if (ts[i - 1] >= lo && ts[i] <= hi && ts[i] - ts[i - 1] > th) stalls.push_back({ts[i - 1], ts[i]});
    for (auto& t : tr_timeout_at) {
      uint64_t late = 0;  // the first late response for this token after the timeout
      for (auto& l : tr_late_at)
        if (l.first == t.token && l.second >= t.ts) { late = l.second; break; }
      if (!late) continue;  // no response at all: a lost order or response, never excused
      const uint64_t from = t.sent ? t.sent : (t.ts > t.ack ? t.ts - t.ack : 0);
      uint64_t in_stall = 0;
      for (auto& st : stalls) {
        const uint64_t a = std::max(st.first, from), b = std::min(st.second, late);
        if (b > a) in_stall += b - a;
      }
      if (in_stall && late - from - in_stall <= t.ack) tr_timeouts_stall++;
    }
    if (!stalls.empty()) {
      uint64_t mx = 0;
      for (auto& st : stalls) mx = std::max(mx, st.second - st.first);
      std::printf("\nhost stalls (all logs silent > %.0f ms): %zu, longest %.1f ms; trader timeouts late only because of one: %" PRIu64 "\n",
                  stall_ms, stalls.size(), double(mx) / 1e6, tr_timeouts_stall);
    }
  }

  // ---- metrics (for --expect and summary.json) ----
  std::map<std::string, double> M;
  M["exchange.oe_in"] = double(ex_oe_in); M["exchange.fills"] = double(ex_fills); M["exchange.md_msgs"] = double(ex_md_msgs);
  M["exchange.clears"] = ex_epochs;
  M["exchange.band_set"] = double(ex_band_set); M["exchange.band_ignored"] = double(ex_band_ignored);
  M["exchange.halt_changes"] = double(ex_halts);
  M["exchange.orders"] = ex_stats[0]; M["exchange.cancels"] = ex_stats[2];
  uint64_t rj_total = 0;
  for (char c : std::string("SPQDFRWHT")) { M[std::string("exchange.rejects.") + c] = double(ex_rej[c]); rj_total += ex_rej[c]; }
  M["exchange.rejects"] = double(rj_total);
  M["fault.oe_drop"] = double(ex_fault[1]); M["fault.oe_delay"] = double(ex_fault[2]); M["fault.md_drop"] = double(ex_fault[3]);
  M["trader.orders"] = double(tr_orders); M["trader.fills"] = double(tr_fills); M["trader.fill_qty"] = double(tr_fill_qty);
  M["trader.rejects"] = double(tr_rejects); M["trader.timeouts"] = double(tr_timeouts);
  M["trader.timeouts_stall"] = double(tr_timeouts_stall); M["trader.timeouts_real"] = double(tr_timeouts - tr_timeouts_stall);
  { uint64_t mx = 0; for (auto& st : stalls) mx = std::max(mx, st.second - st.first);
    M["sim.stalls"] = double(stalls.size()); M["sim.stall_max_ms"] = double(mx) / 1e6; } M["trader.late"] = double(tr_late);
  M["trader.unmatched_fills"] = double(tr_unm); M["trader.oe_dups"] = double(tr_oe_dup); M["trader.oe_gaps"] = double(tr_oe_gap);
  M["trader.md_gaps"] = double(tr_md_gap);
  M["trader.spec_rollbacks"] = double(tr_spec_rb); M["trader.spec_aborts"] = double(tr_spec_ab);
  static const char* rn[8] = {"fired", "edge", "poslim", "rate", "outstanding", "kill", "disabled", "unknown"};
  for (int i = 0; i < 8; i++) M[std::string("trader.eval.") + rn[i]] = tr_dec[i];
  for (int s = 0; s < tp::kNumSymbols; s++) {
    const std::string k = std::to_string(s);
    M["trader.pos." + k] = double(tr_pos[s]); M["trader.maxabs." + k] = double(tr_maxabs[s]);
    M["trader.max_pos." + k] = tr_maxpos[s]; M["trader.edge." + k] = double(edge_b[s] + edge_s[s]);
  }
  M["client.md_gaps"] = double(cl_md_gap); M["client.timeouts"] = double(cl_timeouts); M["client.socket_drops"] = double(cl_drops);
  M["client.l3_mismatches"] = double(cl_l3);
  auto pct = [](Dist& d, double p) { if (d.v.empty()) return 0.0; std::sort(d.v.begin(), d.v.end()); return d.v[std::min(d.v.size() - 1, size_t(p * double(d.v.size())))]; };
  M["latency.t2t_p50_ns"] = pct(t2t, 0.5); M["latency.t2t_p99_ns"] = pct(t2t, 0.99);
  M["latency.trader_rtt_p99_ns"] = pct(rtt, 0.99); M["latency.exchange_p99_ns"] = pct(ex_lat, 0.99);
  if (list_metrics) {
    std::fflush(stdout);
    dup2(saved_stdout, 1);
    for (auto& kv : M) std::printf("%s\n", kv.first.c_str());
    return 0;
  }

  uint64_t total = V.total();
  int misses = 0;
  if (!expect.empty()) {
    FILE* ef = std::fopen(expect.c_str(), "r");
    if (!ef) { std::perror(expect.c_str()); return 2; }
    std::printf("\nexpectations (%s)\n", expect.c_str());
    std::set<std::string> listed, fault_ok;
    char line[512];
    auto in_range = [](double v, const std::string& r) {
      if (r == "any") return true;
      auto dd = r.find("..");
      if (dd == std::string::npos) return v == std::strtod(r.c_str(), nullptr);
      std::string lo = r.substr(0, dd), hi = r.substr(dd + 2);
      return (lo.empty() || v >= std::strtod(lo.c_str(), nullptr)) && (hi.empty() || v <= std::strtod(hi.c_str(), nullptr));
    };
    while (std::fgets(line, sizeof line, ef)) {
      std::string l = line;
      if (auto h = l.find('#'); h != std::string::npos) l = l.substr(0, h);
      while (!l.empty() && (l.back() == '\n' || l.back() == ' ' || l.back() == '\r')) l.pop_back();
      if (l.empty()) continue;
      std::string kind = l.substr(0, l.find(' '));
      std::string rest = l.substr(kind.size());
      while (!rest.empty() && rest[0] == ' ') rest.erase(0, 1);
      std::string name, range;
      if (!rest.empty() && rest[0] == '"') { auto q = rest.find('"', 1); name = rest.substr(1, q - 1); range = rest.substr(q + 1); }
      else { name = rest.substr(0, rest.find(' ')); range = rest.substr(name.size()); }
      while (!range.empty() && range[0] == ' ') range.erase(0, 1);
      double v;
      // a fault type is expected only if the scenario lists its fault.* metric with a range that excludes 0
      if (kind == "metric" && name.rfind("fault.", 0) == 0 && !in_range(0, range)) fault_ok.insert(name);
      if (kind == "check") { listed.insert(name); v = double(V.count.count(name) ? V.count[name] : 0); }
      else if (kind == "metric") {
        if (!M.count(name)) { std::printf("  MISS  unknown metric %s\n", name.c_str()); misses++; continue; }
        v = M[name];
      } else { std::printf("  MISS  bad line: %s\n", l.c_str()); misses++; continue; }
      const bool ok = in_range(v, range);
      misses += !ok;
      std::printf("  %-4s  %-6s %-34s %-12s got %.0f\n", ok ? "ok" : "MISS", kind.c_str(), name.c_str(), range.c_str(), v);
    }
    std::fclose(ef);
    // injected faults pass only if every type that occurred is one the scenario expects (range excludes 0)
    static const char* fname[4] = {"", "fault.oe_drop", "fault.oe_delay", "fault.md_drop"};
    bool faults_expected = true;
    for (auto& kv : ex_fault)
      if (kv.second && !(kv.first >= 1 && kv.first <= 3 && fault_ok.count(fname[kv.first]))) faults_expected = false;
    if (faults_expected) listed.insert("test faults injected");
    total = 0;  // violations of checks the expect file doesn't list
    for (auto& kv : V.count)
      if (!listed.count(kv.first)) { total += kv.second; std::printf("  MISS  check  %-34s 0            got %" PRIu64 "\n", kv.first.c_str(), kv.second); }
  }
  const bool pass = total == 0 && misses == 0;
  std::printf("\n%s: %" PRIu64 " unexpected violation(s)%s\n", pass ? "PASS" : "FAIL", total,
              expect.empty() ? "" : (", " + std::to_string(misses) + " expectation miss(es)").c_str());
  if (!json.empty()) {
    FILE* j = std::fopen(json.c_str(), "w");
    if (j) {
      std::fprintf(j, "{\"pass\": %s, \"violations\": {", pass ? "true" : "false");
      bool first = true;
      for (auto& kv : V.count) { std::fprintf(j, "%s\"%s\": %" PRIu64, first ? "" : ", ", kv.first.c_str(), kv.second); first = false; }
      std::fprintf(j, "}, \"metrics\": {");
      first = true;
      for (auto& kv : M) { std::fprintf(j, "%s\"%s\": %.0f", first ? "" : ", ", kv.first.c_str(), kv.second); first = false; }
      std::fprintf(j, "}}\n");
      std::fclose(j);
    }
  }
  return pass ? 0 : 1;
}
