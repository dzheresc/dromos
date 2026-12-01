// exctl - control the ku5p_exchange over BAR0 (ku5p_exchange/README.md "BAR0 trading registers").
// Run on oldgamer as root. Every write is read back (registers read the applied value), and the
// FPGA logs every write (kind 0x20 code 0x0100), so exlog shows it.
//   exctl show
//   exctl band SYM BASE            price band [BASE, BASE+4095]; refused while orders rest
//   exctl halt SYM on|off
//   exctl clear --yes              CLEAR: cancels every resting order, new epoch
//   exctl md LANE [ip=A.B.C.D] [mac=XX:..] [port=N] [on|off]
//   exctl snap-ms N                MD snapshot period, 1..1000 (0 = off, bring-up only)
//   exctl log-ctrl all|none|K,..   LOG_CTRL kind enables
// Common: -d BDF, -n (dry run), -q, --fake-bar FILE (tests), --expect-major 0xNNNN (bring-up).
#include "fpgactl.h"

namespace {

using fpgalog::die;

constexpr uint32_t R_CLEAR = 0xE10, R_SNAP_MS = 0xE14, R_EPOCH = 0xE38, R_RESTING = 0xF14, R_SESSIONS = 0xF24;
constexpr uint32_t kClearMagic = 0x434C5221;  // "CLR!"
constexpr uint32_t kNumSym = 4, kNumLanes = 4;
uint32_t band_reg(uint32_t s) { return 0xE40 + 0x10 * s; }
uint32_t halt_reg(uint32_t s) { return 0xE44 + 0x10 * s; }
uint32_t md_ip(uint32_t l) { return 0xE80 + 0x10 * l; }
uint32_t md_mac_lo(uint32_t l) { return 0xE84 + 0x10 * l; }
uint32_t md_mac_hi(uint32_t l) { return 0xE88 + 0x10 * l; }
uint32_t md_port(uint32_t l) { return 0xE8C + 0x10 * l; }
constexpr uint32_t kMdEnable = 1u << 31;

bool writable(uint32_t off) {
  if (off == fpgalog::R_LOG_CTRL || off == R_CLEAR || off == R_SNAP_MS) return true;
  if (off >= 0xE40 && off < 0xE80) return (off & 0xF) == 0 || (off & 0xF) == 4;
  return off >= 0xE80 && off < 0xEC0;
}

// Fake BAR: the exchange's write semantics (applied values read back).
// Test knob (fake only, 0xFFC is reserved on the FPGA): nonzero = the next write is not applied.
void effects(volatile uint32_t* r, uint32_t off, uint32_t v, uint32_t old) {
  if (r[0xFFC / 4]) {
    r[0xFFC / 4] = 0;
    r[off / 4] = old;
    return;
  }
  if (off == R_CLEAR) {  // WO, reads 0; "CLR!" runs CLEAR: the book empties, epoch + 1
    r[off / 4] = 0;
    if (v == kClearMagic) {
      r[R_EPOCH / 4] = r[R_EPOCH / 4] == 255 ? 1 : r[R_EPOCH / 4] + 1;
      r[R_RESTING / 4] = 0;
    }
  } else if (off >= 0xE40 && off < 0xE80 && (off & 0xF) == 4) {
    r[off / 4] = v ? 1 : 0;  // HALT reads the applied state
  } else if (off >= 0xE40 && off < 0xE80 && (off & 0xF) == 0) {
    // BAND_BASE applies only while the books are empty (fake: RESTING == 0) and base + 4095 fits.
    if (r[R_RESTING / 4] != 0 || uint64_t(v) + 4095 > 0xFFFFFFFFull) r[off / 4] = old;
  } else if (off == R_SNAP_MS) {
    if (v > 1000) r[off / 4] = 1000;
  }
}

std::string sym_name(uint32_t s) { return std::to_string(s); }

void show(fpgactl::Ctl& x) {
  std::printf("EPOCH %u  SNAP_MS %u  LOG_CTRL 0x%03X  RESTING %u  SESSIONS %u\n", x.rd(R_EPOCH), x.rd(R_SNAP_MS),
              x.rd(fpgalog::R_LOG_CTRL), x.rd(R_RESTING), x.rd(R_SESSIONS));
  std::printf("sym  band_base   band_top  halt\n");
  for (uint32_t s = 0; s < kNumSym; s++) {
    uint32_t b = x.rd(band_reg(s));
    std::printf("%3u %10u %10u  %s\n", s, b, b + 4095, x.rd(halt_reg(s)) ? "HALTED" : "-");
  }
  std::printf("lane  enable  ip               mac                port\n");
  for (uint32_t l = 0; l < kNumLanes; l++) {
    uint32_t hi = x.rd(md_mac_hi(l));
    std::printf("%4u  %-6s  %-15s  %s  %u\n", l, (hi & kMdEnable) ? "on" : "off", fpgalog::ip_str(x.rd(md_ip(l))).c_str(),
                fpgactl::mac_str(hi & 0xFFFF, x.rd(md_mac_lo(l))).c_str(), x.rd(md_port(l)));
  }
}

uint32_t parse_sym(const std::string& s) {
  uint32_t v = fpgactl::u32("SYM", s);
  if (v >= kNumSym) die("SYM must be 0.." + std::to_string(kNumSym - 1));
  return v;
}

int usage() {
  std::fprintf(stderr,
               "usage: exctl [-d BDF] [-n] [-q] COMMAND\n"
               "  show\n"
               "  band SYM BASE                     price band [BASE, BASE+4095] (refused while orders rest)\n"
               "  halt SYM on|off\n"
               "  clear --yes                       CLEAR: cancel every resting order, start a new epoch\n"
               "  md LANE [ip=A.B.C.D] [mac=XX:XX:XX:XX:XX:XX] [port=N] [on|off]   MD destination of a lane\n"
               "  snap-ms N                         MD snapshot period in ms, 1..1000 (0 = off, bring-up only)\n"
               "  log-ctrl all|none|K,..            LOG_CTRL kind enables (0x01..0x05,0x10,0x20,0x30,0x40)\n"
               "  test: --fake-bar FILE;  bring-up: --expect-major 0xNNNN\n");
  return 2;
}

}  // namespace

