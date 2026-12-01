// exsim.cpp - software exchange: MatchEngine behind UDP (protocol version 2, spec rev 3), for testing oec and the
// trader logic without hardware. Linux, single-threaded, poll() loop.
//
//   exsim [--bind IP] [--port 9000] [--md-dest IP[:PORT]]... (alias --md) [--log FILE | --no-log] [--band-base B] [--band SYM=B]...
//         [--halt SYM]... [--lane N] [--hb-ms 1] [--stats-ms 100] [--cap SLOTS] [-v] [--quiet]
//
// Defaults: OE on 127.0.0.1:9000, MD to 127.0.0.1:9100, log exsim-<date>.log (appended), band base 10000.
// stdin commands (one per line): w OFFSET VALUE (a BAR0 register write, ku5p_exchange/README.md) | clear |
//   halt SYM | resume SYM | band SYM BASE | snap MS (shorthands for register writes) | stats | quit
// See model/README.md for the behaviour and the log event codes.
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

#include "match_engine.h"

using namespace tx;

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

struct Session {
  Tag tag;
  uint32_t next_seq;  // OE message counter: the first response message of a session in an epoch is 1
};
struct Dest {  // one MD destination = one lane's MD_DST_* registers
  uint32_t ip;
  uint16_t port;
  bool en = true;
  bool cli = true;                  // from --md-dest (no MAC); false once configured through MD_DST_* registers
  uint32_t mac_lo = 0, mac_hi = 0;  // UDP sockets don't use them, but the zero-MAC rule does
  // ku5p_exchange/README.md: an enabled destination with an all-zero MAC is never sent to (register-configured
  // lanes only: a --md-dest destination has no MAC)
  bool sends() const { return en && (cli || mac_lo != 0 || (mac_hi & 0xFFFF) != 0); }
};

// BAR0 trading registers that exsim implements (ku5p_exchange/README.md "BAR0 trading registers")
enum : uint32_t {
  kRegLogCtrl = 0xE0C, kRegClear = 0xE10, kRegSnapMs = 0xE14, kRegBand = 0xE40, kRegHalt = 0xE44, kRegMdDst = 0xE80,
  kClearMagic = 0x434C5221,  // "CLR!"
};

struct ExSim {
  // config
  uint32_t bind_ip = INADDR_LOOPBACK;
  uint16_t port = tp::kPortOE;
  std::vector<Dest> md_dst;
  std::string log_path;
  bool no_log = false, verbose = false, quiet = false;
  uint8_t lane = 0;
  uint32_t hb_ms = 1, stats_ms = 100, cap = tp::kOrderSlots, band_base = tp::kDefaultBandBase;
  std::vector<std::pair<uint16_t, uint32_t>> bands;
  std::vector<uint16_t> halts;

  // state
  MatchEngine* me = nullptr;
  int fd = -1, md_fd = -1;
  FILE* log = nullptr;
  uint32_t log_seq = 0;
  uint32_t log_ctrl = 0x1FF;  // LOG_CTRL: enable bits for kinds 0x01..0x05, 0x10, 0x20, 0x30, 0x40
  uint16_t dgram_id = 0, in_dgram = 0;
  uint32_t md_seq = 1;
  std::vector<Session> sessions;
  Output out;
  uint32_t rx_dgrams = 0, tx_dgrams = 0, rx_msgs = 0, drops = 0;

