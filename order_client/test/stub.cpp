// stub.cpp - oec-stub: tiny loopback stand-in for the exchange, to test oec without exsim.
// NOT a matching engine: orders never match. It answers 'O' with 'A' (or 'J' for the simple
// checks), IOC with 'A' + 'C' 'I' (or, with --fill-ioc, a canned full 'E'), 'X' with 'C' 'U' / 'J',
// publishes MD 'A'/'X' + 'Q' for resting orders and 1 ms snapshot heartbeats, and can inject faults
// for oec's regression tests: MD gaps (--drop-md N), an epoch change (--clear-after N), late
// responses (--delay-every N --delay-ms D), rejected cancels ('J' 'W': --reject-first-cancel N = the first cancel of every Nth ref,
// --reject-all-cancels), and
// an event's MD split around a snapshot (--split-md), and silence (--no-respond: orders are
// processed but no OE response is sent), duplicates (--dup-every N: every Nth OE response datagram
// is sent twice), a numbering restart in the same epoch (--seq-start S --seq-restart-at N: sessions
// start at seq S and the Nth response datagram restarts at 1). On SIGINT/SIGTERM it prints the orders still resting
// ("resting N") and the kernel's drop count on its OE socket ("rx_dropped N"), and exits.
#include "../include/trading_proto.h"
#include <arpa/inet.h>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cerrno>
#include <cstring>
#include <ctime>
#include <map>
#include <netinet/in.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <sys/uio.h>
#include <tuple>
#include <linux/sock_diag.h>
#include <unistd.h>
#include <vector>

static uint64_t now_ns() {
  timespec t;
  clock_gettime(CLOCK_REALTIME, &t);
  return uint64_t(t.tv_sec) * 1000000000ull + t.tv_nsec;
}

struct Order { uint16_t sym, user; uint8_t side; uint32_t px, qty; std::tuple<uint32_t, uint16_t> sess; uint32_t token; };
struct Sess { uint32_t next = 0; };  // 0 = new session: starts at --seq-start

static int oe_fd, md_fd;
static sockaddr_in md_dst;
static uint8_t epoch = 1;
static uint32_t md_seq = 1, next_ref = 1, match_id = 1;
static uint32_t drop_every = 0, md_dgrams = 0, clear_after = 0, n_in = 0;
static bool fill_ioc = false, split_md = false;
static uint32_t delay_every = 0, delay_ms = 0, reject_first = 0, n_orders = 0;
static bool reject_all = false, no_respond = false;
static uint32_t n_restart_count = 0;
static uint32_t rx_drops = 0, dup_every = 0, n_resp_dgrams = 0, seq_start = 1, seq_restart_at = 0;
static std::map<uint32_t, bool> rejected_once;
static volatile sig_atomic_t g_quit = 0;
struct Delayed { uint64_t due; std::tuple<uint32_t, uint16_t> sess; std::vector<tp::Msg> msgs; };
static std::vector<Delayed> delayed;
static std::map<uint32_t, Order> book;   // ref -> resting order
static std::map<std::tuple<uint32_t, uint16_t>, Sess> sessions;
static uint32_t band_base = tp::kDefaultBandBase;

static uint8_t last_buf[16 + 40 * 32];
static size_t last_len = 0;

static void send_dgram(int fd, const sockaddr_in& to, uint16_t magic, uint32_t seq, uint8_t flags,
                       const std::vector<tp::Msg>& m) {
  uint8_t buf[16 + 40 * 32];
  tp::Header h{};
  h.magic = magic;
  h.count = uint8_t(m.size());
  h.version = tp::kVersion;
  h.seq = seq;
  h.epoch = epoch;
  h.flags = flags;
  tp::set_ts48(h, now_ns());
  memcpy(buf, &h, 16);
  for (size_t i = 0; i < m.size(); i++) memcpy(buf + 16 + 32 * i, m[i].raw, 32);
  sendto(fd, buf, 16 + 32 * m.size(), 0, (const sockaddr*)&to, sizeof to);
  memcpy(last_buf, buf, 16 + 32 * m.size());  // for --dup-every: a duplicate is byte-identical
  last_len = 16 + 32 * m.size();
}

static tp::Msg top_of(uint16_t sym, uint64_t ts) {
  tp::Msg q{};
  q.md_top.type = tp::kMdTop;
  q.md_top.symbol = sym;
  q.md_top.ts = ts;
  std::map<uint32_t, uint64_t> bids, asks;
  for (auto& kv : book)
    if (kv.second.sym == sym) (kv.second.side == tp::kBuy ? bids : asks)[kv.second.px] += kv.second.qty;
  if (!bids.empty()) {
    q.md_top.flags |= tp::kTopBidValid;
    q.md_top.bid_px = bids.rbegin()->first;
    q.md_top.bid_qty = uint32_t(bids.rbegin()->second);
  }
  if (!asks.empty()) {
    q.md_top.flags |= tp::kTopAskValid;
    q.md_top.ask_px = asks.begin()->first;
    q.md_top.ask_qty = uint32_t(asks.begin()->second);
  }
  return q;
}

