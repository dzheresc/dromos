// exlog - drain the ku5p_exchange event log (KU5P card, 10ee:9021) over PCIe BAR0.
// Build (on the build VM): see Makefile.  Run on oldgamer as root: exlog -o ex.log [--decode] [--follow]
#include "fpgalog.h"

// ku5p_exchange identity (protocol.md, ku5p_exchange/README.md BAR0 map): VERSION 0x0010xxxx, MAGIC "EXCH".
constexpr uint16_t kExchangeVerMajor = 0x0010;
constexpr uint32_t kExchangeMagic = 0x45584348;  // "EXCH"

// --stats: the counter block of ku5p_exchange/README.md "BAR0 trading registers" (read-only, 32-bit,
// wrapping; RESTING, MD_SEQ and SESSIONS follow the state).
static void exchange_stats(fpgalog::Bar& b) {
  struct R { uint32_t off; const char* name; };
  static const R eng[] = {{0xF00, "CNT_OE_IN"}, {0xF04, "CNT_ACCEPTED"}, {0xF08, "CNT_REJECTED"},
                          {0xF0C, "CNT_FILLS"}, {0xF10, "CNT_CANCELED"}, {0xF14, "RESTING"},
                          {0xF18, "MD_SEQ"},    {0xF1C, "CNT_MD_OUT"},   {0xF20, "CNT_IN_DROPS"},
                          {0xF24, "SESSIONS"}};
  std::printf("EPOCH         %u\nLOG_SEQ       %u\nLOG_DROPS     %u\n", b.rd(0xE38), b.rd(fpgalog::R_LOG_SEQ),
              b.rd(fpgalog::R_LOG_DROPS));
  for (auto& r : eng) std::printf("%-13s %u\n", r.name, b.rd(r.off));
  std::printf("lane        rx          tx        drop         fcs\n");
  for (uint32_t l = 0; l < 4; l++)
    std::printf("%4u %11u %11u %11u %11u\n", l, b.rd(0xF40 + 0x10 * l), b.rd(0xF44 + 0x10 * l),
                b.rd(0xF48 + 0x10 * l), b.rd(0xF4C + 0x10 * l));
  static const char kRej[] = "SPQDFRWHT";  // CNT_REJ[i] order
  std::printf("rejects    ");
  for (int i = 0; i < 9; i++) std::printf(" %c:%u", kRej[i], b.rd(0xF80 + 4 * uint32_t(i)));
  std::printf("\n");
}

// Event records of ku5p_exchange/README.md "Log event codes" and register names of its BAR0 map.
static std::string exchange_reg(uint32_t off) {
  std::string n = fpgalog::log_reg_name(off);
  if (!n.empty()) return n;
  char b[32];
  if (off == 0xE10) return "CLEAR";
  if (off == 0xE14) return "SNAP_MS";
  if (off == 0xE38) return "EPOCH";
  if (off >= 0xE40 && off < 0xE80) {
    static const char* f[] = {"BAND_BASE", "HALT", "", ""};
    if (*f[(off >> 2) & 3]) return std::snprintf(b, sizeof b, "%s[%u]", f[(off >> 2) & 3], (off - 0xE40) >> 4), b;
  }
  if (off >= 0xE80 && off < 0xEC0) {
    static const char* f[] = {"MD_DST_IP", "MD_DST_MAC_LO", "MD_DST_MAC_HI", "MD_DST_PORT"};
    return std::snprintf(b, sizeof b, "%s[%u]", f[(off >> 2) & 3], (off - 0xE80) >> 4), b;
  }
  return "";
}
static std::string exchange_describe(const tp::LogRecord& r) {
  char b[200];
  uint32_t w[8];
  std::memcpy(w, r.msg, 32);
  if (r.kind == tp::kLogState && r.code == fpgalog::kCodeRegWrite)
    return fpgalog::reg_write_text(r.peer_ip, r.aux, exchange_reg(r.peer_ip));
  const char* n = nullptr;
  if (r.kind == tp::kLogDecision) {
    static const char* d[] = {nullptr, "reject", "accept", "match", "rest", "ioc-remainder", "user-cancel"};
    if (r.code >= 1 && r.code <= 6) n = d[r.code];
    if (r.code == 1) {
      std::snprintf(b, sizeof b, "reject reason %c", r.aux >= 32 && r.aux < 127 ? char(r.aux) : '?');
      return b;
    }
  } else if (r.kind == tp::kLogState) {
    static const char* d[] = {nullptr, "clear-done", "band-base-set", "halt-changed", "book-full"};
    if (r.code >= 1 && r.code <= 4) n = d[r.code];
  } else if (r.kind == tp::kLogError) {
    static const char* t[] = {"bad-magic", "bad-version", "bad-length", "bad-count", "unknown-port", "session-table-full",
                              "input-fifo-full", "socket-error"};
    if (r.code == 1) n = "band-change-ignored";
    else if (r.code == 2) n = "bad-ctrl";
    else if (r.code >= 0x0110 && r.code <= 0x0117) n = t[r.code - 0x0110];
    if (r.code >= 0x0110 && r.code <= 0x0117) {
      std::snprintf(b, sizeof b, "drop %s from %s:%u value %u", n, fpgalog::ip_str(r.peer_ip).c_str(), r.peer_port, r.aux);
      return b;
    }
  } else if (r.kind == tp::kLogStats && r.code == 1) {
    std::snprintf(b, sizeof b,
                  "stats rx-msgs %u sessions %u drops %u | orders %u fills %u cancels %u rejects %u live %u md-seq %u "
                  "rx-dgrams %u tx-dgrams %u",
                  r.peer_ip, r.peer_port, r.aux, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
    return b;
  }
  if (!n) return "";
  std::snprintf(b, sizeof b, "%s w20 %u w24 %u aux %u", n, r.peer_ip, r.peer_port, r.aux);
  return b;
}

// RW/WO registers of the exchange's BAR0 map (writes to them are logged as 0x20/0x0100).
static bool exchange_writable(uint32_t off) {
  if (off == 0xE0C || off == 0xE10 || off == 0xE14) return true;            // LOG_CTRL, CLEAR, SNAP_MS
  if (off >= 0xE40 && off < 0xE80) return (off & 0xF) == 0 || (off & 0xF) == 4;  // BAND_BASE[s], HALT[s]
  if (off >= 0xE80 && off < 0xEC0) return true;                             // MD_DST_*[l]
  return false;
}

int main(int argc, char** argv) {
  const fpgalog::Target t{"exlog", "ku5p_exchange", 0x10EE, 0x9021, 0x4B555043 /* "KUPC" */, kExchangeVerMajor, kExchangeMagic,
                          tp::kCompExchange, exchange_stats, exchange_describe, exchange_writable};
  return fpgalog::run(t, argc, argv);
}