  uint16_t next_dgram() { if (++dgram_id == 0) dgram_id = 1; return dgram_id; }
  static int kind_bit(uint8_t k) {
    switch (k) {
      case 0x01: return 0; case 0x02: return 1; case 0x03: return 2; case 0x04: return 3; case 0x05: return 4;
      case 0x10: return 5; case 0x20: return 6; case 0x30: return 7; case 0x40: return 8;
      default: return -1;
    }
  }
  void write_log(tp::LogRecord r) {
    // register-write records are always logged (protocol.md); everything else follows LOG_CTRL
    const int b = kind_bit(r.kind);
    if (!(r.kind == tp::kLogState && r.code == kEvRegWrite) && b >= 0 && !(log_ctrl >> b & 1)) return;
    r.log_seq = ++log_seq;
    if (log) fwrite(&r, sizeof r, 1, log);
  }
  tp::LogRecord rec(uint8_t kind, uint16_t code, uint64_t ts) {
    tp::LogRecord r{};
    r.ts = ts;
    r.component = tp::kCompExchange;
    r.kind = kind;
    r.port = lane;
    r.code = code;
    return r;
  }
  void log_hdr(const tp::Header& h, uint16_t code, uint16_t id, uint32_t ip, uint16_t pport, uint64_t ts) {
    tp::LogRecord r = rec(tp::kLogHdr, code, ts);
    r.dgram_id = id;
    r.peer_ip = ip;
    r.peer_port = pport;
    std::memcpy(r.msg, &h, sizeof h);
    write_log(r);
  }
  void log_err(uint16_t code, uint32_t ip, uint16_t pport, uint32_t aux, const void* bytes, size_t n, uint64_t ts) {
    tp::LogRecord r = rec(tp::kLogError, code, ts);
    r.peer_ip = ip;
    r.peer_port = pport;
    r.aux = aux;
    if (bytes) std::memcpy(r.msg, bytes, std::min<size_t>(n, 32));
    write_log(r);
    drops++;
    if (!quiet) std::printf("drop: code %u from %s:%u (aux %u)\n", code, ip_str(ip).c_str(), pport, aux);
  }
  tp::Header hdr(uint16_t magic, uint8_t count, uint32_t seq, uint8_t epoch, uint8_t flags = 0) {
    tp::Header h{};
    h.magic = magic;
    h.count = count;
    h.version = tp::kVersion;
    h.seq = seq;
    h.epoch = epoch;
    h.flags = flags;
    tp::set_ts48(h, now_ns());
    return h;
  }
  Session* find_session(Tag t) {
    for (auto& s : sessions) if (s.tag == t) return &s;
    return nullptr;
  }
  // Fault injection (test scenarios only; every injected fault is logged as 0x30/0x0130, aux = 1 OE drop,
  // 2 OE delay, 3 MD drop, peer = the destination): OE response datagrams to --fault-port can be dropped every Nth
  // or delayed; MD datagrams to one lane (or all) can be dropped every Nth.
  uint16_t fault_port = tp::kTraderSrcPort;
  uint32_t drop_oe_every = 0, delay_oe_us = 0, drop_md_every = 0;
  int drop_md_lane = -1;
  uint64_t n_oe_fault = 0, n_md_fault[8] = {};
  struct Delayed { uint64_t due_ms; uint32_t ip; uint16_t port; std::vector<uint8_t> bytes; };
  std::vector<Delayed> delayed;
  void fault_log(uint32_t what, uint32_t ip, uint16_t port, const tp::Header& h) {
    tp::LogRecord r = rec(tp::kLogError, kEvFault, now_ns());
    r.peer_ip = ip; r.peer_port = port; r.aux = what;
    std::memcpy(r.msg, &h, sizeof h);
    write_log(r);
  }
  void raw_send(int sock, uint32_t ip, uint16_t pport, const uint8_t* buf, size_t len, const tp::Header& h) {
    sockaddr_in to = sa(ip, pport);
    if (sendto(sock, buf, len, 0, (sockaddr*)&to, sizeof to) < 0) {
      // ECONNREFUSED on loopback just means nobody listens (e.g. no MD consumer): count it, don't spam stdout
      tp::LogRecord r = rec(tp::kLogError, kEvSocket, now_ns());
      r.peer_ip = ip; r.peer_port = pport; r.aux = uint32_t(errno);
      std::memcpy(r.msg, &h, sizeof h);
      write_log(r);
    } else {
      tx_dgrams++;
    }
  }
  void release_delayed() {
    const uint64_t t = mono_ms();
    for (size_t i = 0; i < delayed.size();) {
      if (delayed[i].due_ms <= t) {
        tp::Header h;
        std::memcpy(&h, delayed[i].bytes.data(), sizeof h);
        raw_send(fd, delayed[i].ip, delayed[i].port, delayed[i].bytes.data(), delayed[i].bytes.size(), h);
        delayed.erase(delayed.begin() + long(i));
      } else {
        i++;
      }
    }
  }
  void send_dgram(uint32_t ip, uint16_t pport, const tp::Header& h, const tp::Msg* msgs, int n, int sock, int lane = -1) {
    uint8_t buf[tp::kHdrBytes + tp::kMaxMsgsPerDgram * tp::kMsgBytes];
    std::memcpy(buf, &h, sizeof h);
    for (int i = 0; i < n; i++) std::memcpy(buf + tp::kHdrBytes + i * tp::kMsgBytes, msgs[i].raw, tp::kMsgBytes);
    const size_t len = size_t(tp::kHdrBytes + n * tp::kMsgBytes);
    if (sock == fd && pport == fault_port && (drop_oe_every || delay_oe_us)) {
      if (drop_oe_every && ++n_oe_fault % drop_oe_every == 0) { fault_log(1, ip, pport, h); return; }
      if (delay_oe_us) {  // FIFO order is kept: every datagram to the port gets the same delay
        fault_log(2, ip, pport, h);
        delayed.push_back({mono_ms() + (delay_oe_us + 999) / 1000, ip, pport, std::vector<uint8_t>(buf, buf + len)});
        return;
      }
    }
    if (sock == md_fd && drop_md_every && lane >= 0 && lane < 8 && (drop_md_lane < 0 || lane == drop_md_lane) &&
        ++n_md_fault[lane] % drop_md_every == 0) {
      fault_log(3, ip, pport, h);
      return;
    }
    raw_send(sock, ip, pport, buf, len, h);
  }

