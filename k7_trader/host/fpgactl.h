// fpgactl.h - shared helpers of exctl (ku5p_exchange/host) and trctl (k7_trader/host): BAR0
// register writes with read-back, on top of fpgalog.h (device selection, identity check, fake BAR).
// Byte-identical copies live in ku5p_exchange/host/ and k7_trader/host/; change both together.
#pragma once
#include "fpgalog.h"

#include <ctime>
#include <functional>

namespace fpgactl {

using fpgalog::die;

struct Ctl {
  const fpgalog::Target& t;
  std::unique_ptr<fpgalog::Bar> bar;
  bool dry = false, quiet = false;
  int failures = 0;
  // Optional design counter of lost register writes (trader: WR_LOST); a write during which it grows
  // is reported as lost even if the read-back happens to match.
  std::function<uint32_t()> lost_count;

  uint32_t rd(uint32_t off) { return bar->rd(off); }
  // Optional sticky "a write was lost" status bit (trader: STATUS bit 1).
  std::function<bool()> lost_flag;
  // A write is applied some time after it is issued (the trader's write queue: ~0.2 us, longer when
  // busy), so the read-back is polled for up to `settle_ms` before a mismatch counts.
  int settle_ms = 10;

  // Writes `v` to `off` and reads it back. `expect` is the value the applied register must read
  // (default: v, under `mask`). A mismatch after settle_ms means the design refused or did not apply
  // the write; a grown lost_count or a newly set lost_flag means the write was lost.
  bool wr(uint32_t off, uint32_t v, const char* name, uint32_t mask = 0xFFFFFFFFu, int64_t expect = -1) {
    uint32_t want = expect >= 0 ? uint32_t(expect) : (v & mask);
    if (dry) {
      std::printf("would write 0x%03X %-16s = 0x%08X (%u)\n", off, name, v, v);
      return true;
    }
    uint32_t before = bar->rd(off);
    uint32_t lost0 = lost_count ? lost_count() : 0;
    bool flag0 = lost_flag ? lost_flag() : false;
    bar->wr(off, v);
    uint32_t got = 0;
    auto lost_now = [&] { return (lost_count && lost_count() != lost0) || (lost_flag && !flag0 && lost_flag()); };
    wait_for(settle_ms, [&] {
      got = bar->rd(off) & mask;
      return got == want || lost_now();
    });
    bool lost = lost_now();
    bool ok = got == want && !lost;
    if (!quiet || !ok)
      std::printf("%s 0x%03X %-16s %u -> %u%s\n", ok ? "set " : "FAIL", off, name, before & mask, got,
                  lost ? " (write LOST: the design's write queue was full)"
                       : ok ? "" : (" (wrote " + std::to_string(v) + ", not applied)").c_str());
    if (!ok) failures++;
    return ok;
  }
  // Write-only register (no read-back possible).
  void wo(uint32_t off, uint32_t v, const char* name) {
    if (dry) {
      std::printf("would write 0x%03X %-16s = 0x%08X\n", off, name, v);
      return;
    }
    bar->wr(off, v);
    if (!quiet) std::printf("set  0x%03X %-16s <- 0x%08X (write-only)\n", off, name, v);
  }
  // Polls `cond` for up to `ms` milliseconds.
  bool wait_for(int ms, const std::function<bool()>& cond) {
    for (int i = 0; i <= ms; i++) {
      if (cond()) return true;
      timespec ts{0, 1000000};
      nanosleep(&ts, nullptr);
    }
    return false;
  }
};

// Common options: -d BDF, --fake-bar FILE, --expect-major 0xNNNN, -n (dry run), -q. They are removed
// from args; the rest is the command.
struct Common {
  std::string bdf, fake_bar;
  int expect_major = -1;
  uint32_t fake_delay_us = 0;  // fake BAR: writes take effect after this delay
  bool dry = false, quiet = false;
};
inline Common parse_common(std::vector<std::string>& a) {
  Common c;
  for (size_t i = 0; i < a.size();) {
    auto take = [&]() -> std::string {
      if (i + 1 >= a.size()) die(a[i] + " needs a value");
      std::string v = a[i + 1];
      a.erase(a.begin() + long(i), a.begin() + long(i) + 2);
      return v;
    };
    if (a[i] == "-d") c.bdf = take();
    else if (a[i] == "--fake-bar") c.fake_bar = take();
    else if (a[i] == "--fake-apply-delay-us") c.fake_delay_us = fpgalog::num("--fake-apply-delay-us", take().c_str());
    else if (a[i] == "--expect-major") c.expect_major = int(fpgalog::num("--expect-major", take().c_str()) & 0xFFFF);
    else if (a[i] == "-n" || a[i] == "--dry-run") c.dry = true, a.erase(a.begin() + long(i));
    else if (a[i] == "-q" || a[i] == "--quiet") c.quiet = true, a.erase(a.begin() + long(i));
    else i++;
  }
  return c;
}
// `writer`: the command writes registers. Writers take an exclusive lock per card
// (/run/lock/fpgactl-<bdf>.lock; <fake bar>.ctl.lock in tests), so two exctl/trctl processes can't
// interleave their write sequences. Read-only commands, dry runs and drainers (their own lock) don't.
inline Ctl open_ctl(const fpgalog::Target& t, const Common& c, bool writer) {
  Ctl x{t, fpgalog::open_bar(t, c.bdf, c.fake_bar, "", 0, 0, 0, c.fake_delay_us)};
  uint32_t ver = fpgalog::identify(*x.bar, t, c.expect_major);
  if (writer && !c.dry) {
    std::string lp = c.fake_bar.empty() ? "/run/lock/fpgactl-" + x.bar->where() + ".lock" : c.fake_bar + ".ctl.lock";
    int fd = open(lp.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) die("cannot open lock " + lp + ": " + strerror(errno));
    if (flock(fd, LOCK_EX | LOCK_NB) < 0)
      die("another exctl/trctl is writing to this card (" + lp + "); run one writer at a time");
    // released when the process exits
  }
  x.dry = c.dry;
  x.quiet = c.quiet;
  if (!c.quiet) std::fprintf(stderr, "%s: %s on %s, VERSION 0x%08x%s\n", t.tool, t.design, x.bar->where().c_str(), ver,
                             c.dry ? " (dry run: nothing is written)" : "");
  return x;
}

inline uint32_t u32(const std::string& what, const std::string& s) { return fpgalog::num(what.c_str(), s.c_str()); }
inline bool onoff(const std::string& s) {
  if (s == "on" || s == "1") return true;
  if (s == "off" || s == "0") return false;
  die("expected on|off, got '" + s + "'");
}
inline uint32_t ipv4(const std::string& s) {
  unsigned a, b, c, d;
  char extra;
  if (std::sscanf(s.c_str(), "%u.%u.%u.%u%c", &a, &b, &c, &d, &extra) != 4 || a > 255 || b > 255 || c > 255 || d > 255)
    die("bad IPv4 address '" + s + "'");
  return (a << 24) | (b << 16) | (c << 8) | d;
}
// "02:4B:37:00:00:6E" -> hi = 0x024B (first two bytes), lo = 0x3700006E (last four bytes).
inline void mac(const std::string& s, uint32_t& hi, uint32_t& lo) {
  unsigned m[6];
  char extra;
  if (std::sscanf(s.c_str(), "%x:%x:%x:%x:%x:%x%c", &m[0], &m[1], &m[2], &m[3], &m[4], &m[5], &extra) != 6)
    die("bad MAC address '" + s + "'");
  for (unsigned v : m)
    if (v > 255) die("bad MAC address '" + s + "'");
  hi = (m[0] << 8) | m[1];
  lo = (m[2] << 24) | (m[3] << 16) | (m[4] << 8) | m[5];
}
inline std::string mac_str(uint32_t hi, uint32_t lo) {
  char b[24];
  std::snprintf(b, sizeof b, "%02X:%02X:%02X:%02X:%02X:%02X", (hi >> 8) & 255, hi & 255, lo >> 24, (lo >> 16) & 255,
                (lo >> 8) & 255, lo & 255);
  return b;
}

}  // namespace fpgactl
