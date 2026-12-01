// orders.cpp - oec buy / sell / cancel / batch.
#include "oec.h"
#include <algorithm>
#include <cstring>
#include <fstream>

namespace oec {

static void print_tx(const Common& c, const tp::Msg& m) {
  if (!c.quiet) printf("-> %s\n", fmt_msg(Dir::Request, m).c_str());
}

// An order needs no more responses for the command to finish: rejected / fully done, or a DAY
// order that was accepted (it rests; later fills are only seen within the linger time).
static bool settled(const OrderState& o) { return o.done || (o.acked && o.tif == tp::kDay && !o.cancel_sent); }

// Receives and prints responses until every tracked order is settled (then lingers wait_ms for
// late fills) or nothing arrives for timeout_ms. Returns the number of orders that timed out.
int pump(OeSession& s, Tracker& t, const Common& c) {
  const uint64_t linger = uint64_t(c.wait_ms) * 1000000ull, tmo = uint64_t(c.timeout_ms) * 1000000ull;
  uint64_t last = mono_ns();
  bool lingering = false;
  std::vector<tp::Msg> v;
  while (!g_stop) {
    bool all = t.cancels.empty();
    for (auto& kv : t.orders) all = all && settled(kv.second);
    if (all && !lingering) {
      lingering = true;
      last = mono_ns();
    }
    uint64_t now = mono_ns(), limit = lingering ? linger : tmo;
    if (now - last >= limit) break;
    v.clear();
    int n = s.recv(v, int64_t(limit - (now - last)));
    if (n < 0) return -1;
    if (n == 0) continue;
    last = mono_ns();
    for (auto& m : v) {
      uint32_t tok = t.apply(m, now_ns());
      if (c.quiet) continue;
      std::string extra;
      auto it = t.orders.find(tok);
      if (it != t.orders.end() && (m.type == tp::kAccepted || m.type == tp::kRejected)) {
        char b[48];
        snprintf(b, sizeof b, "  (+%.1f us)", (now_ns() - it->second.sent_ns) / 1000.0);
        extra = b;
      }
      printf("<- %s%s%s\n", fmt_msg(Dir::Response, m).c_str(), extra.c_str(), tok ? "" : "  (unmatched)");
    }
    lingering = false;  // re-evaluated at the top; a late fill restarts the linger time
  }
  int timeouts = 0;
  for (auto& kv : t.orders)
    if (!settled(kv.second)) {
      timeouts++;
      g_log.event(tp::kLogError, kErrTimeout, kv.first, 0, kv.second.ref);
      fprintf(stderr, "oec: timeout: token %u (%s) %s\n", kv.first, kv.second.acked ? "acked" : "no response",
              kv.second.cancel_sent ? "cancel pending" : "");
    }
  for (auto& kv : t.cancels) {
    timeouts++;
    g_log.event(tp::kLogError, kErrTimeout, kv.first, 1, kv.second);
    fprintf(stderr, "oec: timeout: cancel token %u (ref %u) got no response\n", kv.first, kv.second);
  }
  return timeouts;
}

static void summary(const Common& c, const Tracker& t, int timeouts) {
  if (c.quiet && t.orders.size() <= 1) return;
  printf("responses: A %llu E %llu C %llu J %llu, filled qty %llu, unmatched %llu, timeouts %d\n",
         (unsigned long long)t.n_a, (unsigned long long)t.n_e, (unsigned long long)t.n_c,
         (unsigned long long)t.n_j, (unsigned long long)t.fill_qty, (unsigned long long)t.unmatched, timeouts);
}

// oec buy|sell SYM QTY@PRICE [--ioc] [--user N] [--token T]
int cmd_order(Common& c, uint8_t side, std::vector<std::string>& a) {
  Opts o(a);
  bool ioc = o.flag("--ioc");
  uint32_t user = c.user, tok = 0;
  o.u32("--user", user);
  bool have_tok = o.u32("--token", tok);
  if (o.bad_left(side == tp::kBuy ? "buy" : "sell")) return 2;
  uint32_t sym, qty, px;
  if (a.size() != 2 || !parse_u32(a[0], sym) || sym > 0xffff || !parse_qty_px(a[1], qty, px)) {
    fputs(cmd_usage("buy").c_str(), stderr);
    return 2;
  }
  if (!have_tok) tok = next_token();
  OeSession s;
  if (!s.open(c)) return 1;
  Tracker t;
  tp::Msg m = make_enter(side, ioc ? tp::kIoc : tp::kDay, uint16_t(sym), uint16_t(user), tok, px, qty);
  auto& os = t.orders[tok];
  os.sym = uint16_t(sym), os.user = uint16_t(user), os.side = side, os.tif = m.enter.tif;
  os.price = px, os.qty = os.leaves = qty, os.sent_ns = now_ns();
  print_tx(c, m);
  if (!s.send(&m, 1)) return 1;
  int to = pump(s, t, c);
  summary(c, t, to);
  return to != 0 || t.n_j != 0 ? 1 : 0;
}

// oec cancel SYM REF [--user N] [--token T]
int cmd_cancel(Common& c, std::vector<std::string>& a) {
  Opts o(a);
  uint32_t user = c.user, tok = 0;
  o.u32("--user", user);
  bool have_tok = o.u32("--token", tok);
  if (o.bad_left("cancel")) return 2;
  uint32_t sym, ref;
  if (a.size() != 2 || !parse_u32(a[0], sym) || sym > 0xffff || !parse_u32(a[1], ref)) {
    fputs(cmd_usage("cancel").c_str(), stderr);
    return 2;
  }
  if (!have_tok) tok = next_token();
  OeSession s;
  if (!s.open(c)) return 1;
  tp::Msg m = make_cancel(uint16_t(sym), uint16_t(user), tok, ref);
  print_tx(c, m);
  if (!s.send(&m, 1)) return 1;
  // A cancel is finished by its 'C' (matched by ref -> no tracked order, so clear by token/ref).
  const uint64_t tmo = uint64_t(c.timeout_ms) * 1000000ull, t0 = mono_ns();
  uint64_t sent = now_ns();
  bool got = false, rej = false;
  std::vector<tp::Msg> v;
  while (!g_stop && !got) {
    uint64_t el = mono_ns() - t0;
    if (el >= tmo) break;
    v.clear();
    if (s.recv(v, int64_t(tmo - el)) < 0) return 1;
    for (auto& r : v) {
      bool mine = (r.type == tp::kCanceled && (r.canceled.order_ref == ref || r.canceled.token == tok)) ||
                  (r.type == tp::kRejected && r.rejected.token == tok);
      if (!c.quiet)
        printf("<- %s  (+%.1f us)%s\n", fmt_msg(Dir::Response, r).c_str(), (now_ns() - sent) / 1000.0,
               mine ? "" : "  (unmatched)");
      if (mine) got = true, rej = r.type == tp::kRejected;
    }
  }
  if (!got) {
    g_log.event(tp::kLogError, kErrTimeout, tok, 1, ref);
    fprintf(stderr, "oec: timeout: no response to cancel of ref %u\n", ref);
    return 1;
  }
  return rej ? 1 : 0;
}

// oec batch file.csv [--pack N] [--rate MSG_PER_S (default 10000, 0 = unpaced)]
// Lines: side,symbol,qty,price,tif[,user,token]; '#' comments, blank lines and a header line
// starting with "side" are skipped.
int cmd_batch(Common& c, std::vector<std::string>& a) {
  Opts o(a);
  uint32_t pack = 1;
  double rate = 10000;  // msg/s; the exchange's input FIFO holds 512 messages, so never burst a file
  o.u32("--pack", pack);
  o.dbl("--rate", rate);
  if (o.bad_left("batch")) return 2;
  if (a.size() != 1 || pack < 1 || pack > uint32_t(tp::kMaxMsgsPerDgram)) {
    fputs(cmd_usage("batch").c_str(), stderr);
    return 2;
  }
  std::ifstream f(a[0]);
  if (!f) {
    fprintf(stderr, "oec batch: cannot open %s\n", a[0].c_str());
    return 1;
  }
  std::vector<tp::Msg> msgs;
  std::string line;
  int ln = 0;
  while (std::getline(f, line)) {
    ln++;
    auto v = split(line, ',');
    if (v.empty() || v[0].empty() || v[0][0] == '#' || v[0] == "side") continue;
    uint8_t side, tif = tp::kDay;
    uint32_t sym, qty, px, user = c.user, tok = 0;
    bool ok = v.size() >= 4 && v.size() <= 7 && parse_side(v[0], side) && parse_u32(v[1], sym) && sym <= 0xffff &&
              parse_u32(v[2], qty) && parse_price(v[3], px) && (v.size() < 5 || parse_tif(v[4], tif)) &&
              (v.size() < 6 || v[5].empty() || (parse_u32(v[5], user) && user <= 0xffff)) &&
              (v.size() < 7 || v[6].empty() || parse_u32(v[6], tok));
    if (!ok) {
      fprintf(stderr, "oec batch: %s:%d: bad line: %s\n", a[0].c_str(), ln, line.c_str());
      return 2;
    }
    if (!tok) tok = next_token();
    msgs.push_back(make_enter(side, tif, uint16_t(sym), uint16_t(user), tok, px, qty));
  }
  OeSession s;
  if (!s.open(c)) return 1;
  Tracker t;
  const uint64_t gap = rate > 0 ? uint64_t(1e9 * pack / rate) : 0;
  uint64_t next = mono_ns();
  std::vector<tp::Msg> rx;
  for (size_t i = 0; i < msgs.size() && !g_stop; i += pack) {
    int n = int(std::min<size_t>(pack, msgs.size() - i));
    for (int k = 0; k < n; k++) {
      auto& e = msgs[i + k].enter;
      if (t.orders.count(e.token)) fprintf(stderr, "oec batch: warning: duplicate token %u\n", e.token);
      auto& os = t.orders[e.token];
      os.sym = e.symbol, os.user = e.user, os.side = e.side, os.tif = e.tif;
      os.price = e.price, os.qty = os.leaves = e.qty, os.sent_ns = now_ns();
      print_tx(c, msgs[i + k]);
    }
    if (!s.send(&msgs[i], n)) return 1;
    if (gap) {
      next += gap;
      // Drain responses while pacing, so the socket buffer cannot overflow on long batches.
      while (!g_stop) {
        int64_t left = int64_t(next - mono_ns());
        if (left <= 0) break;
        rx.clear();
        if (s.recv(rx, left) < 0) return 1;
        for (auto& m : rx) {
          uint32_t tok = t.apply(m, now_ns());
          if (!c.quiet) printf("<- %s%s\n", fmt_msg(Dir::Response, m).c_str(), tok ? "" : "  (unmatched)");
        }
      }
    }
  }
  int to = pump(s, t, c);
  s.sync_drops();
  printf("batch: %zu orders in %llu datagrams, receive socket drops %u, duplicate responses dropped %llu, "
         "seq restarts %llu\n",
         msgs.size(), (unsigned long long)s.tx_dgrams, s.sock_drops, (unsigned long long)s.rx_dups,
         (unsigned long long)s.rx_restarts);
  summary(c, t, to);
  return to != 0 ? 1 : 0;
}

}  // namespace oec