  // Sends the engine output of one event: OE responses grouped per session in order (<= 40 per datagram), MD to
  // every destination (<= 40 per datagram; the 'Q's are last so they land in the last one). Then writes the
  // engine's log records with their datagram ids, then the output header records (one per MD copy).
  void publish(uint8_t epoch) {
    struct Pending { tp::Header h; uint32_t ip; uint16_t port; uint16_t id; uint64_t sent; };
    std::vector<Pending> hdrs;
    std::vector<uint16_t> oe_id(out.oe.size()), md_id(out.md.size());
    std::vector<bool> done(out.oe.size(), false);
    for (size_t i = 0; i < out.oe.size(); i++) {
      if (done[i]) continue;
      const Tag t = out.oe[i].dst;
      Session* s = find_session(t);
      std::vector<size_t> idx;
      for (size_t k = i; k < out.oe.size(); k++)
        if (!done[k] && out.oe[k].dst == t) { idx.push_back(k); done[k] = true; }
      for (size_t b = 0; b < idx.size(); b += tp::kMaxMsgsPerDgram) {
        const int n = int(std::min<size_t>(tp::kMaxMsgsPerDgram, idx.size() - b));
        tp::Msg msgs[tp::kMaxMsgsPerDgram];
        const uint16_t id = next_dgram();
        for (int k = 0; k < n; k++) { msgs[k] = out.oe[idx[b + k]].msg; oe_id[idx[b + k]] = id; }
        uint32_t seq = 0;
        if (s) { seq = s->next_seq; s->next_seq += uint32_t(n); }
        tp::Header h = hdr(tp::kMagicOE, uint8_t(n), seq, epoch);
        send_dgram(tag_ip(t), tag_port(t), h, msgs, n, fd);
        hdrs.push_back({h, tag_ip(t), tag_port(t), id, now_ns()});
      }
    }
    for (size_t b = 0; b < out.md.size(); b += tp::kMaxMsgsPerDgram) {
      const int n = int(std::min<size_t>(tp::kMaxMsgsPerDgram, out.md.size() - b));
      const uint16_t id = next_dgram();
      for (int k = 0; k < n; k++) md_id[b + k] = id;
      tp::Header h = hdr(tp::kMagicMD, uint8_t(n), md_seq, epoch);
      md_seq += uint32_t(n);
      for (auto& d : md_dst) {
        if (!d.sends()) continue;
        send_dgram(d.ip, d.port, h, &out.md[b], n, md_fd, int(&d - md_dst.data()));
        hdrs.push_back({h, d.ip, d.port, id, now_ns()});
      }
    }
    size_t io = 0, im = 0;
    for (auto r : out.log) {
      if (r.kind == tp::kLogOeOut) r.dgram_id = oe_id[io++];
      else if (r.kind == tp::kLogMdOut) r.dgram_id = md_id[im++];
      else if (r.kind == tp::kLogOeIn) r.dgram_id = in_dgram;
      write_log(r);
    }
    for (auto& p : hdrs) log_hdr(p.h, kEvHdrOut, p.id, p.ip, p.port, p.sent);  // ts = when it was sent
    if (verbose) {
      for (auto& o : out.oe) print("OE>", o.msg, false, o.dst);
      for (auto& m : out.md) print("MD>", m, true, 0);
    }
  }

