// trctl - control the k7_trader over BAR0 (R3's k7_trader/README.md "BAR0 registers").
// Run on oldgamer as root. Every RW write is read back (the shell reads back the applied value since
// tx-k7-shell 4645433) and checked against WR_LOST, and the FPGA logs every write (0x20/0x0100) for trlog.
//   trctl show
//   trctl set SYM [fv=T] [edge=T] [clip=Q] [max_pos=Q]   (a symbol that was enabled is disabled
//                                                         first and re-enabled last)
//   trctl enable SYM on|off      on needs fv, clip and max_pos > 0
//   trctl kill on|off            global kill switch (orders dropped by the kill gate)
//   trctl user N | rate N | ack-timeout US | ex-ip A.B.C.D | ex-mac XX:..:XX | t2t-clear
// Common: -d BDF, -n (dry run), -q, --fake-bar FILE (tests), --expect-major 0xNNNN (bring-up).
#include "fpgactl.h"

namespace {

using fpgalog::die;

constexpr uint32_t R_KILL = 0xE10, R_USER = 0xE14, R_RATE = 0xE18, R_EX_MAC_LO = 0xE1C, R_EX_MAC_HI = 0xE20,
                   R_T2T_CTRL = 0xE24, R_STATUS = 0xE2C, R_T2T_SUM_HI = 0xE30, R_EX_IP = 0xE38, R_ACK_TIMEOUT = 0xE3C,
                   R_T2T_MIN = 0xEF0, R_T2T_COUNT = 0xEF8, R_WR_LOST = 0xFD0;
constexpr uint32_t kStatusWrLost = 2;  // STATUS bit 1: sticky "a register write was lost"
constexpr uint32_t R_FAKE_LOSE = 0xFFC;  // fake BAR only (reserved on the FPGA): nonzero = lose the next write
constexpr uint32_t kNumSym = 4;
uint32_t sym_base(uint32_t s) { return 0xE40 + 0x20 * s; }
enum : uint32_t { kFv = 0x0, kEdge = 0x4, kClip = 0x8, kMaxPos = 0xC, kEnable = 0x10 };

bool writable(uint32_t off) {
  if (off == fpgalog::R_LOG_CTRL || (off >= R_KILL && off <= R_T2T_CTRL) || off == R_EX_IP || off == R_ACK_TIMEOUT)
    return true;
  return off >= 0xE40 && off < 0xEC0 && (off & 0x1F) <= 0x10;
}

// Fake BAR: the trader's write semantics (masked fields; T2T_CTRL clears the stats and reads 0), and a
// test knob: when the reserved word 0xFFC is nonzero, the next write is lost as with a full write
// queue (old value kept, WR_LOST + 1, STATUS bit 1 set).
void effects(volatile uint32_t* r, uint32_t off, uint32_t v, uint32_t old) {
  if (r[R_FAKE_LOSE / 4]) {
    r[R_FAKE_LOSE / 4] = 0;
    r[off / 4] = old;
    r[R_WR_LOST / 4] = r[R_WR_LOST / 4] + 1;
    r[R_STATUS / 4] = r[R_STATUS / 4] | kStatusWrLost;
    return;
  }
  if (off == R_KILL) r[off / 4] = v & 1;
  else if (off == R_USER) r[off / 4] = v & 0xFFFF;
  else if (off == R_EX_MAC_HI) r[off / 4] = v & 0xFFFF;
  else if (off >= 0xE40 && off < 0xEC0 && (off & 0x1F) == kEnable) r[off / 4] = v & 1;
  else if (off == R_T2T_CTRL) {
    r[off / 4] = 0;
    if (v & 1) {
      for (uint32_t o = 0xF00; o < 0xF80; o += 4) r[o / 4] = 0;  // histogram
      r[R_T2T_MIN / 4] = 0xFFFFFFFF;
      r[0xEF4 / 4] = 0;
      r[R_T2T_COUNT / 4] = 0;
      r[0xEFC / 4] = 0;
      r[R_T2T_SUM_HI / 4] = 0;
    }
  }
}

uint32_t parse_sym(const std::string& s) {
  uint32_t v = fpgactl::u32("SYM", s);
  if (v >= kNumSym) die("SYM must be 0.." + std::to_string(kNumSym - 1));
  return v;
}
std::string nm(const char* f, uint32_t s) { return std::string(f) + "[" + std::to_string(s) + "]"; }

void show(fpgactl::Ctl& x) {
  uint32_t st = x.rd(R_STATUS);
  std::printf("KILL %s  USER %u  RATE %u/ms  ACK_TIMEOUT %u us  STATUS 0x%x (SFP A link %s%s)  WR_LOST %u\n",
              (x.rd(R_KILL) & 1) ? "ON" : "off", x.rd(R_USER) & 0xFFFF, x.rd(R_RATE), x.rd(R_ACK_TIMEOUT), st,
              (st & 1) ? "up" : "down", (st & kStatusWrLost) ? ", write lost" : "", x.rd(R_WR_LOST));
  std::printf("exchange %s  %s\n", fpgalog::ip_str(x.rd(R_EX_IP)).c_str(),
              fpgactl::mac_str(x.rd(R_EX_MAC_HI) & 0xFFFF, x.rd(R_EX_MAC_LO)).c_str());
  std::printf("sym        fv   edge   clip max_pos enable\n");
  for (uint32_t s = 0; s < kNumSym; s++) {
    uint32_t b = sym_base(s);
    std::printf("%3u %9u %6u %6u %7u %6s\n", s, x.rd(b + kFv), x.rd(b + kEdge), x.rd(b + kClip), x.rd(b + kMaxPos),
                (x.rd(b + kEnable) & 1) ? "on" : "off");
  }
  uint32_t n = x.rd(R_T2T_COUNT);
  if (n) std::printf("T2T count %u min %u max %u cycles\n", n, x.rd(R_T2T_MIN), x.rd(0xEF4));
}

int usage() {
  std::fprintf(stderr,
               "usage: trctl [-d BDF] [-n] [-q] COMMAND\n"
               "  show\n"
               "  set SYM [fv=T] [edge=T] [clip=Q] [max_pos=Q]   per-symbol parameters (ticks / lots)\n"
               "  enable SYM on|off                             on needs fv, clip and max_pos > 0\n"
               "  kill on|off                                   global kill switch\n"
               "  user N | rate N | ack-timeout US | ex-ip A.B.C.D | ex-mac XX:XX:XX:XX:XX:XX | t2t-clear\n"
               "  test: --fake-bar FILE;  bring-up: --expect-major 0xNNNN\n");
  return 2;
}

}  // namespace

