// trsim.cpp - the k7_trader strategy in software: tr::Strategy behind UDP (protocol version 2). Linux,
// single-threaded, poll() loop.
//
//   trsim [--host IP] [--port 9000] [--bind IP] [--src-port 9200] [--md-bind IP:PORT] [--log FILE | --no-log]
//         [--user N] [--rate N] [--ack-timeout US] [--kill] [--sym S:fv=F,edge=E,clip=C,max_pos=M,enable=0|1]... [--stats-ms 100]
//         [-v] [--quiet]
//
// Defaults: exchange 127.0.0.1:9000, OE source 127.0.0.1:9200, MD on 127.0.0.1:9100, log trsim-<date>.log.
// stdin: w OFFSET VALUE (BAR0 register write) | fv S V | edge S V | clip S V | maxpos S V | enable S 0|1 | kill 0|1 |
//        user N | rate N | acktimeout US (shorthands for register writes) | stats | quit
#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>
#include <vector>

#include "strategy.h"

using namespace tr;

namespace {

volatile sig_atomic_t g_stop = 0;
void on_signal(int) { g_stop = 1; }
uint64_t now_ns() {
  timespec t;
  clock_gettime(CLOCK_REALTIME, &t);
  return uint64_t(t.tv_sec) * 1000000000ull + uint64_t(t.tv_nsec);
}
uint64_t mono_ms() {
  timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return uint64_t(t.tv_sec) * 1000ull + uint64_t(t.tv_nsec) / 1000000ull;
}
bool parse_ip(const std::string& s, uint32_t& ip) {
  in_addr a;
  if (inet_pton(AF_INET, s.c_str(), &a) != 1) return false;
  ip = ntohl(a.s_addr);
  return true;
}
std::string ip_str(uint32_t ip) {
  char b[INET_ADDRSTRLEN];
  in_addr a{htonl(ip)};
  inet_ntop(AF_INET, &a, b, sizeof b);
  return b;
}
sockaddr_in sa(uint32_t ip, uint16_t port) {
  sockaddr_in a{};
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(ip);
  a.sin_port = htons(port);
  return a;
}

// Shell codes (0x0100+; the RTL shell on the K7, trsim in software; protocol.md "Event code ranges")
enum : uint16_t {
  kEvRegWrite = 0x0100,  // kind 0x20: register write, peer_ip = BAR0 offset, aux = value
  kEvMdEpoch = 0x0101,   // kind 0x20: MD epoch change, peer_ip = old epoch, aux = new epoch
  kEvBadMagic = 0x0110, kEvBadVersion = 0x0111, kEvBadLength = 0x0112, kEvBadCount = 0x0113, kEvSocket = 0x0117,
  kEvMdGap = 0x0118,     // kind 0x30: MD seq gap, peer_ip = seq received, peer_port = expected (low 16), aux = lost
  kEvOeDup = 0x0119,     // kind 0x30: OE response datagram behind the expected seq (duplicate/replay): dropped
  kEvOeGap = 0x011A,     // kind 0x30: OE response seq ahead of the expected one: logged, still processed
  kEvOeRestart = 0x011F, // kind 0x30: OE response seq more than 1024 behind: exchange restart, resync, processed
};
enum : uint16_t { kEvHdrIn = 1, kEvHdrOut = 2, kEvStats = 1, kEvStatsDecisions = 2 };

// Trader BAR0 registers (k7_trader/README.md, R3's shell): per symbol at E40 + 0x20*s (+0 fv, +4 edge, +8 clip,
// +C max_pos, +10 enable; +14..+1C reserved)
enum : uint32_t {
  kRegLogCtrl = 0xE0C, kRegKill = 0xE10, kRegUser = 0xE14, kRegRate = 0xE18, kRegExMacLo = 0xE1C, kRegExMacHi = 0xE20,
  kRegT2tCtrl = 0xE24, kRegAckTimeout = 0xE3C, kRegSym = 0xE40, kSymStride = 0x20,
};

struct TrSim {
  // config
  uint32_t ex_ip = INADDR_LOOPBACK, bind_ip = INADDR_LOOPBACK, md_ip = INADDR_LOOPBACK;
  uint16_t ex_port = tp::kPortOE, src_port = tp::kTraderSrcPort, md_port = tp::kPortMD;
  std::string log_path;
  bool no_log = false, verbose = false, quiet = false;
  uint32_t stats_ms = 100;
  struct PW { uint8_t id; uint16_t sym; uint32_t v; };
  std::vector<PW> init;