  void handle_dgram(const uint8_t* buf, size_t n, uint32_t ip, uint16_t pport) {
    const uint64_t ts = now_ns();
    rx_dgrams++;
    tp::Header h{};
    if (n < sizeof h) return log_err(kEvBadLength, ip, pport, uint32_t(n), buf, n, ts);
    std::memcpy(&h, buf, sizeof h);
    if (h.magic != tp::kMagicOE) return log_err(kEvBadMagic, ip, pport, h.magic, buf, n, ts);
    if (h.version != tp::kVersion) return log_err(kEvBadVersion, ip, pport, h.version, buf, n, ts);
    if (h.count > tp::kMaxMsgsPerDgram) return log_err(kEvBadCount, ip, pport, h.count, buf, n, ts);
    if (n != size_t(tp::kHdrBytes + tp::kMsgBytes * h.count)) return log_err(kEvBadLength, ip, pport, uint32_t(n), buf, n, ts);
    const Tag tag = make_tag(lane, ip, pport);
    if (!find_session(tag)) {
      if (sessions.size() >= size_t(tp::kSessions)) return log_err(kEvSessionsFull, ip, pport, uint32_t(sessions.size()), buf, n, ts);
      sessions.push_back({tag, 1});
      if (!quiet) std::printf("session %zu: %s:%u\n", sessions.size() - 1, ip_str(ip).c_str(), pport);
    }
    in_dgram = next_dgram();
    log_hdr(h, kEvHdrIn, in_dgram, ip, pport, ts);
    for (int i = 0; i < h.count; i++) {
      tp::Msg m;
      std::memcpy(m.raw, buf + tp::kHdrBytes + i * tp::kMsgBytes, tp::kMsgBytes);
      rx_msgs++;
      if (verbose) print("OE<", m, false, tag);
      const uint8_t epoch = me->epoch();
      me->process(m, tag, now_ns(), out);
      publish(epoch);
    }
  }

  void do_clear() {
    const uint64_t ts = now_ns();
    const uint8_t epoch = me->epoch();
    me->clear(ts, out);
    publish(epoch);  // the cancels and 'Q's go out in the old epoch, with the old session seqs
    md_seq = 1;
    sessions.clear();
    if (!quiet) std::printf("CLEAR: %zu orders canceled, epoch %u\n", out.oe.size(), me->epoch());
  }

  // Heartbeat / snapshot: one 'Q' per symbol, SNAPSHOT flag, seq = next MD seq (not consumed).
  void snapshot() {
    const uint64_t ts = now_ns();
    me->snapshot(ts, out, lane);  // CTRL 'S': one 'Q' per symbol
    const uint16_t id = next_dgram();
    tp::Header h = hdr(tp::kMagicMD, uint8_t(out.md.size()), md_seq, me->epoch(), tp::kFlagSnapshot);
    for (auto& d : md_dst)
      if (d.sends()) send_dgram(d.ip, d.port, h, out.md.data(), int(out.md.size()), md_fd, int(&d - md_dst.data()));
    for (auto& m : out.md) {
      tp::LogRecord r = rec(tp::kLogMdOut, 0, ts);
      r.dgram_id = id;
      std::memcpy(r.msg, m.raw, 32);
      write_log(r);
    }
    for (auto& d : md_dst) if (d.sends()) log_hdr(h, kEvHdrOut, id, d.ip, d.port, ts);
  }

