// trlog - drain the k7_trader event log (K7 card, 10ee:7022) over PCIe BAR0.
// Build (on the build VM): see Makefile.  Run on oldgamer as root: trlog -o tr.log [--decode] [--follow]
#include "fpgalog.h"

// k7_trader identity (R3's K7 shell, k7_trader/README.md on tx-k7-shell 4645433): VERSION 0x0011xxxx, MAGIC "TRDR".
constexpr uint16_t kTraderVerMajor = 0x0011;
constexpr uint32_t kTraderMagic = 0x54524452;  // "TRDR"

// Register names of k7_trader/README.md "BAR0" (0xE00..0xFFC).
static std::string trader_reg(uint32_t off) {
  std::string n = fpgalog::log_reg_name(off);
  if (!n.empty()) return n;
  switch (off) {
    case 0xE10: return "KILL";
    case 0xE14: return "USER";
    case 0xE18: return "RATE";
    case 0xE1C: return "EX_MAC_LO";
    case 0xE20: return "EX_MAC_HI";
    case 0xE24: return "T2T_CTRL";
    case 0xE2C: return "STATUS";
    case 0xE30: return "T2T_SUM_HI";
    case 0xE38: return "EX_IP";
    case 0xE3C: return "ACK_TIMEOUT";
  }
  char b[32];
  if (off >= 0xE40 && off < 0xEC0) {  // per symbol, stride 0x20
    static const char* f[] = {"FV", "EDGE", "CLIP", "MAX_POS", "ENABLE", "", "", ""};
    const char* x = f[(off & 0x1F) >> 2];
    if (*x) return std::snprintf(b, sizeof b, "%s[%u]", x, (off - 0xE40) >> 5), b;
  }
  return "";
}

// Strategy core parameter ids (st_types.h P_*, tr::kP*): per symbol 1..5, global 16..19.
static std::string param_name(uint32_t id, uint32_t sym) {
  const char* n = id == 1 ? "fv" : id == 2 ? "edge" : id == 3 ? "clip" : id == 4 ? "max_pos" : id == 5 ? "enable"
                : id == 16 ? "kill" : id == 17 ? "user" : id == 18 ? "rate" : id == 19 ? "ack-timeout" : nullptr;
  char b[48];
  if (!n) std::snprintf(b, sizeof b, "id %u sym %u", id, sym);
  else if (id <= 5) std::snprintf(b, sizeof b, "%s[%u]", n, sym);
  else std::snprintf(b, sizeof b, "%s", n);
  return b;
}
static std::string param_value(uint32_t id, uint32_t v) {
  char b[48];
  if (id == 5 || id == 16) std::snprintf(b, sizeof b, "%s", v ? "on" : "off");
  else if (id == 18) std::snprintf(b, sizeof b, "%u/ms", v);
  else if (id == 19) std::snprintf(b, sizeof b, "%u us", v);
  else std::snprintf(b, sizeof b, "%u", v);
  return b;
}
// " C reason U", " J reason R", " E qty 5 leaves 0" for the OE response copied into msg.
static std::string resp_detail(const tp::LogRecord& r) {
  tp::Msg m;
  std::memcpy(m.raw, r.msg, 32);
  char b[64] = "";
  if (m.type == tp::kCanceled) std::snprintf(b, sizeof b, " reason %c", fpgalog::pc(m.canceled.reason));
  else if (m.type == tp::kRejected) std::snprintf(b, sizeof b, " reason %c", fpgalog::pc(m.rejected.reason));
  else if (m.type == tp::kExecuted) std::snprintf(b, sizeof b, " qty %u leaves %u", m.executed.qty, m.executed.leaves);
  return b;
}