  Strategy st;
  Output out;
  int oe_fd = -1, md_fd = -1;
  FILE* log = nullptr;
  uint32_t log_seq = 0, oe_seq = 0;
  uint32_t log_ctrl = 0x1FF, ex_mac_lo = 0, ex_mac_hi = 0, t2t_ctrl = 0;
  uint16_t dgram_id = 0;
  bool have_md = false;
  uint8_t oe_epoch = 0;     // OE responses: epoch and next expected per-session response seq
  uint32_t oe_expect = 1;
  bool have_oe = false;
  uint32_t oe_dups = 0, oe_gaps = 0, oe_restarts = 0;
  bool have_seq1 = false;  // ts48 of the last processed seq-1 OE datagram (protocol.md "Received OE responses")
  uint64_t seq1_ts48 = 0;
  uint8_t epoch = 0;
  uint32_t expect = 0;
  uint32_t md_dgrams = 0, oe_rx = 0, tx = 0, drops = 0;

  uint16_t next_dgram() { if (++dgram_id == 0) dgram_id = 1; return dgram_id; }
  void write(tp::LogRecord r) {
    int bit = -1;  // LOG_CTRL enable bit of the record's kind
    switch (r.kind) {
      case 0x01: bit = 0; break; case 0x02: bit = 1; break; case 0x03: bit = 2; break; case 0x04: bit = 3; break;
      case 0x05: bit = 4; break; case 0x10: bit = 5; break; case 0x20: bit = 6; break; case 0x30: bit = 7; break;
      case 0x40: bit = 8; break;
    }
    const bool always = r.kind == tp::kLogState && r.code == kEvRegWrite;  // register writes are always logged
    if (!always && bit >= 0 && !(log_ctrl >> bit & 1)) return;
    r.log_seq = ++log_seq;
    if (log) fwrite(&r, sizeof r, 1, log);
  }
  tp::LogRecord rec(uint8_t kind, uint16_t code, uint64_t ts) {
    tp::LogRecord r{};
    r.ts = ts;
    r.component = tp::kCompTrader;
    r.kind = kind;
    r.code = code;
    return r;
  }
  void log_hdr(const tp::Header& h, uint16_t code, uint16_t id, uint32_t ip, uint16_t port, uint64_t ts) {
    tp::LogRecord r = rec(tp::kLogHdr, code, ts);
    r.dgram_id = id; r.peer_ip = ip; r.peer_port = port;
    std::memcpy(r.msg, &h, sizeof h);
    write(r);
  }
  void drop(uint16_t code, uint32_t ip, uint16_t port, uint32_t aux, const void* b, size_t n, uint64_t ts) {
    tp::LogRecord r = rec(tp::kLogError, code, ts);
    r.peer_ip = ip; r.peer_port = port; r.aux = aux;
    if (b) std::memcpy(r.msg, b, std::min<size_t>(n, 32));
    write(r);
    drops++;
  }
  // Writes the model's records of one call: message copies get the datagram id and peer of their datagram. Like the
  // K7's core wrapper, every other core record (0x10 decisions included) gets the id of the input datagram being
  // processed, 0 for a parameter write: simcheck finds an order's trigger 'Q' by it.
  void flush_model(uint16_t in_id, uint32_t ip, uint16_t port, const std::vector<uint16_t>& out_ids, uint64_t rx_ts) {
    size_t oi = 0;
    for (auto r : out.log) {
      r.dgram_id = in_id;
      if (r.kind == tp::kLogMdIn || r.kind == tp::kLogOeIn) { r.peer_ip = ip; r.peer_port = port; }
      if (r.kind == tp::kLogOeOut) {
        r.dgram_id = out_ids[oi++]; r.peer_ip = ex_ip; r.peer_port = ex_port;
        r.aux = uint32_t(std::min<uint64_t>(now_ns() - rx_ts, 0xFFFFFFFFu));  // tick-to-trade, ns in software
      }
      write(r);
    }
  }
  // Sends every order of `out`, one per datagram, and returns their datagram ids.
  std::vector<uint16_t> send_orders(uint64_t rx_ts, uint64_t* t2t) {
    std::vector<uint16_t> ids;
    for (auto& o : out.orders) {
      uint8_t buf[tp::kHdrBytes + tp::kMsgBytes];
      tp::Header h{};
      h.magic = tp::kMagicOE; h.count = 1; h.version = tp::kVersion; h.seq = ++oe_seq;
      tp::set_ts48(h, now_ns());
      std::memcpy(buf, &h, sizeof h);
      std::memcpy(buf + tp::kHdrBytes, o.raw, tp::kMsgBytes);
      sockaddr_in to = sa(ex_ip, ex_port);
      const uint16_t id = next_dgram();
      if (sendto(oe_fd, buf, sizeof buf, 0, (sockaddr*)&to, sizeof to) < 0) drop(kEvSocket, ex_ip, ex_port, uint32_t(errno), &h, sizeof h, now_ns());
      else tx++;
      if (t2t) *t2t = now_ns() - rx_ts;
      ids.push_back(id);
      log_hdr(h, kEvHdrOut, id, ex_ip, ex_port, now_ns());
      if (verbose) std::printf("-> O %c sym %u %u@%u tok %u\n", o.enter.side, o.enter.symbol, o.enter.qty, o.enter.price, o.enter.token);
    }
    return ids;
  }
  bool header_ok(const uint8_t* buf, size_t n, uint16_t magic, uint32_t ip, uint16_t port, uint64_t ts, tp::Header& h) {
    if (n < sizeof h) { drop(kEvBadLength, ip, port, uint32_t(n), buf, n, ts); return false; }
    std::memcpy(&h, buf, sizeof h);
    if (h.magic != magic) { drop(kEvBadMagic, ip, port, h.magic, buf, n, ts); return false; }
    if (h.version != tp::kVersion) { drop(kEvBadVersion, ip, port, h.version, buf, n, ts); return false; }
    if (h.count > tp::kMaxMsgsPerDgram) { drop(kEvBadCount, ip, port, h.count, buf, n, ts); return false; }
    if (n != size_t(tp::kHdrBytes + tp::kMsgBytes * h.count)) { drop(kEvBadLength, ip, port, uint32_t(n), buf, n, ts); return false; }
    return true;
  }