int main(int argc, char** argv) {
  const fpgalog::Target t{"exctl", "ku5p_exchange", 0x10EE, 0x9021, 0x4B555043 /* "KUPC" */, 0x0010,
                          0x45584348 /* "EXCH" */, tp::kCompExchange, nullptr, nullptr, writable, effects};
  std::vector<std::string> a(argv + 1, argv + argc);
  try {
    fpgactl::Common c = fpgactl::parse_common(a);
    if (a.empty() || a[0] == "-h" || a[0] == "--help") return usage();
    std::string cmd = a[0];
    a.erase(a.begin());
    fpgactl::Ctl x = fpgactl::open_ctl(t, c, cmd != "show");
    if (cmd == "show" && a.empty()) {
      show(x);
    } else if (cmd == "band" && a.size() == 2) {
      uint32_t s = parse_sym(a[0]), base = fpgactl::u32("BASE", a[1]);
      if (uint64_t(base) + 4095 > 0xFFFFFFFFull) die("BASE + 4095 must fit in 32 bits");
      if (x.rd(R_RESTING)) std::fprintf(stderr, "exctl: note: %u orders rest; the exchange applies a band only "
                                                          "while the symbol's books are empty\n", x.rd(R_RESTING));
      x.wr(band_reg(s), base, ("BAND_BASE[" + sym_name(s) + "]").c_str());
    } else if (cmd == "halt" && a.size() == 2) {
      uint32_t s = parse_sym(a[0]);
      bool on = fpgactl::onoff(a[1]);
      x.wr(halt_reg(s), on ? 1 : 0, ("HALT[" + sym_name(s) + "]").c_str());
    } else if (cmd == "clear") {
      if (a.size() != 1 || a[0] != "--yes")
        die("clear cancels every resting order and starts a new epoch (MD seq, refs, sessions restart); "
            "run 'exctl clear --yes' to do it");
      uint32_t e0 = x.rd(R_EPOCH), rest = x.rd(R_RESTING);
      x.wo(R_CLEAR, kClearMagic, "CLEAR");
      if (!x.dry) {
        bool done = x.wait_for(1000, [&] { return x.rd(R_EPOCH) != e0; });
        if (!done) {
          std::printf("FAIL CLEAR: EPOCH still %u after 1 s\n", e0);
          return 1;
        }
        std::printf("CLEAR done: epoch %u -> %u, %u resting orders canceled\n", e0, x.rd(R_EPOCH), rest);
      }
    } else if (cmd == "md" && !a.empty()) {
      uint32_t l = fpgactl::u32("LANE", a[0]);
      if (l >= kNumLanes) die("LANE must be 0..3");
      bool have_ip = false, have_mac = false, have_port = false, have_en = false, en = false;
      uint32_t ip = 0, mhi = 0, mlo = 0, port = 0;
      for (size_t i = 1; i < a.size(); i++) {
        const std::string& k = a[i];
        if (k.rfind("ip=", 0) == 0) ip = fpgactl::ipv4(k.substr(3)), have_ip = true;
        else if (k.rfind("mac=", 0) == 0) fpgactl::mac(k.substr(4), mhi, mlo), have_mac = true;
        else if (k.rfind("port=", 0) == 0) {
          port = fpgactl::u32("port", k.substr(5));
          if (port == 0 || port > 65535) die("port must be 1..65535");
          have_port = true;
        } else if (k == "on" || k == "off") en = k == "on", have_en = true;
        else die("md: unknown argument '" + k + "' (ip=, mac=, port=, on|off)");
      }
      uint32_t hi = x.rd(md_mac_hi(l));
      bool was_on = hi & kMdEnable;
      bool final_on = have_en ? en : was_on;
      bool change = have_ip || have_mac || have_port;
      // Disable first while the destination changes, enable last (never send MD to a half-written one).
      if (change && was_on && !x.wr(md_mac_hi(l), hi & ~kMdEnable, ("MD_DST_MAC_HI[" + std::to_string(l) + "]").c_str())) {
        std::printf("ABORT: lane %u could not be disabled; no field written, lane left as it was\n", l);
        return 1;
      }
      if (have_ip) x.wr(md_ip(l), ip, ("MD_DST_IP[" + std::to_string(l) + "]").c_str());
      if (have_mac) x.wr(md_mac_lo(l), mlo, ("MD_DST_MAC_LO[" + std::to_string(l) + "]").c_str());
      if (have_port) x.wr(md_port(l), port, ("MD_DST_PORT[" + std::to_string(l) + "]").c_str());
      uint32_t newhi = (have_mac ? mhi : (hi & 0xFFFF)) | (final_on ? kMdEnable : 0);
      if (have_mac || final_on != was_on || (change && was_on)) {
        if (x.failures && final_on) {
          std::printf("not enabling lane %u: a field was not applied\n", l);
          newhi &= ~kMdEnable;
        }
        x.wr(md_mac_hi(l), newhi, ("MD_DST_MAC_HI[" + std::to_string(l) + "]").c_str());
      }
    } else if (cmd == "snap-ms" && a.size() == 1) {
      uint32_t v = fpgactl::u32("N", a[0]);
      if (v > 1000) die("snap-ms must be 0..1000");
      if (v == 0) std::fprintf(stderr, "exctl: warning: snapshots off; receivers rely on sequenced 'Q's only\n");
      x.wr(R_SNAP_MS, v, "SNAP_MS");
    } else if (cmd == "log-ctrl" && a.size() == 1) {
      x.wr(fpgalog::R_LOG_CTRL, fpgalog::parse_enable(a[0]), "LOG_CTRL", fpgalog::kCtrlEnableMask);
    } else {
      return usage();
    }
    return x.failures ? 1 : 0;
  } catch (const std::exception& e) {
    std::fprintf(stderr, "exctl: %s\n", e.what());
    return 2;
  }
}