static std::string trader_describe(const tp::LogRecord& r) {
  char b[240];
  uint32_t w[8];
  std::memcpy(w, r.msg, 32);
  if (r.kind == tp::kLogState && r.code == fpgalog::kCodeRegWrite)
    return fpgalog::reg_write_text(r.peer_ip, r.aux, trader_reg(r.peer_ip));
  if (r.kind == tp::kLogState && r.code == 0x0101) {
    std::snprintf(b, sizeof b, "md-epoch %u -> %u", r.peer_ip, r.aux);
    return b;
  }
  // ---- strategy core records (k7_trader/hls/strategy, st_types.h: K_STATE S_*, K_ERR E_*; the
  // fields are strategy.cpp's log_put(kind, code, w20 = peer_ip, w24 = peer_port, aux, msg)) ----
  if (r.kind == tp::kLogState && r.code == 1) {  // S_PARAM: peer_ip = param id, peer_port = sym (0: global), aux = applied value
    std::snprintf(b, sizeof b, "param %s = %s (applied)", param_name(r.peer_ip, r.peer_port).c_str(),
                  param_value(r.peer_ip, r.aux).c_str());
    return b;
  }
  if (r.kind == tp::kLogState && r.code == 2) {  // S_TOPS_UNKNOWN: aux bit 0 = MD gap, bit 1 = epoch change
    std::snprintf(b, sizeof b, "tops-unknown (all symbols) after %s%s%s", (r.aux & 1) ? "md-gap" : "",
                  (r.aux & 3) == 3 ? " + " : "", (r.aux & 2) ? "epoch-change" : "");
    return b;
  }
  if (r.kind == tp::kLogState && r.code == 4) {  // S_DONE: peer_ip = token, peer_port = sym, aux = filled qty, msg = final response
    std::snprintf(b, sizeof b, "order-done sym %u tok %u filled %u (final '%c'%s)", r.peer_port, r.peer_ip, r.aux,
                  fpgalog::pc(r.msg[0]), resp_detail(r).c_str());
    return b;
  }
  if (r.kind == tp::kLogError && r.code >= 1 && r.code <= 5) {
    switch (r.code) {
      case 1:  // E_UNMATCHED: an OE response for no known order of ours
        std::snprintf(b, sizeof b, "unmatched-response sym %u tok %u '%c'%s", r.peer_port, r.peer_ip,
                      fpgalog::pc(r.msg[0]), resp_detail(r).c_str());
        return b;
      case 2:  // E_BAD_PARAM: peer_ip = param id, peer_port = sym, aux = value (not applied)
        std::snprintf(b, sizeof b, "bad-param %s value %u (rejected)", param_name(r.peer_ip, r.peer_port).c_str(), r.aux);
        return b;
      case 3:  // E_TIMEOUT: peer_ip = token, peer_port = sym, aux = filled so far; the symbol is disabled
        std::snprintf(b, sizeof b, "ack-timeout sym %u tok %u filled %u (symbol disabled until re-enabled)", r.peer_port,
                      r.peer_ip, r.aux);
        return b;
      case 4:  // E_LATE: response to a timed-out order; aux = fill qty for an 'E', else 0
        std::snprintf(b, sizeof b, "late-response sym %u tok %u '%c' qty %u", r.peer_port, r.peer_ip,
                      fpgalog::pc(r.msg[0]), r.aux);
        return b;
      case 5:  // E_UNMATCHED_FILL: an 'E' for no known order; position still moves
        std::snprintf(b, sizeof b, "unmatched-fill sym %u tok %u qty %u (position moved)", r.peer_port, r.peer_ip, r.aux);
        return b;
    }
  }
  if (r.kind == tp::kLogState && r.code == 3) {  // peer_ip = new position (s32), peer_port = symbol, aux = fill qty
    std::snprintf(b, sizeof b, "position sym %u = %d (fill qty %u)", r.peer_port, int32_t(r.peer_ip), r.aux);
    return b;
  }
  if (r.kind == tp::kLogDecision && r.code >= 1 && r.code <= 8) {
    // architecture.md: peer_ip = fv, peer_port = side << 8 | symbol (fired, position limit, rate limit)
    // or symbol, aux = qty.
    static const char* d[] = {nullptr, "fired", "edge-not-met", "position-limit", "rate-limit", "order-outstanding",
                              "kill-switch", "disabled", "top-unknown"};
    uint8_t side = uint8_t(r.peer_port >> 8);
    char sd[8] = "";
    if (side) std::snprintf(sd, sizeof sd, " %c", side >= 32 && side < 127 ? char(side) : '?');
    std::snprintf(b, sizeof b, "eval sym %u%s %s fv %u qty %u", r.peer_port & 0xFF, sd, d[r.code], r.peer_ip, r.aux);
    return b;
  }
  if (r.kind == tp::kLogError) {
    switch (r.code) {
      case 0x0110: case 0x0111: case 0x0112: case 0x0113: case 0x011B: case 0x011C: case 0x011D: {
        const char* d = r.code == 0x0110 ? "bad-magic" : r.code == 0x0111 ? "bad-version" : r.code == 0x0112 ? "bad-length"
                      : r.code == 0x0113 ? "count>40" : r.code == 0x011B ? "bad-fcs" : r.code == 0x011C ? "ip-fragment"
                      : "buffer-full";
        std::snprintf(b, sizeof b, "drop %s from %s:%u udp-len %u", d, fpgalog::ip_str(r.peer_ip).c_str(), r.peer_port,
                      r.aux);
        return b;
      }
      case 0x0118:
        std::snprintf(b, sizeof b, "md-seq-gap got %u expected(lo16) %u lost %u", r.peer_ip, r.peer_port, r.aux);
        return b;
      case 0x0119:
        std::snprintf(b, sizeof b, "oe-duplicate-dropped got %u expected %u", r.peer_ip, r.aux);
        return b;
      case 0x011A:
        std::snprintf(b, sizeof b, "oe-seq-gap got %u expected(lo16) %u missing %u", r.peer_ip, r.peer_port, r.aux);
        return b;
      case 0x011F:
        std::snprintf(b, sizeof b, "oe-seq-restart got %u expected %u (resynced)", r.peer_ip, r.aux);
        return b;
      case 0x011E:
        std::snprintf(b, sizeof b, "kill-gate-drop aux %u", r.aux);
        return b;
      case 0x0120: {  // register write lost (write queue full): peer_ip = offset, aux = last lost value
        std::string n = trader_reg(r.peer_ip);
        std::snprintf(b, sizeof b, "reg-write-LOST 0x%03X%s%s = 0x%X (lost total %u)", r.peer_ip, n.empty() ? "" : " ",
                      n.c_str(), r.aux, w[0]);
        return b;
      }
    }
  }
  if (r.kind == tp::kLogStats && r.code == 1) {
    std::snprintf(b, sizeof b,
                  "stats oe-dgrams-in %u rx-drops %u order-dgrams-out %u | orders %u fills %u filled-qty %u rejects %u "
                  "md-gaps %u epoch-changes %u timeouts %u md-dgrams %u",
                  r.peer_ip, r.peer_port, r.aux, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
    return b;
  }
  if (r.kind == tp::kLogStats && r.code == 2) {
    std::snprintf(b, sizeof b,
                  "evals late %u unmatched %u | fired %u edge-not-met %u position-limit %u rate-limit %u "
                  "order-outstanding %u kill %u disabled %u top-unknown %u",
                  r.peer_ip, r.aux, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
    return b;
  }
  return "";
}

// --stats: counters, tick-to-trade stats and histogram, parameters (read-only).
static void trader_stats(fpgalog::Bar& b) {
  struct R { uint32_t off; const char* name; };
  static const R cnt[] = {{0xEC0, "MD_DGRAMS"}, {0xEC4, "MD_MSGS"}, {0xEC8, "OE_DGRAMS"}, {0xECC, "OE_MSGS"},
                          {0xED0, "ORDERS"}, {0xED4, "KILL_DROPS"}, {0xED8, "RX_DROPS"}, {0xEDC, "SEQ_GAPS"},
                          {0xEE0, "EPOCH_CHANGES"}, {0xEE4, "FILLS"}, {0xEE8, "REJECTS"}, {0xEEC, "FILLED_QTY"}};
  std::printf("STATUS        0x%x (SFP A link %s%s)\nWR_LOST       %u\nKILL          %u\nUSER          %u\nRATE          %u\n"
              "LOG_SEQ       %u\nLOG_DROPS     %u\n",
              b.rd(0xE2C), (b.rd(0xE2C) & 1) ? "up" : "down", (b.rd(0xE2C) & 2) ? ", WRITE LOST (sticky)" : "",
              b.rd(0xFD0), b.rd(0xE10) & 1, b.rd(0xE14) & 0xFFFF, b.rd(0xE18),
              b.rd(fpgalog::R_LOG_SEQ), b.rd(fpgalog::R_LOG_DROPS));
  for (auto& r : cnt) std::printf("%-13s %u\n", r.name, b.rd(r.off));
  // Per symbol: parameters (E40 + 0x20 s), position POS (F80 + 4 s, s32), realised edge EDGE_BUY /
  // EDGE_SELL (F90 / FB0 + 8 s, s64 lo then hi).
  auto s64 = [&](uint32_t off) { return int64_t((uint64_t(b.rd(off + 4)) << 32) | b.rd(off)); };
  std::printf("sym        fv   edge   clip max_pos enable        pos       edge_buy      edge_sell\n");
  for (uint32_t s = 0; s < 4; s++) {
    uint32_t base = 0xE40 + 0x20 * s;
    std::printf("%3u %9u %6u %6u %7u %6u %10d %14lld %14lld\n", s, b.rd(base), b.rd(base + 4), b.rd(base + 8),
                b.rd(base + 0xC), b.rd(base + 0x10) & 1, int32_t(b.rd(0xF80 + 4 * s)), (long long)s64(0xF90 + 8 * s),
                (long long)s64(0xFB0 + 8 * s));
  }
  uint32_t n = b.rd(0xEF8), mn = b.rd(0xEF0), mx = b.rd(0xEF4);
  uint64_t sum = (uint64_t(b.rd(0xE30)) << 32) | b.rd(0xEFC);
  if (n == 0) {
    std::printf("T2T           no orders yet\n");
    return;
  }
  // 156.25 M counted edges per second: 6.4 ns per cycle (protocol.md).
  std::printf("T2T cycles    count %u min %u max %u mean %.2f  (ns: min %.1f max %.1f mean %.1f)\n", n, mn, mx,
              double(sum) / n, mn * 6.4, mx * 6.4, double(sum) / n * 6.4);
  std::printf("T2T histogram (4-cycle bins, non-zero):");
  for (uint32_t i = 0; i < 32; i++) {  // T2T_HIST: 32 bins at F00..F7C, bin 31 = >= 124 cycles
    uint32_t c = b.rd(0xF00 + 4 * i);
    if (c) {
      if (i == 31) std::printf(" >=124:%u", c);
      else std::printf(" %u-%u:%u", 4 * i, 4 * i + 3, c);
    }
  }
  std::printf("\n");
}

// RW/WO registers of the trader's BAR0 map (writes to them are logged as 0x20/0x0100).
static bool trader_writable(uint32_t off) {
  if (off == 0xE0C || (off >= 0xE10 && off <= 0xE24) || off == 0xE38 || off == 0xE3C) return true;
  if (off >= 0xE40 && off < 0xEC0) return (off & 0x1F) <= 0x10;  // FV, EDGE, CLIP, MAX_POS, ENABLE [s]
  return false;
}

int main(int argc, char** argv) {
  const fpgalog::Target t{"trlog", "k7_trader", 0x10EE, 0x7022, 0x4B375043 /* "K7PC" */, kTraderVerMajor, kTraderMagic,
                          tp::kCompTrader, trader_stats, trader_describe, trader_writable};
  return fpgalog::run(t, argc, argv);
}