  // MD receive rules (protocol.md "Received market data"): epoch change -> tops unknown, expect seq 1; seq gap ->
  // tops unknown, log 0x30; SNAPSHOT datagrams don't advance seq, and a snapshot seq above the expected one is a gap.
  void on_md_dgram(const uint8_t* buf, size_t n, uint32_t ip, uint16_t port) {
    const uint64_t ts = now_ns();
    tp::Header h;
    if (!header_ok(buf, n, tp::kMagicMD, ip, port, ts, h)) return;
    md_dgrams++;
    const uint16_t id = next_dgram();
    log_hdr(h, kEvHdrIn, id, ip, port, ts);
    MdFlags f;
    f.snapshot = (h.flags & tp::kFlagSnapshot) != 0;
    if (!have_md) {
      have_md = true;
      epoch = h.epoch;
      expect = h.seq;
    } else if (h.epoch != epoch) {
      f.epoch_change = true;
      tp::LogRecord er = rec(tp::kLogState, kEvMdEpoch, ts);
      er.peer_ip = epoch; er.aux = h.epoch;
      write(er);
      epoch = h.epoch;
      expect = 1;
    }
    if (h.seq != expect) {
      f.gap = true;
      tp::LogRecord r = rec(tp::kLogError, kEvMdGap, ts);
      r.peer_ip = h.seq; r.peer_port = uint16_t(expect); r.aux = h.seq - expect;
      write(r);
    }
    expect = f.snapshot ? h.seq : h.seq + h.count;
    for (int i = 0; i < h.count; i++) {
      tp::Msg m;
      std::memcpy(m.raw, buf + tp::kHdrBytes + i * tp::kMsgBytes, tp::kMsgBytes);
      MdFlags fi = f;
      if (i) fi.gap = fi.epoch_change = false;  // flags go with the datagram's first message
      st.on_md(m, fi, ts, out);
      auto ids = send_orders(ts, nullptr);
      flush_model(id, ip, port, ids, ts);
    }
  }