  // Stats record (kind 0x40 code 1): msg words orders, fills, cancels, rejects, live, next MD seq, rx dgrams,
  // tx dgrams; peer_ip = rx msgs, peer_port = sessions, aux = drops.
  void stats(bool print_it) {
    const auto& st = me->stats();
    tp::LogRecord r = rec(tp::kLogStats, kEvStats, now_ns());
    const uint32_t w[8] = {st.orders, st.fills, st.cancels, st.rejects, me->live(), md_seq, rx_dgrams, tx_dgrams};
    std::memcpy(r.msg, w, sizeof w);
    r.peer_ip = rx_msgs;
    r.peer_port = uint16_t(sessions.size());
    r.aux = drops;
    write_log(r);
    if (log) fflush(log);
    if (print_it)
      std::printf("stats: epoch %u orders %u fills %u cancels %u rejects %u live %u md_seq %u sessions %zu rx %u/%u tx %u drops %u\n",
                  me->epoch(), st.orders, st.fills, st.cancels, st.rejects, me->live(), md_seq, sessions.size(),
                  rx_dgrams, rx_msgs, tx_dgrams, drops);
  }

  // A BAR0 register write (ku5p_exchange/README.md): RW/WO registers are logged as 0x20/0x0100 (peer_ip = offset,
  // aux = value) and applied; RO and reserved offsets are ignored and not logged. LOG_CTRL is logged after it
  // takes effect, everything else when written (before the engine's own records).
  void reg_write(uint32_t off, uint32_t v) {
    const uint64_t ts = now_ns();
    auto logw = [&] {
      tp::LogRecord r = rec(tp::kLogState, kEvRegWrite, ts);
      r.peer_ip = off;
      r.aux = v;
      write_log(r);
    };
    const uint32_t sym = (off - kRegBand) / 0x10, lane = (off - kRegMdDst) / 0x10;
    if (off == kRegLogCtrl) {
      log_ctrl = v & 0x1FF;  // bit 31 LOG_CLEAR has nothing to clear in a file log
      logw();
      std::printf("LOG_CTRL = 0x%03x\n", log_ctrl);
    } else if (off == kRegClear) {
      logw();
      if (v == kClearMagic) do_clear();
      else std::printf("CLEAR: 0x%08x is not \"CLR!\" (0x%08x), ignored\n", v, kClearMagic);
    } else if (off == kRegSnapMs) {
      logw();
      hb_ms = std::min<uint32_t>(v, 1000);
      std::printf("SNAP_MS = %u%s\n", hb_ms, hb_ms ? "" : " (snapshots off)");
    } else if (off >= kRegBand && off < kRegBand + 0x40 && (off & 0xF) <= 4 && (off & 3) == 0) {
      logw();
      if ((off & 0xF) == 0) {
        bool ok = me->set_band(uint16_t(sym), v, ts, out, lane_);
        for (auto& r : out.log) write_log(r);
        std::printf("BAND_BASE[%u] = %u: %s\n", sym, v, ok ? "applied" : "ignored (book not empty or past 2^32-1)");
      } else {
        me->set_halt(uint16_t(sym), v != 0, ts, out, lane_);
        for (auto& r : out.log) write_log(r);
        std::printf("HALT[%u] = %u: %s\n", sym, v, v ? "halted" : "running");
      }
    } else if (off >= kRegMdDst && off < kRegMdDst + 0x40 && (off & 3) == 0) {
      logw();
      if (md_dst.size() <= lane) md_dst.resize(lane + 1, Dest{0, tp::kPortMD, false, false});
      Dest& d = md_dst[lane];
      d.cli = false;
      switch (off & 0xF) {
        case 0x0: d.ip = v; break;
        case 0x4: d.mac_lo = v; break;
        case 0x8: d.mac_hi = v; d.en = (v >> 31) & 1; break;
        case 0xC: d.port = uint16_t(v); break;
      }
      std::printf("MD lane %u: %s:%u %s%s\n", lane, ip_str(d.ip).c_str(), d.port, d.en ? "enabled" : "disabled",
                  d.en && !d.sends() ? " (all-zero MAC: not sent)" : "");
    } else {
      std::printf("0x%03x: read-only or reserved, write ignored (not logged)\n", off);
    }
  }
  uint8_t lane_ = 0;  // CTRL records carry the lane of the register block's path; exsim has one