int main(int argc, char** argv) {
  const fpgalog::Target t{"trctl", "k7_trader", 0x10EE, 0x7022, 0x4B375043 /* "K7PC" */, 0x0011,
                          0x54524452 /* "TRDR" */, tp::kCompTrader, nullptr, nullptr, writable, effects};
  std::vector<std::string> a(argv + 1, argv + argc);
  try {
    fpgactl::Common c = fpgactl::parse_common(a);
    if (a.empty() || a[0] == "-h" || a[0] == "--help") return usage();
    std::string cmd = a[0];
    a.erase(a.begin());
    fpgactl::Ctl x = fpgactl::open_ctl(t, c, cmd != "show");
    x.lost_count = [&x] { return x.rd(R_WR_LOST); };
    x.lost_flag = [&x] { return (x.rd(R_STATUS) & kStatusWrLost) != 0; };
    if (x.rd(R_STATUS) & kStatusWrLost)
      std::fprintf(stderr, "trctl: warning: STATUS says a register write was lost earlier (WR_LOST %u); check "
                           "settings with 'trctl show'\n", x.rd(R_WR_LOST));
    if (cmd == "show" && a.empty()) {
      show(x);
    } else if (cmd == "set" && a.size() >= 2) {
      uint32_t s = parse_sym(a[0]), b = sym_base(s);
      struct F { const char* key; uint32_t off; int64_t v; } f[] = {
          {"fv", kFv, -1}, {"edge", kEdge, -1}, {"clip", kClip, -1}, {"max_pos", kMaxPos, -1}};
      static const char* kRegName[] = {"FV", "EDGE", "CLIP", "MAX_POS"};
      for (size_t i = 1; i < a.size(); i++) {
        size_t eq = a[i].find('=');
        bool ok = false;
        for (auto& x2 : f)
          if (eq != std::string::npos && a[i].substr(0, eq) == x2.key) x2.v = fpgactl::u32(x2.key, a[i].substr(eq + 1)), ok = true;
        if (!ok) die("set: unknown argument '" + a[i] + "' (fv=, edge=, clip=, max_pos=)");
      }
      // Never let the strategy trade on a half-written parameter set: disable first, enable last.
      bool was_on = x.rd(b + kEnable) & 1;  // reads are safe in a dry run too
      if (was_on && !x.wr(b + kEnable, 0, nm("ENABLE", s).c_str(), 1)) {
        // The symbol may still be enabled: writing parameters now could make it trade on a half-written set.
        std::printf("ABORT: symbol %u could not be disabled; no parameter written, symbol left as it was\n", s);
        return 1;
      }
      for (auto& x2 : f)
        if (x2.v >= 0) x.wr(b + x2.off, uint32_t(x2.v), nm(kRegName[&x2 - f], s).c_str());
      if (was_on) {
        if (x.failures) std::printf("left symbol %u DISABLED: a parameter was not applied\n", s);
        else if (x.rd(b + kFv) == 0 || x.rd(b + kClip) == 0 || x.rd(b + kMaxPos) == 0)
          std::printf("left symbol %u DISABLED: fv, clip or max_pos is 0\n", s);
        else x.wr(b + kEnable, 1, nm("ENABLE", s).c_str(), 1);
      }
    } else if (cmd == "enable" && a.size() == 2) {
      uint32_t s = parse_sym(a[0]), b = sym_base(s);
      bool on = fpgactl::onoff(a[1]);
      // fv = 0 (the reset value) with a small edge would sell at the touch down to -max_pos.
      if (on && (x.rd(b + kFv) == 0 || x.rd(b + kClip) == 0 || x.rd(b + kMaxPos) == 0))
        die("symbol " + std::to_string(s) + ": fv, clip and max_pos must all be > 0 before enabling (trctl set first; "
            "fv = 0 would sell down to -max_pos)");
      x.wr(b + kEnable, on ? 1 : 0, nm("ENABLE", s).c_str(), 1);
    } else if (cmd == "kill" && a.size() == 1) {
      x.wr(R_KILL, fpgactl::onoff(a[0]) ? 1 : 0, "KILL", 1);
    } else if (cmd == "user" && a.size() == 1) {
      uint32_t v = fpgactl::u32("N", a[0]);
      if (v == 0 || v > 0xFFFF) die("user must be 1..65535");
      if (v < 100 || v > 109) std::fprintf(stderr, "trctl: note: bots use user ids 100..109 by convention\n");
      x.wr(R_USER, v, "USER", 0xFFFF);
    } else if (cmd == "rate" && a.size() == 1) {
      uint32_t v = fpgactl::u32("N", a[0]);
      if (v == 0) die("rate must be >= 1 order per ms (use kill / enable off to stop trading)");
      x.wr(R_RATE, v, "RATE");
    } else if (cmd == "ack-timeout" && a.size() == 1) {
      uint32_t v = fpgactl::u32("US", a[0]);
      if (v == 0) die("ack-timeout must be >= 1 us");
      x.wr(R_ACK_TIMEOUT, v, "ACK_TIMEOUT");
    } else if (cmd == "ex-ip" && a.size() == 1) {
      x.wr(R_EX_IP, fpgactl::ipv4(a[0]), "EX_IP");
    } else if (cmd == "ex-mac" && a.size() == 1) {
      uint32_t hi, lo;
      fpgactl::mac(a[0], hi, lo);
      x.wr(R_EX_MAC_LO, lo, "EX_MAC_LO");
      x.wr(R_EX_MAC_HI, hi, "EX_MAC_HI", 0xFFFF);
    } else if (cmd == "t2t-clear" && a.empty()) {
      x.wo(R_T2T_CTRL, 1, "T2T_CTRL");
      // The clear applies some time after the write, and the count is a periodic snapshot: poll ~100 ms.
      if (!x.dry && !x.wait_for(100, [&] { return x.rd(R_T2T_COUNT) == 0; })) {
        std::printf("FAIL T2T_COUNT still %u after the clear\n", x.rd(R_T2T_COUNT));
        return 1;
      }
    } else {
      return usage();
    }
    return x.failures ? 1 : 0;
  } catch (const std::exception& e) {
    std::fprintf(stderr, "trctl: %s\n", e.what());
    return 2;
  }
}