  void on_oe_dgram(const uint8_t* buf, size_t n, uint32_t ip, uint16_t port) {
    const uint64_t ts = now_ns();
    tp::Header h;
    if (!header_ok(buf, n, tp::kMagicOE, ip, port, ts, h)) return;
    oe_rx++;
    const uint16_t id = next_dgram();
    log_hdr(h, kEvHdrIn, id, ip, port, ts);
    // response seq (protocol.md "Received OE responses"): behind = duplicate/replay, dropped; ahead = gap
    if (!have_oe || h.epoch != oe_epoch) { have_oe = true; oe_epoch = h.epoch; oe_expect = 1; have_seq1 = false; }
    if (h.count) {
      const int32_t d = int32_t(h.seq - oe_expect);
      const uint64_t ts48 = tp::get_ts48(h);
      // far behind, or back at seq 1 with a new header timestamp: an exchange restart; resync, deliver. A seq-1
      // datagram with the stored timestamp is a byte-identical duplicate.
      if (d < -1024 || (d < 0 && h.seq == 1 && !(have_seq1 && ts48 == seq1_ts48))) {
        oe_restarts++;
        tp::LogRecord r = rec(tp::kLogError, kEvOeRestart, ts);
        r.dgram_id = id; r.peer_ip = h.seq; r.peer_port = uint16_t(oe_expect); r.aux = h.count;
        write(r);
        if (!quiet) std::printf("!! OE response seq restart: seq %u, expected %u: resynced\n", h.seq, oe_expect);
      } else if (d < 0) {
        oe_dups++;
        tp::LogRecord r = rec(tp::kLogError, kEvOeDup, ts);
        r.dgram_id = id; r.peer_ip = h.seq; r.peer_port = uint16_t(oe_expect); r.aux = h.count;
        write(r);
        if (!quiet) std::printf("!! duplicate OE response datagram seq %u (expected %u): dropped\n", h.seq, oe_expect);
        return;
      }
      if (d > 0) {
        oe_gaps++;
        tp::LogRecord r = rec(tp::kLogError, kEvOeGap, ts);
        r.dgram_id = id; r.peer_ip = h.seq; r.peer_port = uint16_t(oe_expect); r.aux = uint32_t(d);
        write(r);
        if (!quiet) std::printf("!! OE response gap: seq %u, expected %u\n", h.seq, oe_expect);
      }
      oe_expect = h.seq + h.count;
      if (h.seq == 1) { have_seq1 = true; seq1_ts48 = ts48; }
    }
    for (int i = 0; i < h.count; i++) {
      tp::Msg m;
      std::memcpy(m.raw, buf + tp::kHdrBytes + i * tp::kMsgBytes, tp::kMsgBytes);
      st.on_oe(m, ts, out);
      flush_model(id, ip, port, {}, ts);
      if (verbose) {
        if (m.type == 'E') std::printf("<- E sym %u %u@%u leaves %u pos %lld\n", m.executed.symbol, m.executed.qty, m.executed.price, m.executed.leaves, (long long)st.position(m.executed.symbol));
        else std::printf("<- %c sym %u tok %u\n", m.type, m.raw[4] | (m.raw[5] << 8), m.raw[8] | (m.raw[9] << 8) | (m.raw[10] << 16) | (unsigned(m.raw[11]) << 24));
      }
    }
  }

  void param(uint8_t id, uint16_t sym, uint32_t v) {
    const uint64_t ts = now_ns();
    st.on_param(id, sym, v, ts, out);
    auto ids = send_orders(ts, nullptr);
    flush_model(0, 0, 0, ids, ts);
  }

  void stats(bool print) {
    const Stats& s = st.stats();
    tp::LogRecord r = rec(tp::kLogStats, kEvStats, now_ns());
    const uint32_t w[8] = {s.orders, s.fills, s.filled_qty, s.rejects, s.gaps, s.epochs, s.timeouts, md_dgrams};
    std::memcpy(r.msg, w, sizeof w);
    r.peer_ip = oe_rx; r.peer_port = uint16_t(drops); r.aux = tx;
    write(r);
    tp::LogRecord d = rec(tp::kLogStats, kEvStatsDecisions, r.ts);  // every evaluation by reason (0x10 is deduped)
    std::memcpy(d.msg, &s.decisions[1], 8 * sizeof(uint32_t));
    d.peer_ip = s.late; d.aux = s.unmatched;
    write(d);
    if (log) fflush(log);
    if (print) {
      std::printf("stats: orders %u fills %u qty %u rejects %u gaps %u epochs %u timeouts %u late %u unmatched %u md %u drops %u oe dup %u gap %u restart %u |",
                  s.orders, s.fills, s.filled_qty, s.rejects, s.gaps, s.epochs, s.timeouts, s.late, s.unmatched, md_dgrams, drops,
                  oe_dups, oe_gaps, oe_restarts);
      for (uint16_t k = 0; k < tp::kNumSymbols; k++)
        std::printf(" s%u pos %lld edge %lld/%lld", k, (long long)st.position(k), (long long)st.edge_buy(k), (long long)st.edge_sell(k));
      std::printf("\n");
      std::fflush(stdout);
    }
  }