  void command(const std::string& line) {
    char cmd[32] = {0}, sa_[32] = {0}, sb[32] = {0};
    int n = std::sscanf(line.c_str(), "%31s %31s %31s", cmd, sa_, sb);
    const std::string c = n >= 1 ? cmd : "";
    const uint32_t a = uint32_t(std::strtoul(sa_, nullptr, 0)), b = uint32_t(std::strtoul(sb, nullptr, 0));
    auto symok = [&] { if (a < unsigned(tp::kNumSymbols)) return true; std::printf("bad symbol\n"); return false; };
    if (c.empty()) return;
    if (c == "w" && n >= 3) reg_write(a, b);
    else if (c == "clear") reg_write(kRegClear, kClearMagic);
    else if ((c == "halt" || c == "resume") && n >= 2 && symok()) reg_write(kRegHalt + 0x10 * a, c == "halt");
    else if (c == "band" && n >= 3 && symok()) reg_write(kRegBand + 0x10 * a, b);
    else if (c == "snap" && n >= 2) reg_write(kRegSnapMs, a);
    else if (c == "stats") stats(true);
    else if (c == "quit" || c == "exit") g_stop = 1;
    else std::printf("commands: w OFFSET VALUE | clear | halt SYM | resume SYM | band SYM BASE | snap MS | stats | quit\n");
    std::fflush(stdout);
  }

  void print(const char* dir, const tp::Msg& m, bool md, Tag t) {
    char who[40] = "";
    if (t) std::snprintf(who, sizeof who, " %s:%u", ip_str(tag_ip(t)).c_str(), tag_port(t));
    switch (md ? m.type | 0x100 : m.type) {
      case tp::kEnter: { auto& o = m.enter; std::printf("%s%s O %c sym %u user %u tok %u %u@%u %s\n", dir, who, o.side, o.symbol, o.user, o.token, o.qty, o.price, o.tif ? "IOC" : "DAY"); break; }
      case tp::kCancel: { auto& x = m.cancel; std::printf("%s%s X sym %u user %u tok %u ref %08x\n", dir, who, x.symbol, x.user, x.token, x.order_ref); break; }
      case tp::kAccepted: { auto& a = m.accepted; std::printf("%s%s A %c sym %u user %u tok %u %u@%u ref %08x\n", dir, who, a.side, a.symbol, a.user, a.token, a.qty, a.price, a.order_ref); break; }
      case tp::kExecuted: { auto& e = m.executed; std::printf("%s%s E %c %c sym %u user %u tok %u %u@%u ref %08x match %u leaves %u\n", dir, who, e.side, e.liquidity, e.symbol, e.user, e.token, e.qty, e.price, e.order_ref, e.match_id, e.leaves); break; }
      case tp::kCanceled: { auto& c = m.canceled; std::printf("%s%s C %c sym %u user %u tok %u qty %u ref %08x\n", dir, who, c.reason, c.symbol, c.user, c.token, c.qty, c.order_ref); break; }
      case tp::kRejected: { auto& j = m.rejected; std::printf("%s%s J %c (%c) sym %u user %u tok %u\n", dir, who, j.reason, j.rej_type, j.symbol, j.user, j.token); break; }
      case 0x100 | tp::kMdAdd: { auto& a = m.md_add; std::printf("%s A %c sym %u ref %08x %u@%u\n", dir, a.side, a.symbol, a.order_ref, a.qty, a.price); break; }
      case 0x100 | tp::kMdExec: { auto& e = m.md_exec; std::printf("%s E %c sym %u ref %08x %u@%u match %u\n", dir, e.side, e.symbol, e.order_ref, e.qty, e.price, e.match_id); break; }
      case 0x100 | tp::kMdCancel: { auto& x = m.md_cancel; std::printf("%s X %c sym %u ref %08x canceled %u\n", dir, x.side, x.symbol, x.order_ref, x.canceled); break; }
      case 0x100 | tp::kMdTop: { auto& q = m.md_top; std::printf("%s Q sym %u bid %u x %u%s / ask %u x %u%s\n", dir, q.symbol, q.bid_px, q.bid_qty, q.flags & 1 ? "" : " (none)", q.ask_px, q.ask_qty, q.flags & 2 ? "" : " (none)"); break; }
      default: std::printf("%s%s type 0x%02x\n", dir, who, m.type);
    }
  }