static void publish(std::vector<tp::Msg>& md) {
  if (md.empty()) return;
  uint32_t seq = md_seq;
  md_seq += uint32_t(md.size());
  md_dgrams++;
  if (drop_every && md_dgrams % drop_every == 0) return;  // injected loss
  send_dgram(md_fd, md_dst, tp::kMagicMD, seq, 0, md);
}

int main(int argc, char** argv) {
  uint16_t port = tp::kPortOE, md_port = tp::kPortMD;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i];
    auto val = [&]() { return i + 1 < argc ? strtoul(argv[++i], nullptr, 0) : 0ul; };
    if (a == "--port") port = uint16_t(val());
    else if (a == "--md-port") md_port = uint16_t(val());
    else if (a == "--drop-md") drop_every = uint32_t(val());
    else if (a == "--clear-after") clear_after = uint32_t(val());
    else if (a == "--band-base") band_base = uint32_t(val());
    else if (a == "--fill-ioc") fill_ioc = true;
    else if (a == "--split-md") split_md = true;
    else if (a == "--delay-every") delay_every = uint32_t(val());
    else if (a == "--delay-ms") delay_ms = uint32_t(val());
    else if (a == "--reject-first-cancel") reject_first = uint32_t(val());
    else if (a == "--reject-all-cancels") reject_all = true;
    else if (a == "--no-respond") no_respond = true;
    else if (a == "--dup-every") dup_every = uint32_t(val());
    else if (a == "--seq-start") seq_start = uint32_t(val());
    else if (a == "--seq-restart-at") seq_restart_at = uint32_t(val());
    else {
      fprintf(stderr, "usage: oec-stub [--port 9000] [--md-port 9100] [--drop-md N] [--clear-after N] [--fill-ioc]\n"
                      "                [--delay-every N --delay-ms D] [--reject-first-cancel N] [--reject-all-cancels] [--no-respond] [--dup-every N] [--seq-start S] [--seq-restart-at N] [--split-md]\n");
      return 2;
    }
  }
  oe_fd = socket(AF_INET, SOCK_DGRAM, 0);
  md_fd = socket(AF_INET, SOCK_DGRAM, 0);
  sockaddr_in a{};
  a.sin_family = AF_INET;
  a.sin_port = htons(port);
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  int buf_sz = 8 << 20;  // capped by net.core.rmem_max / wmem_max
  setsockopt(oe_fd, SOL_SOCKET, SO_RCVBUF, &buf_sz, sizeof buf_sz);
  setsockopt(oe_fd, SOL_SOCKET, SO_SNDBUF, &buf_sz, sizeof buf_sz);
  int one_ = 1;
  setsockopt(oe_fd, SOL_SOCKET, SO_RXQ_OVFL, &one_, sizeof one_);
  if (bind(oe_fd, (sockaddr*)&a, sizeof a) < 0) return perror("bind"), 1;
  md_dst = a;
  md_dst.sin_port = htons(md_port);
  fprintf(stderr, "oec-stub: OE 127.0.0.1:%u, MD -> 127.0.0.1:%u (no matching)\n", port, md_port);
  signal(SIGINT, [](int) { g_quit = 1; });
  signal(SIGTERM, [](int) { g_quit = 1; });
  auto send_sess = [&](const std::tuple<uint32_t, uint16_t>& k, const std::vector<tp::Msg>& msgs) {
    auto& se = sessions[k];
    sockaddr_in to{};
    to.sin_family = AF_INET;
    to.sin_addr.s_addr = htonl(std::get<0>(k));
    to.sin_port = htons(std::get<1>(k));
    if (se.next == 0) se.next = seq_start;
    if (seq_restart_at && ++n_restart_count == seq_restart_at) se.next = 1;  // numbering restarts (same epoch)
    send_dgram(oe_fd, to, tp::kMagicOE, se.next, 0, msgs);  // seq assigned at send time
    if (dup_every && ++n_resp_dgrams % dup_every == 0)  // injected duplicate: the same bytes again
      sendto(oe_fd, last_buf, last_len, 0, (const sockaddr*)&to, sizeof to);
    se.next += uint32_t(msgs.size());
  };
  uint64_t last_md = now_ns();
  for (;;) {
    if (g_quit) {
      // SO_RXQ_OVFL reports drops only with a later datagram; the socket's own total also has the last ones
      uint32_t mi[SK_MEMINFO_VARS] = {};
      socklen_t ml = sizeof mi;
      if (getsockopt(oe_fd, SOL_SOCKET, SO_MEMINFO, mi, &ml) == 0 && mi[SK_MEMINFO_DROPS] > rx_drops)
        rx_drops = mi[SK_MEMINFO_DROPS];
      printf("resting %zu\nrx_dropped %u\n", book.size(), rx_drops);
      fflush(stdout);
      return 0;
    }
    pollfd p{oe_fd, POLLIN, 0};
    int pr = poll(&p, 1, 1);
    uint64_t t = now_ns();
    for (size_t i = 0; i < delayed.size();) {
      if (delayed[i].due <= t) {
        send_sess(delayed[i].sess, delayed[i].msgs);
        delayed.erase(delayed.begin() + long(i));
      } else {
        ++i;
      }
    }
    if (pr <= 0) {
      if (pr < 0 && errno == EINTR) continue;
      if (t - last_md >= 1000000) {  // 1 ms idle: snapshot heartbeat, one 'Q' per symbol
        std::vector<tp::Msg> s;
        for (uint16_t y = 0; y < tp::kNumSymbols; y++) s.push_back(top_of(y, t));
        send_dgram(md_fd, md_dst, tp::kMagicMD, md_seq, tp::kFlagSnapshot, s);
        last_md = t;
      }
      continue;
    }
    uint8_t buf[2048];
    sockaddr_in src{};
    socklen_t sl = sizeof src;
    iovec iov{buf, sizeof buf};
    char ctl[CMSG_SPACE(sizeof(uint32_t))];
    msghdr mh{};
    mh.msg_name = &src;
    mh.msg_namelen = sl;
    mh.msg_iov = &iov;
    mh.msg_iovlen = 1;
    mh.msg_control = ctl;
    mh.msg_controllen = sizeof ctl;
    ssize_t r = recvmsg(oe_fd, &mh, 0);
    for (cmsghdr* cm = r >= 0 ? CMSG_FIRSTHDR(&mh) : nullptr; cm; cm = CMSG_NXTHDR(&mh, cm))
      if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SO_RXQ_OVFL) memcpy(&rx_drops, CMSG_DATA(cm), 4);
    tp::Header h;
    if (r < 16) continue;
    memcpy(&h, buf, 16);
    if (h.magic != tp::kMagicOE || h.version != tp::kVersion || h.count > 40 || r != 16 + 32 * h.count) continue;
    auto key = std::make_tuple(ntohl(src.sin_addr.s_addr), ntohs(src.sin_port));
    auto& ss = sessions[key];
    std::map<std::tuple<uint32_t, uint16_t>, std::vector<tp::Msg>> out;  // per session
    std::vector<tp::Msg> md;
    for (int i = 0; i < h.count; i++) {
      tp::Msg m;
      memcpy(m.raw, buf + 16 + 32 * i, 32);
      n_in++;
      auto rej = [&](uint8_t reason) {
        tp::Msg j{};
        j.rejected.type = tp::kRejected;
        j.rejected.reason = reason;
        j.rejected.rej_type = m.type;
        j.rejected.symbol = m.enter.symbol;
        j.rejected.user = m.enter.user;
        j.rejected.token = m.enter.token;
        j.rejected.ts = t;
        out[key].push_back(j);
      };
      std::vector<uint16_t> touched;
      if (m.type == tp::kEnter) {
        auto& e = m.enter;
        if (e.symbol >= tp::kNumSymbols) { rej(tp::kRejSymbol); continue; }
        if ((e.side != tp::kBuy && e.side != tp::kSell) || e.tif > 1) { rej(tp::kRejSideTif); continue; }
        if (e.qty == 0 || e.qty > tp::kMaxQty) { rej(tp::kRejQty); continue; }
        if (e.price < band_base || e.price > band_base + tp::kBandTicks - 1) { rej(tp::kRejPrice); continue; }
        uint32_t ref = next_ref++;
        bool delay = delay_every && ++n_orders % delay_every == 0;
        tp::Msg ac{};
        ac.accepted = {tp::kAccepted, e.side, e.tif, 0, e.symbol, e.user, e.token, e.price, e.qty, ref, t};
        if (delay) {
          delayed.push_back({t + uint64_t(delay_ms) * 1000000ull, key, {ac}});
          if (e.tif == tp::kIoc) {  // its final 'C' travels with the delayed 'A'
            tp::Msg c{};
            c.canceled = {tp::kCanceled, tp::kCxlIoc, {0, 0}, e.symbol, e.user, e.token, 0, e.qty, ref, t};
            delayed.back().msgs.push_back(c);
            continue;
          }
        } else {
          out[key].push_back(ac);
        }
        if (e.tif == tp::kIoc) {
          if (fill_ioc) {  // canned full fill, no counterparty
            tp::Msg ex{};
            ex.executed = {tp::kExecuted, e.side, tp::kLiqRemoved, 0, e.symbol, e.user, e.token, e.price, e.qty, ref,
                           match_id++, 0};
            out[key].push_back(ex);
          } else {
            tp::Msg c{};
            c.canceled = {tp::kCanceled, tp::kCxlIoc, {0, 0}, e.symbol, e.user, e.token, 0, e.qty, ref, t};
            out[key].push_back(c);
          }
          continue;
        }
        book[ref] = {e.symbol, e.user, e.side, e.price, e.qty, key, e.token};
        tp::Msg ad{};
        ad.md_add.type = tp::kMdAdd;
        ad.md_add.side = e.side;
        ad.md_add.symbol = e.symbol;
        ad.md_add.order_ref = ref;
        ad.md_add.price = e.price;
        ad.md_add.qty = e.qty;
        ad.md_add.ts = t;
        md.push_back(ad);
        md.push_back(top_of(e.symbol, t));
      } else if (m.type == tp::kCancel) {
        auto& x = m.cancel;
        if (x.symbol >= tp::kNumSymbols) { rej(tp::kRejSymbol); continue; }
        auto it = book.find(x.order_ref);
        if (it == book.end() || it->second.sym != x.symbol) { rej(tp::kRejUnknownRef); continue; }
        if (reject_all || (reject_first && x.order_ref % reject_first == 0 && !rejected_once[x.order_ref])) {
          rejected_once[x.order_ref] = true;
          rej(tp::kRejNotOwner);
          continue;
        }
        if (it->second.user != x.user) { rej(tp::kRejNotOwner); continue; }
        tp::Msg c{};
        c.canceled = {tp::kCanceled, tp::kCxlUser, {0, 0}, x.symbol, x.user, x.token, 0, it->second.qty, x.order_ref, t};
        out[key].push_back(c);  // rev 3: a 'C' 'U' goes to the session that sent the 'X'
        tp::Msg mx{};
        mx.md_cancel.type = tp::kMdCancel;
        mx.md_cancel.side = it->second.side;
        mx.md_cancel.symbol = x.symbol;
        mx.md_cancel.order_ref = x.order_ref;
        mx.md_cancel.canceled = it->second.qty;
        mx.md_cancel.ts = t;
        book.erase(it);
        md.push_back(mx);
        md.push_back(top_of(x.symbol, t));
      } else {
        rej(tp::kRejType);
      }
    }
    if (!no_respond)
      for (auto& kv : out) send_sess(kv.first, kv.second);
    (void)ss;
    if (split_md && !md.empty()) {
      // Each event is L3 then 'Q': send the L3 part, a snapshot (current tops), then the 'Q's.
      std::vector<tp::Msg> l3, q;
      for (auto& x : md) (x.type == tp::kMdTop ? q : l3).push_back(x);
      publish(l3);
      std::vector<tp::Msg> snap;
      for (uint16_t y = 0; y < tp::kNumSymbols; y++) snap.push_back(top_of(y, t));
      send_dgram(md_fd, md_dst, tp::kMagicMD, md_seq, tp::kFlagSnapshot, snap);
      publish(q);
    } else {
      publish(md);
    }
    if (!md.empty()) last_md = t;
    if (clear_after && n_in >= clear_after) {  // CLEAR: kill everything, new epoch
      std::vector<tp::Msg> kx;
      for (auto& kv : book) {
        tp::Msg mx{};
        mx.md_cancel.type = tp::kMdCancel;
        mx.md_cancel.side = kv.second.side;
        mx.md_cancel.symbol = kv.second.sym;
        mx.md_cancel.order_ref = kv.first;
        mx.md_cancel.canceled = kv.second.qty;
        mx.md_cancel.ts = t;
        kx.push_back(mx);
        if (kx.size() == 39) publish(kx), kx.clear();
        tp::Msg c{};  // OE 'C' 'K' to the owner, old epoch
        c.canceled = {tp::kCanceled, tp::kCxlKilled, {0, 0}, kv.second.sym, kv.second.user, kv.second.token, 0,
                      kv.second.qty, kv.first, t};
        sockaddr_in to{};
        to.sin_family = AF_INET;
        to.sin_addr.s_addr = htonl(std::get<0>(kv.second.sess));
        to.sin_port = htons(std::get<1>(kv.second.sess));
        auto& se = sessions[kv.second.sess];
        send_dgram(oe_fd, to, tp::kMagicOE, se.next++, 0, {c});
      }
      publish(kx);
      book.clear();
      epoch = epoch == 255 ? 1 : epoch + 1;
      md_seq = next_ref = match_id = 1;
      sessions.clear();
      clear_after = 0;
      fprintf(stderr, "oec-stub: CLEAR, epoch %u\n", epoch);
    }
  }
}