  // A BAR0 register write (R3's map): RW registers are logged 0x20/0x0100 (peer_ip = offset, aux = value), then
  // applied (the strategy gets its param_wr); LOG_CTRL is logged after it takes effect. Others: ignored, not logged.
  void reg_write(uint32_t off, uint32_t v) {
    const uint64_t ts = now_ns();
    auto logw = [&] { tp::LogRecord r = rec(tp::kLogState, kEvRegWrite, ts); r.peer_ip = off; r.aux = v; write(r); };
    static const uint8_t sym_ids[5] = {kPFv, kPEdge, kPClip, kPMaxPos, kPEnable};
    if (off == kRegLogCtrl) { log_ctrl = v & 0x1FF; logw(); std::printf("LOG_CTRL = 0x%03x\n", log_ctrl); return; }
    if (off == kRegExMacLo || off == kRegExMacHi || off == kRegT2tCtrl) {
      logw();
      (off == kRegExMacLo ? ex_mac_lo : off == kRegExMacHi ? ex_mac_hi : t2t_ctrl) = v;  // no effect in software
      return;
    }
    uint8_t id = 0;
    uint16_t sym = 0;
    if (off == kRegKill) id = kPKill;
    else if (off == kRegUser) id = kPUser;
    else if (off == kRegRate) id = kPRate;
    else if (off == kRegAckTimeout) id = kPAckTimeout;
    else if (off >= kRegSym && off < kRegSym + kSymStride * tp::kNumSymbols && (off & 3) == 0 &&
             (off - kRegSym) % kSymStride < 0x14) {
      sym = uint16_t((off - kRegSym) / kSymStride);
      id = sym_ids[((off - kRegSym) % kSymStride) / 4];
    }
    if (!id) { std::printf("0x%03x: read-only or reserved, write ignored (not logged)\n", off); return; }
    logw();
    param(id, sym, v);
  }

  void command(const std::string& line) {
    char c[32] = {0}, sa_[32] = {0}, sb[32] = {0};
    int n = std::sscanf(line.c_str(), "%31s %31s %31s", c, sa_, sb);
    std::string cmd = n >= 1 ? c : "";
    const uint32_t a = uint32_t(std::strtoul(sa_, nullptr, 0)), b = uint32_t(std::strtoul(sb, nullptr, 0));
    auto symreg = [&](uint32_t field) { return kRegSym + kSymStride * a + 4 * field; };
    if (cmd.empty()) return;
    if (a >= tp::kNumSymbols && (cmd == "fv" || cmd == "edge" || cmd == "clip" || cmd == "maxpos" || cmd == "enable")) {
      std::printf("bad symbol\n");
      return;
    }
    if (cmd == "w" && n == 3) reg_write(a, b);
    else if (cmd == "fv" && n == 3) reg_write(symreg(0), b);
    else if (cmd == "edge" && n == 3) reg_write(symreg(1), b);
    else if (cmd == "clip" && n == 3) reg_write(symreg(2), b);
    else if (cmd == "maxpos" && n == 3) reg_write(symreg(3), b);
    else if (cmd == "enable" && n == 3) reg_write(symreg(4), b);
    else if (cmd == "kill" && n == 2) reg_write(kRegKill, a);
    else if (cmd == "user" && n == 2) reg_write(kRegUser, a);
    else if (cmd == "rate" && n == 2) reg_write(kRegRate, a);
    else if (cmd == "acktimeout" && n == 2) reg_write(kRegAckTimeout, a);
    else if (cmd == "stats") stats(true);
    else if (cmd == "quit" || cmd == "exit") g_stop = 1;
    else std::printf("commands: w OFFSET VALUE | fv S V | edge S V | clip S V | maxpos S V | enable S 0|1 | kill 0|1 | user N | rate N | acktimeout US | stats | quit\n");
  }