  int run() {
    if (md_dst.empty()) md_dst.push_back({INADDR_LOOPBACK, tp::kPortMD});
    me = new MatchEngine(cap, band_base);
    if (!no_log) {
      if (log_path.empty()) {
        char b[64];
        time_t t = time(nullptr);
        strftime(b, sizeof b, "exsim-%Y%m%d.log", localtime(&t));
        log_path = b;
      }
      log = std::fopen(log_path.c_str(), "ab");
      if (!log) { std::perror(log_path.c_str()); return 1; }
    }
    fd = socket(AF_INET, SOCK_DGRAM, 0);
    md_fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0 || md_fd < 0) { std::perror("socket"); return 1; }
    // No SO_REUSEADDR: a second exsim on the same port must fail here instead of silently sharing the
    // datagrams with the first one (same rule as oec).
    int big = 4 << 20;
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
    sockaddr_in a = sa(bind_ip, port);
    if (bind(fd, (sockaddr*)&a, sizeof a) < 0) {
      std::fprintf(stderr, "exsim: cannot bind OE %s:%u: %s%s\n", ip_str(bind_ip).c_str(), port, std::strerror(errno),
                   errno == EADDRINUSE ? " (another exsim running?)" : "");
      return 1;
    }
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    signal(SIGPIPE, SIG_IGN);
    // startup configuration, logged as state changes like the PCIe writes on the FPGA
    for (auto& bd : bands) { me->set_band(bd.first, bd.second, now_ns(), out); for (auto& r : out.log) write_log(r); }
    for (auto hs : halts) { me->set_halt(hs, true, now_ns(), out); for (auto& r : out.log) write_log(r); }
    if (drop_oe_every || delay_oe_us || drop_md_every)  // never silent: a fault option left on fails a normal run
      std::fprintf(stderr, "exsim: *** TEST FAULT INJECTION ON: drop-oe-every %u, delay-oe-us %u, drop-md-every %u%s, "
                           "fault port %u (logged as 0x30/0x0130) ***\n", drop_oe_every, delay_oe_us, drop_md_every,
                   drop_md_lane >= 0 ? (":" + std::to_string(drop_md_lane)).c_str() : "", fault_port);
    if (!quiet) {
      std::printf("exsim: OE %s:%u, MD ->", ip_str(bind_ip).c_str(), port);
      for (auto& d : md_dst) std::printf(" %s:%u", ip_str(d.ip).c_str(), d.port);
      std::printf(", band base");
      for (uint16_t s = 0; s < tp::kNumSymbols; s++) std::printf(" %u", me->band_base(s));
      std::printf(", log %s, snapshot every %u ms\n", no_log ? "(off)" : log_path.c_str(), hb_ms);
      std::fflush(stdout);
    }
    uint64_t next_hb = mono_ms() + hb_ms, next_stats = mono_ms() + stats_ms;
    std::string line;
    bool stdin_open = true;
    uint8_t buf[2048];
    while (!g_stop) {
      uint64_t t = mono_ms();
      if (!hb_ms) next_hb = t + 1000;  // snapshots off: just keep the timer away
      else if (t >= next_hb) { snapshot(); next_hb += hb_ms; if (next_hb <= t) next_hb = t + hb_ms; }
      if (t >= next_stats) { stats(false); next_stats += stats_ms; if (next_stats <= t) next_stats = t + stats_ms; }
      t = mono_ms();
      release_delayed();
      uint64_t wake = std::min(next_hb, next_stats);
      for (auto& dl : delayed) wake = std::min(wake, dl.due_ms);
      pollfd p[2] = {{fd, POLLIN, 0}, {0, POLLIN, 0}};
      int rc = poll(p, stdin_open ? 2 : 1, wake > t ? int(wake - t) : 0);
      if (rc < 0) { if (errno == EINTR) continue; std::perror("poll"); break; }
      if (p[0].revents & POLLIN) {
        for (int k = 0; k < 64; k++) {  // drain a burst, then service the timers again
          sockaddr_in from{};
          socklen_t fl = sizeof from;
          ssize_t n = recvfrom(fd, buf, sizeof buf, MSG_DONTWAIT, (sockaddr*)&from, &fl);
          if (n < 0) break;
          handle_dgram(buf, size_t(n), ntohl(from.sin_addr.s_addr), ntohs(from.sin_port));
        }
      }
      if (stdin_open && (p[1].revents & (POLLIN | POLLHUP))) {
        char cb[512];
        ssize_t n = read(0, cb, sizeof cb);
        if (n <= 0) stdin_open = false;
        else for (ssize_t i = 0; i < n; i++) {
          if (cb[i] == '\n') { command(line); line.clear(); } else line += cb[i];
        }
      }
    }
    stats(!quiet);
    if (log) std::fclose(log);
    return 0;
  }
};