  int run() {
    if (!no_log) {
      if (log_path.empty()) {
        char b[64];
        time_t t = time(nullptr);
        strftime(b, sizeof b, "trsim-%Y%m%d.log", localtime(&t));
        log_path = b;
      }
      log = std::fopen(log_path.c_str(), "ab");
      if (!log) { std::perror(log_path.c_str()); return 1; }
    }
    oe_fd = socket(AF_INET, SOCK_DGRAM, 0);
    md_fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (oe_fd < 0 || md_fd < 0) { std::perror("socket"); return 1; }
    sockaddr_in a = sa(bind_ip, src_port);
    if (bind(oe_fd, (sockaddr*)&a, sizeof a) < 0) { std::perror("bind OE source port"); return 1; }
    int big = 4 << 20;
    setsockopt(md_fd, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
    sockaddr_in m = sa(md_ip, md_port);
    if (bind(md_fd, (sockaddr*)&m, sizeof m) < 0) { std::perror("bind MD port"); return 1; }
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    for (auto& p : init) {  // command-line params go through the registers too (logged as writes)
      static const uint32_t field[6] = {0, 0, 1, 2, 3, 4};
      uint32_t off = p.id == kPKill ? kRegKill : p.id == kPUser ? kRegUser : p.id == kPRate ? kRegRate
                   : p.id == kPAckTimeout ? kRegAckTimeout : kRegSym + kSymStride * p.sym + 4 * field[p.id];
      reg_write(off, p.v);
    }
    {  // OE heartbeat: creates the session at the exchange before the first order
      tp::Header h{};
      h.magic = tp::kMagicOE; h.version = tp::kVersion; h.seq = ++oe_seq;
      tp::set_ts48(h, now_ns());
      sockaddr_in to = sa(ex_ip, ex_port);
      if (sendto(oe_fd, &h, sizeof h, 0, (sockaddr*)&to, sizeof to) >= 0) tx++;
      log_hdr(h, kEvHdrOut, next_dgram(), ex_ip, ex_port, now_ns());
    }
    if (!quiet) {
      std::printf("trsim: exchange %s:%u from %s:%u, MD on %s:%u, user %u, rate %u/ms, ack timeout %u us%s, log %s\n",
                  ip_str(ex_ip).c_str(), ex_port, ip_str(bind_ip).c_str(), src_port, ip_str(md_ip).c_str(), md_port, st.user(),
                  st.rate(), st.ack_timeout_us(), st.kill() ? ", KILL" : "", no_log ? "(off)" : log_path.c_str());
      for (uint16_t s = 0; s < tp::kNumSymbols; s++) {
        const auto& p = st.params(s);
        if (p.enable || p.fv) std::printf("  sym %u: fv %u edge %u clip %u max_pos %u %s\n", s, p.fv, p.edge, p.clip, p.max_pos, p.enable ? "enabled" : "disabled");
      }
      std::fflush(stdout);
    }
    uint64_t next_stats = mono_ms() + stats_ms;
    std::string line;
    bool stdin_open = true;
    uint8_t buf[2048];
    while (!g_stop) {
      uint64_t t = mono_ms();
      if (t >= next_stats) { stats(false); next_stats = t + stats_ms; }
      pollfd p[3] = {{md_fd, POLLIN, 0}, {oe_fd, POLLIN, 0}, {0, POLLIN, 0}};
      int rc = poll(p, stdin_open ? 3 : 2, int(next_stats > t ? next_stats - t : 0));
      if (rc < 0) { if (errno == EINTR) continue; std::perror("poll"); break; }
      for (int k = 0; k < 2; k++) {
        if (!(p[k].revents & POLLIN)) continue;
        for (int j = 0; j < 64; j++) {
          sockaddr_in from{};
          socklen_t fl = sizeof from;
          ssize_t n = recvfrom(k ? oe_fd : md_fd, buf, sizeof buf, MSG_DONTWAIT, (sockaddr*)&from, &fl);
          if (n < 0) break;
          if (k) on_oe_dgram(buf, size_t(n), ntohl(from.sin_addr.s_addr), ntohs(from.sin_port));
          else on_md_dgram(buf, size_t(n), ntohl(from.sin_addr.s_addr), ntohs(from.sin_port));
        }
      }
      if (stdin_open && (p[2].revents & (POLLIN | POLLHUP))) {
        char cb[512];
        ssize_t n = read(0, cb, sizeof cb);
        if (n <= 0) stdin_open = false;
        else for (ssize_t i = 0; i < n; i++) { if (cb[i] == '\n') { command(line); line.clear(); } else line += cb[i]; }
      }
    }
    stats(!quiet);
    if (log) std::fclose(log);
    return 0;
  }
};

bool parse_hostport(const std::string& s, uint32_t& ip, uint16_t& port) {
  auto c = s.find(':');
  if (c != std::string::npos) port = uint16_t(std::strtoul(s.c_str() + c + 1, nullptr, 0));
  return parse_ip(s.substr(0, c), ip);
}

// --sym S:fv=F,edge=E,clip=C,max_pos=M,enable=1
bool parse_sym(const std::string& s, std::vector<TrSim::PW>& v) {
  auto c = s.find(':');
  if (c == std::string::npos) return false;
  uint16_t sym = uint16_t(std::strtoul(s.c_str(), nullptr, 0));
  std::string rest = s.substr(c + 1);
  size_t i = 0;
  while (i < rest.size()) {
    size_t j = rest.find(',', i);
    std::string kv = rest.substr(i, j == std::string::npos ? std::string::npos : j - i);
    auto e = kv.find('=');
    if (e == std::string::npos) return false;
    std::string k = kv.substr(0, e);
    uint32_t val = uint32_t(std::strtoul(kv.c_str() + e + 1, nullptr, 0));
    uint8_t id = k == "fv" ? kPFv : k == "edge" ? kPEdge : k == "clip" ? kPClip : k == "max_pos" ? kPMaxPos
               : k == "enable" ? kPEnable : 0;
    if (!id) return false;
    v.push_back({id, sym, val});
    if (j == std::string::npos) break;
    i = j + 1;
  }
  return true;
}

void usage() {
  std::fprintf(stderr,
               "usage: trsim [--host IP] [--port 9000] [--bind IP] [--src-port 9200] [--md-bind IP:PORT]\n"
               "             [--log FILE | --no-log] [--user N] [--rate N] [--ack-timeout US] [--kill]\n"
               "             [--sym S:fv=F,edge=E,clip=C,max_pos=M,enable=0|1]... [--stats-ms 100] [-v] [--quiet]\n"
               "stdin: w OFFSET VALUE | fv S V | edge S V | clip S V | maxpos S V | enable S 0|1 | kill 0|1 | user N | rate N | stats | quit\n");
}

}  // namespace

int main(int argc, char** argv) {
  TrSim x;
  std::vector<TrSim::PW> globals, syms;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i];
    auto val = [&]() -> std::string { if (i + 1 >= argc) { usage(); std::exit(2); } return argv[++i]; };
    if (a == "--host") { if (!parse_ip(val(), x.ex_ip)) { usage(); return 2; } }
    else if (a == "--port") x.ex_port = uint16_t(std::strtoul(val().c_str(), nullptr, 0));
    else if (a == "--bind") { if (!parse_ip(val(), x.bind_ip)) { usage(); return 2; } }
    else if (a == "--src-port") x.src_port = uint16_t(std::strtoul(val().c_str(), nullptr, 0));
    else if (a == "--md-bind") { if (!parse_hostport(val(), x.md_ip, x.md_port)) { usage(); return 2; } }
    else if (a == "--log") x.log_path = val();
    else if (a == "--no-log") x.no_log = true;
    else if (a == "--user") globals.push_back({kPUser, 0, uint32_t(std::strtoul(val().c_str(), nullptr, 0))});
    else if (a == "--rate") globals.push_back({kPRate, 0, uint32_t(std::strtoul(val().c_str(), nullptr, 0))});
    else if (a == "--ack-timeout") globals.push_back({kPAckTimeout, 0, uint32_t(std::strtoul(val().c_str(), nullptr, 0))});
    else if (a == "--kill") globals.push_back({kPKill, 0, 1});
    else if (a == "--sym") { if (!parse_sym(val(), syms)) { usage(); return 2; } }
    else if (a == "--stats-ms") x.stats_ms = uint32_t(std::max(1ul, std::strtoul(val().c_str(), nullptr, 0)));
    else if (a == "-v") x.verbose = true;
    else if (a == "--quiet") x.quiet = true;
    else { usage(); return 2; }
  }
  if (x.src_port == tp::kPortMD) { std::fprintf(stderr, "trsim: 9100 is the MD port, not a source port\n"); return 2; }
  x.init = globals;  // globals first, then per-symbol params (enable last in each --sym is the user's choice)
  x.init.insert(x.init.end(), syms.begin(), syms.end());
  setvbuf(stdout, nullptr, _IOLBF, 0);
  return x.run();
}