bool parse_dest(const std::string& s, Dest& d) {
  d.port = tp::kPortMD;
  auto c = s.find(':');
  if (c != std::string::npos) d.port = uint16_t(std::strtoul(s.c_str() + c + 1, nullptr, 0));
  return parse_ip(s.substr(0, c), d.ip) && d.port;
}

void usage() {
  std::fprintf(stderr,
               "usage: exsim [--bind IP] [--port 9000] [--md-dest IP[:PORT]]... [--log FILE | --no-log]\n"
               "             [--band-base B] [--band SYM=B]... [--halt SYM]... [--lane N] [--hb-ms 1]\n"
               "             [--stats-ms 100] [--cap SLOTS] [-v] [--quiet]\n"
               "  faults (test scenarios): [--fault-port 9200] [--drop-oe-every N] [--delay-oe-us US] [--drop-md-every N[:LANE]]\n"
               "stdin: w OFFSET VALUE | clear | halt SYM | resume SYM | band SYM BASE | snap MS | stats | quit\n");
}

}  // namespace

int main(int argc, char** argv) {
  ExSim x;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i];
    auto val = [&]() -> std::string {
      if (i + 1 >= argc) { usage(); std::exit(2); }
      return argv[++i];
    };
    if (a == "--bind") { if (!parse_ip(val(), x.bind_ip)) { usage(); return 2; } }
    else if (a == "--port") x.port = uint16_t(std::strtoul(val().c_str(), nullptr, 0));
    else if (a == "--md" || a == "--md-dest") { Dest d; if (!parse_dest(val(), d)) { usage(); return 2; } x.md_dst.push_back(d); }
    else if (a == "--log") x.log_path = val();
    else if (a == "--no-log") x.no_log = true;
    else if (a == "--band-base") x.band_base = uint32_t(std::strtoul(val().c_str(), nullptr, 0));
    else if (a == "--band") {
      std::string v = val();
      auto e = v.find('=');
      if (e == std::string::npos) { usage(); return 2; }
      x.bands.push_back({uint16_t(std::strtoul(v.c_str(), nullptr, 0)), uint32_t(std::strtoul(v.c_str() + e + 1, nullptr, 0))});
      if (x.bands.back().first >= tp::kNumSymbols) { usage(); return 2; }
    }
    else if (a == "--halt") {
      x.halts.push_back(uint16_t(std::strtoul(val().c_str(), nullptr, 0)));
      if (x.halts.back() >= tp::kNumSymbols) { usage(); return 2; }
    }
    else if (a == "--lane") x.lane = uint8_t(std::strtoul(val().c_str(), nullptr, 0));
    else if (a == "--hb-ms") x.hb_ms = uint32_t(std::max(1ul, std::strtoul(val().c_str(), nullptr, 0)));
    else if (a == "--stats-ms") x.stats_ms = uint32_t(std::max(1ul, std::strtoul(val().c_str(), nullptr, 0)));
    else if (a == "--cap") x.cap = uint32_t(std::strtoul(val().c_str(), nullptr, 0));
    else if (a == "--fault-port") x.fault_port = uint16_t(std::strtoul(val().c_str(), nullptr, 0));
    else if (a == "--drop-oe-every") x.drop_oe_every = uint32_t(std::strtoul(val().c_str(), nullptr, 0));
    else if (a == "--delay-oe-us") x.delay_oe_us = uint32_t(std::strtoul(val().c_str(), nullptr, 0));
    else if (a == "--drop-md-every") {
      std::string v = val();
      x.drop_md_every = uint32_t(std::strtoul(v.c_str(), nullptr, 0));
      auto c = v.find(':');
      if (c != std::string::npos) x.drop_md_lane = int(std::strtol(v.c_str() + c + 1, nullptr, 0));
    }
    else if (a == "-v") x.verbose = true;
    else if (a == "--quiet") x.quiet = true;
    else { usage(); return 2; }
  }
  setvbuf(stdout, nullptr, _IOLBF, 0);
  return x.run();
}
