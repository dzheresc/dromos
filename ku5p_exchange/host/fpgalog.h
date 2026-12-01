// fpgalog.h - shared core of exlog (ku5p_exchange/host) and trlog (k7_trader/host): drains the
// trading sim's event log (protocol.md "Logging"), through the v1 PIO registers or the v2 log DMA
// (ku5p_exchange/doc/logdma.md: a ring of host hugepages), writes raw 64-byte records and/or
// decodes them, and reports log_seq gaps and LOG_DROPS.
// Byte-identical copies live in ku5p_exchange/host/ and k7_trader/host/; change both together.
// Each front end defines a Target and calls fpgalog::run(). Header-only, C++17, no dependencies
// besides ../include/trading_proto.h.
#pragma once
#include <dirent.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/vfs.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fstream>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include "../include/trading_proto.h"

namespace fpgalog {

// ---- register map: the only place the offsets live -------------------------------------------
// 0x000/0x004 are the common ID/VERSION registers of every design (ku5p_pcie / k7_cap base).
// The log registers are the same on both cards (team lead, 2026-11-29; R3 uses them on the K7).
constexpr uint32_t R_ID = 0x000, R_VER = 0x004;
constexpr uint32_t R_LOG_COUNT = 0xE00;  // complete records waiting in the FIFO (read restarts a partial record)
constexpr uint32_t R_LOG_DATA = 0xE04;   // 16 reads = one record, little-endian words; popped on the 16th
constexpr uint32_t R_LOG_DROPS = 0xE08;  // records dropped because the FIFO was full (cumulative)
constexpr uint32_t R_LOG_CTRL = 0xE0C;   // bits 0..8 enable kinds (kLogKinds order), bit 31 LOG_CLEAR
constexpr uint32_t R_MAGIC = 0xE28;      // design magic ("EXCH" / "TRDR")
constexpr uint32_t R_LOG_SEQ = 0xE34;    // last log_seq assigned (also to dropped records)
constexpr uint32_t kCtrlClear = 1u << 31;  // write 1: empties the FIFO, zeroes LOG_DROPS, self-clears
constexpr uint32_t kCtrlEnableMask = 0x1FF;  // reset value: all kinds on
// LOG_CTRL enable bit i <-> record kind kLogKinds[i] (protocol.md "Logging").
constexpr uint8_t kLogKinds[9] = {0x01, 0x02, 0x03, 0x04, 0x05, 0x10, 0x20, 0x30, 0x40};
constexpr uint16_t kCodeRegWrite = 0x0100;  // kind 0x20: PCIe register write, peer_ip = offset, aux = value
constexpr size_t kBarBytes = 4096;
// Log DMA block (logdma.md), BAR0 0x100..0x17F, the same on both cards.
constexpr uint32_t L_CTRL = 0x100, L_STATUS = 0x104, L_BLKCFG = 0x10C, L_TBL_IDX = 0x110, L_TBL_LO = 0x114,
                   L_TBL_HI = 0x118, L_TIMEOUT = 0x11C, L_STAT_LO = 0x120, L_STAT_HI = 0x124, L_STAT_THR = 0x128,
                   L_TAIL = 0x12C, L_HEAD_LO = 0x130, L_HEAD_HI = 0x134, L_RECORDS = 0x138, L_TLPS = 0x13C,
                   L_STALLS = 0x140, L_ABORT_RECS = 0x144, L_KA = 0x108, L_ID = 0x17C;
constexpr uint32_t kLdmaId = 0x4C444D41;  // "LDMA"
constexpr uint32_t kLdmaEn = 1, kLdmaReset = 2, kLdmaAbort = 4;       // LDMA_CTRL
constexpr uint32_t kLdmaStEn = 1, kLdmaBusy = 2, kLdmaBme = 4, kLdmaStall = 8, kLdmaAborted = 16,
                   kLdmaKaExpired = 32;                                  // LDMA_STATUS
constexpr uint32_t kRecBytes = 64;
constexpr uint32_t kAllOnes = 0xFFFFFFFFu;

class Bar;

// What a front end drains.
struct Target {
  const char* tool;       // "exlog"
  const char* design;     // "ku5p_exchange"
  uint16_t vendor, device;
  uint32_t id;            // BAR0 0x000 board ID ("KUPC" / "K7PC")
  uint16_t ver_major;     // VERSION >> 16 = design family
  uint32_t magic;         // BAR0 R_MAGIC
  uint8_t component;      // tp::kCompExchange / kCompTrader
  void (*stats)(Bar&) = nullptr;  // --stats: print the design's counters (read-only), or null
  // Design-specific text for event records (kinds 0x10..0x40, incl. register names in 0x20/0x0100);
  // return "" to use the generic decoding.
  std::string (*describe)(const tp::LogRecord&) = nullptr;
  // RW/WO registers in 0xE00..0xFFC (the BAR0 map); used by the fake BAR to log register writes.
  bool (*writable)(uint32_t off) = nullptr;
  // Fake BAR only: the design's side effects of a register write (read-back of the applied value,
  // refused writes, self-clearing bits...). `regs` is the fake register file, `old` the value before.
  void (*fake_effects)(volatile uint32_t* regs, uint32_t off, uint32_t v, uint32_t old) = nullptr;
};

inline const Target* g_target = nullptr;  // set by run(); used by fmt_record()

// Start-up timing (--startup-timing): phases from run()'s start to the log DMA's EN. Under load
// the card's FIFO (~4k records) covers only ~20 ms, so this has to stay short.
inline uint64_t mono_ns() {
  timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return uint64_t(t.tv_sec) * 1000000000ull + uint64_t(t.tv_nsec);
}
inline uint64_t g_t0_ns = 0;
inline std::vector<std::pair<const char*, uint64_t>> g_phases;
inline void startup_mark(const char* what) { g_phases.push_back({what, mono_ns()}); }

// Names of the log registers shared by both designs ("" = not one of them).
inline std::string log_reg_name(uint32_t off) {
  switch (off) {
    case R_LOG_COUNT: return "LOG_COUNT";
    case R_LOG_DATA: return "LOG_DATA";
    case R_LOG_DROPS: return "LOG_DROPS";
    case R_LOG_CTRL: return "LOG_CTRL";
    case R_MAGIC: return "MAGIC";
    case R_LOG_SEQ: return "LOG_SEQ";
  }
  return "";
}
// "reg write 0xE0C LOG_CTRL = 0x800001FF (LOG_CLEAR)" with an optional register name.
inline std::string reg_write_text(uint32_t off, uint32_t v, const std::string& name) {
  char b[160];
  std::snprintf(b, sizeof b, "reg write 0x%03X%s%s = 0x%X", off, name.empty() ? "" : " ", name.c_str(), v);
  std::string s = b;
  if (off == R_LOG_CTRL && (v & kCtrlClear)) s += " (LOG_CLEAR)";
  return s;
}

[[noreturn]] inline void die(const std::string& m) { throw std::runtime_error(m); }

// ---- BAR access ------------------------------------------------------------------------------
class Bar {
 public:
  virtual ~Bar() = default;
  virtual uint32_t rd(uint32_t off) = 0;
  virtual void wr(uint32_t off, uint32_t v) = 0;
  virtual std::string where() const = 0;
  // Log DMA: memory decoding + bus mastering in the PCI command register (real card).
  virtual void enable_bus_master() {}
  // Called once per host poll; lets the fake BAR's DMA model move records (no-op on hardware).
  virtual void tick() {}
  // Fake BAR only: DMA bus addresses are host virtual addresses (no IOMMU, no pagemap).
  virtual bool fake() const { return false; }
};

// Real device: sysfs resource0 of the PCI function (needs root, no driver bound).
class SysfsBar : public Bar {
 public:
  explicit SysfsBar(const std::string& bdf) : bdf_(bdf) {
    std::string base = "/sys/bus/pci/devices/" + bdf;
    if (FILE* en = std::fopen((base + "/enable").c_str(), "w")) {  // memory decoding on
      std::fputs("1", en);
      std::fclose(en);
    }
    fd_ = open((base + "/resource0").c_str(), O_RDWR | O_SYNC);
    if (fd_ < 0) die("open " + base + "/resource0: " + strerror(errno) + " (run as root?)");
    void* p = mmap(nullptr, kBarBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, 0);
    if (p == MAP_FAILED) die("mmap BAR0 failed");
    p_ = static_cast<volatile uint32_t*>(p);
  }
  ~SysfsBar() override {
    munmap(const_cast<uint32_t*>(p_), kBarBytes);
    close(fd_);
  }
  // 32-bit volatile accesses only: a 64-bit read of LOG_DATA would also hit the next register
  // (protocol.md). Each call is exactly one 4-byte MMIO load or store.
  uint32_t rd(uint32_t off) override { return p_[off / 4]; }
  void wr(uint32_t off, uint32_t v) override { p_[off / 4] = v; }
  std::string where() const override { return bdf_; }
  void enable_bus_master() override {
    std::string cp = "/sys/bus/pci/devices/" + bdf_ + "/config";
    int cfg = open(cp.c_str(), O_RDWR);
    if (cfg < 0) die("open " + cp + ": " + strerror(errno));
    uint16_t cmd = 0;
    if (pread(cfg, &cmd, 2, 4) != 2) { close(cfg); die("read the PCI command register"); }
    cmd |= 0x0006;  // memory space + bus master
    if (pwrite(cfg, &cmd, 2, 4) != 2) { close(cfg); die("write the PCI command register"); }
    close(cfg);
  }

 private:
  std::string bdf_;
  int fd_ = -1;
  volatile uint32_t* p_ = nullptr;
};

// Test double: a file mmap'd in place of resource0 (ID, VERSION, LOG_DROPS, LOG_CTRL are read from
// it at their offsets, so a test can change them while the tool runs), plus a model of the log
// FIFO with the hardware's read side effects, fed from a file of raw 64-byte records:
//   - LOG_COUNT returns the records waiting (at most `visible` new ones per read, to emulate a
//     FIFO that fills while it is drained) and restarts a partially read record at word 0;
//   - LOG_DATA returns the next word of the head record and pops it on the 16th word;
//   - every `drop_every`-th record is "dropped" (never enters the FIFO) and LOG_DROPS in the file is
//     incremented, as the FPGA does when the FIFO is full;
//   - `preload` records are already in the FIFO when the tool starts;
//   - LOG_SEQ is the log_seq of the last record that arrived or was dropped;
//   - a LOG_CTRL write stores the enables (records of disabled kinds are no longer logged and use no
//     log_seq) and, with bit 31, empties the FIFO and zeroes LOG_DROPS (log_seq continues, leaving a
//     gap); every register write is itself logged (kind 0x20 code 0x0100) when kind 0x20 is enabled;
//   - with `dma` (--fake-dma) the log DMA block of logdma.md, as an engine that runs one step per
//     tick() (one per host poll) and per LDMA_TAIL write: (1) write back the head of the previous
//     step's data, (2) copy the records it holds into the ring (block table entries are host virtual
//     addresses), never more than the ring size ahead of LDMA_TAIL, at most `dma_burst` per step
//     (0 = all), (3) while EN, take up to 8 more records from the FIFO into its buffer. So data
//     lags a step behind EN = 0 and the head lags its data, as on the card: BUSY = EN or held records
//     or an unreported head. ABORT and the keep-alive (LDMA_KA_MS, wall clock) discard the buffer
//     into LDMA_ABORT_RECS, with no writeback after; EN is ignored after an abort until RESET.
//     EN = 1 in the file at start = a card left running by a dead host. LOG_DATA reads 0 while
//     EN or BUSY. `dma_bad_head_at` N: the writeback after N records is corrupt (test of the
//     tool's error path).
class FakeBar : public Bar {
 public:
  FakeBar(const std::string& bar_file, const std::string& fifo_file, uint32_t visible, uint32_t drop_every,
          uint32_t preload)
      : file_(bar_file), visible_(visible ? visible : 0xFFFFFFFFu), drop_every_(drop_every) {
    fd_ = open(bar_file.c_str(), O_RDWR);
    if (fd_ < 0) die("open fake BAR " + bar_file + ": " + strerror(errno));
    struct stat st;
    if (fstat(fd_, &st) < 0 || size_t(st.st_size) < kBarBytes) die("fake BAR file must be >= 4096 bytes");
    void* p = mmap(nullptr, kBarBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, 0);
    if (p == MAP_FAILED) die("mmap fake BAR failed");
    p_ = static_cast<volatile uint32_t*>(p);
    if (!fifo_file.empty()) {
      std::ifstream f(fifo_file, std::ios::binary);
      if (!f) die("open fake FIFO " + fifo_file);
      tp::LogRecord r;
      uint32_t n = 0;
      while (f.read(reinterpret_cast<char*>(&r), sizeof r)) {
        if (drop_every_ && ++n % drop_every_ == 0) {
          dropped_.push_back({pending_.size(), r.log_seq});  // dropped just before this position
          continue;
        }
        pending_.push_back(r);
      }
    }
    arrive(preload);  // already in the FIFO when the tool starts
  }
  ~FakeBar() override {
    munmap(const_cast<uint32_t*>(p_), kBarBytes);
    close(fd_);
  }
  uint32_t rd(uint32_t off) override {
    apply_due();  // delayed writes whose time has come (see apply_delay_ns)
    if (dma && off >= 0x100 && off < 0x180) return dma_rd(off);
    if (off == R_LOG_COUNT && dma && dma_busy()) {
      arrive(visible_);
      return uint32_t(fifo_.size() - head_);
    }
    if (off == R_LOG_DATA && dma && dma_busy()) return 0;  // DMA mode: PIO reads pop nothing
    if (off == R_LOG_COUNT) {
      word_ = 0;  // restart a partial record
      arrive(visible_);  // up to `visible` more records arrive
      return uint32_t(fifo_.size() - head_);
    }
    if (off == R_LOG_SEQ) return last_seq_;
    if (off == R_LOG_DATA) {
      if (head_ >= fifo_.size()) return 0;  // empty FIFO: hardware returns 0 and does not advance
      uint32_t w;
      std::memcpy(&w, reinterpret_cast<const uint8_t*>(&fifo_[head_]) + 4 * word_, 4);
      if (++word_ == 16) {
        word_ = 0;
        head_++;
      }
      return w;
    }
    return p_[off / 4];
  }
  // Writes take effect `apply_delay_ns` after they are issued (0 = at once), like the trader's write
  // queue: until then the old value reads back.
  void wr(uint32_t off, uint32_t v) override {
    if (apply_delay_ns == 0) return apply_write(off, v);
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    delayed_.push_back({uint64_t(t.tv_sec) * 1000000000ull + uint64_t(t.tv_nsec) + apply_delay_ns, off, v});
  }
  uint64_t apply_delay_ns = 0;
  void apply_due() {
    if (delayed_.empty()) return;
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    uint64_t now = uint64_t(t.tv_sec) * 1000000000ull + uint64_t(t.tv_nsec);
    while (!delayed_.empty() && delayed_.front().due <= now) {  // in order, as a queue
      auto d = delayed_.front();
      delayed_.erase(delayed_.begin());
      apply_write(d.off, d.v);
    }
  }
  void apply_write(uint32_t off, uint32_t v) {
    writes.push_back({off, v});
    if (dma && off >= 0x100 && off < 0x180) return dma_wr(off, v);
    uint32_t old = p_[off / 4];
    if (off == R_LOG_CTRL) {
      if (v & kCtrlClear) {
        head_ = fifo_.size();  // FIFO emptied (log_seq is not reset: the cleared records leave a gap)
        word_ = 0;
        p_[R_LOG_DROPS / 4] = 0;
      }
      p_[off / 4] = v & ~kCtrlClear;  // LOG_CLEAR self-clears
    } else {
      p_[off / 4] = v;
      if (effects_) effects_(p_, off, v, old);
    }
    // A write to a RW/WO register in 0xE00..0xFFC is always logged, whatever LOG_CTRL says (after it
    // takes effect): kind 0x20 code 0x0100, peer_ip = offset, aux = value. It takes the next log_seq;
    // later records from the file are renumbered after it. Other offsets are not logged.
    if (off < 0xE00 || off > 0xFFC || !writable_ || !writable_(off)) return;
    tp::LogRecord r{};
    r.component = component_;
    r.kind = tp::kLogState;
    r.code = kCodeRegWrite;
    r.log_seq = ++last_seq_;
    r.peer_ip = off;
    r.aux = v;
    seq_shift_++;
    fifo_.push_back(r);
  }
  // ---- log DMA model ----
  bool dma = false;
  uint32_t dma_burst = 0;
  uint64_t dma_bad_head_at = 0;
  uint64_t dma_arrive_ns = 0;  // --fake-arrive-us: one record per this many ns (0 = `visible` per step)
  uint32_t dma_arrive_at_en = 0;  // --fake-arrive-at-en: records that arrive (and may be dropped) as EN is set
  bool fake() const override { return true; }
  void tick() override {
    apply_due();
    step();
  }
  bool dma_busy() const { return en_ || !hold_.empty() || wb_pend_; }
  static uint64_t now_ns() {
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return uint64_t(t.tv_sec) * 1000000000ull + uint64_t(t.tv_nsec);
  }
  void step() {
    if (!dma) return;
    if (!loaded_) {  // a card left running by a previous (dead) host
      loaded_ = true;
      en_ = p_[L_CTRL / 4] & kLdmaEn;
      ka_t_ = now_ns();
      return;  // state only: the old engine's buffer is not modelled
    }
    ka_check();
    if (wb_pend_) {  // (1) the head of the previous step's data
      uint64_t sa = uint64_t(p_[L_STAT_HI / 4]) << 32 | p_[L_STAT_LO / 4];
      uint64_t h = dhead_;
      if (dma_bad_head_at && drecs_ >= dma_bad_head_at) h += 32;  // corrupt: not a record boundary
      __atomic_store_n(reinterpret_cast<uint64_t*>(sa), h, __ATOMIC_RELEASE);
      wb_pend_ = false;
    }
    uint32_t shift = p_[L_BLKCFG / 4] & 31, nb = (p_[L_BLKCFG / 4] >> 16) & 0x7F;
    uint64_t ring = uint64_t(nb) << shift;
    uint32_t tail = p_[L_TAIL / 4];
    uint32_t moved = 0;
    bool st = false;
    while (!hold_.empty() && (dma_burst == 0 || moved < dma_burst)) {  // (2)
      if (uint32_t(dhead_) - tail >= ring) { st = true; break; }
      uint64_t o = dhead_ % ring;
      uint64_t a = tbl_[o >> shift] + (o & ((uint64_t(1) << shift) - 1));
      std::memcpy(reinterpret_cast<void*>(a), &hold_.front(), kRecBytes);
      hold_.erase(hold_.begin());
      dhead_ += kRecBytes;
      moved++;
    }
    if (st && !stalled_) dstalls_++;
    stalled_ = st;
    if (moved) {
      dtlps_ += moved;
      wb_pend_ = true;
    }
    if (en_) fill_hold();  // (3)
  }
  // The card's timer runs on its own: an access after the expiry time finds the engine aborted, and
  // a late LDMA_TAIL write can't revive it (checked before the write restarts the timer).
  void ka_check() {
    uint32_t ka = p_[L_KA / 4] & 0xFFFF;
    if (en_ && ka && now_ns() - ka_t_ > uint64_t(ka) * 1000000) {
      fill_hold();  // the engine kept taking records while the host was silent
      ka_exp_ = true;
      abort_now();
    }
  }
  // records that arrived since the last step go into the FIFO; the engine's buffer takes up to 8
  void fill_hold() {
    size_t k = visible_;
    if (dma_arrive_ns) {  // records arrive on a clock, not per access
      if (!t_arr0_) t_arr0_ = now_ns();
      uint64_t due = (now_ns() - t_arr0_) / dma_arrive_ns;
      k = due > n_arr_ ? size_t(due - n_arr_) : 0;
      n_arr_ += k;
    }
    arrive(k);
    while (hold_.size() < 8 && head_ < fifo_.size()) {
      hold_.push_back(fifo_[head_++]);
      drecs_++;
    }
  }
  void abort_now() {
    en_ = false;
    p_[L_CTRL / 4] = 0;
    aborted_ = true;
    // the TLP on the stream is finished: its record is in the ring and in LDMA_HEAD, but no head
    // writeback follows (so LDMA_HEAD is ahead of the written-back head, as on the card)
    uint32_t shift = p_[L_BLKCFG / 4] & 31, nb = (p_[L_BLKCFG / 4] >> 16) & 0x7F;
    uint64_t ring = uint64_t(nb) << shift;
    if (!hold_.empty() && uint32_t(dhead_) - p_[L_TAIL / 4] < ring) {
      uint64_t o = dhead_ % ring;
      std::memcpy(reinterpret_cast<void*>(tbl_[o >> shift] + (o & ((uint64_t(1) << shift) - 1))), &hold_.front(), kRecBytes);
      hold_.erase(hold_.begin());
      dhead_ += kRecBytes;
    }
    abort_recs_ += hold_.size();
    drecs_ -= hold_.size();
    hold_.clear();
    wb_pend_ = false;  // no writeback after an abort
    stalled_ = false;
  }
  uint32_t dma_rd(uint32_t off) {
    if (!loaded_) step();
    ka_check();
    switch (off) {
      case L_CTRL: return en_ ? kLdmaEn : 0;
      case L_STATUS:
        return (en_ ? kLdmaStEn : 0) | (dma_busy() ? kLdmaBusy : 0) | kLdmaBme | (stalled_ ? kLdmaStall : 0) |
               (aborted_ ? kLdmaAborted : 0) | (ka_exp_ ? kLdmaKaExpired : 0);
      case L_HEAD_LO: hi_hold_ = uint32_t(dhead_ >> 32); return uint32_t(dhead_);
      case L_HEAD_HI: return hi_hold_;
      case L_RECORDS: return uint32_t(drecs_);
      case L_TLPS: return uint32_t(dtlps_);
      case L_STALLS: return uint32_t(dstalls_);
      case L_ABORT_RECS: return uint32_t(abort_recs_);
      case L_ID: return kLdmaId;
    }
    return p_[off / 4];
  }
  void dma_wr(uint32_t off, uint32_t v) {
    if (!loaded_) step();
    ka_check();
    switch (off) {
      case L_CTRL:
        if (v & kLdmaAbort) {
          abort_now();
          return;
        }
        if ((v & kLdmaReset) && !dma_busy()) {
          dhead_ = drecs_ = dtlps_ = dstalls_ = abort_recs_ = 0;
          aborted_ = ka_exp_ = false;
          p_[L_TAIL / 4] = 0;
        }
        if (aborted_) v &= ~kLdmaEn;  // EN only after RESET
        if ((v & kLdmaEn) && !en_) {
          ka_t_ = now_ns();
          arrive(dma_arrive_at_en);  // records that arrived during the tool's start-up (test hook)
        }
        en_ = v & kLdmaEn;
        p_[off / 4] = v & kLdmaEn;
        return;
      case L_BLKCFG: {
        uint32_t sh = std::min(std::max(v & 31, 12u), 30u), nb = (v >> 16) & 0x7FF;
        nb = nb == 0 ? 1 : std::min(nb, 64u);
        p_[off / 4] = nb << 16 | sh;
        return;
      }
      case L_TBL_HI:
        tbl_[p_[L_TBL_IDX / 4] & 63] = uint64_t(v) << 32 | p_[L_TBL_LO / 4];
        break;
      case L_STAT_LO: v &= ~7u; break;
      case L_KA: v &= 0xFFFF; break;
      case L_TAIL:
        p_[off / 4] = v;
        ka_t_ = now_ns();
        step();  // the card runs while the host works: space given back is reused at once
        return;
      case L_STATUS: case L_HEAD_LO: case L_HEAD_HI: case L_RECORDS: case L_TLPS: case L_STALLS:
      case L_ABORT_RECS: case L_ID:
        return;  // read-only
    }
    p_[off / 4] = v;
  }
  struct Delayed { uint64_t due; uint32_t off, v; };
  std::vector<Delayed> delayed_;
  uint8_t component_ = 0;              // for the register-write records (set by run())
  bool (*writable_)(uint32_t) = nullptr;  // the design's RW/WO registers (set by open_bar())
  void (*effects_)(volatile uint32_t*, uint32_t, uint32_t, uint32_t) = nullptr;  // design write effects
  std::vector<std::pair<uint32_t, uint32_t>> writes;
  std::string where() const override { return "fake " + file_; }

 private:
  void arrive(size_t k) {
    size_t target = std::min(pending_.size(), arrived_ + k);
    while (arrived_ < target) {
      while (di_ < dropped_.size() && dropped_[di_].first <= arrived_) {
        p_[R_LOG_DROPS / 4] = p_[R_LOG_DROPS / 4] + 1;
        last_seq_ = uint32_t(int64_t(dropped_[di_].second) + seq_shift_);
        di_++;
      }
      tp::LogRecord r = pending_[arrived_];
      r.log_seq = uint32_t(int64_t(r.log_seq) + seq_shift_);
      if (enabled(r.kind)) {
        last_seq_ = r.log_seq;
        fifo_.push_back(r);
      } else {
        seq_shift_--;  // a disabled kind is not logged at all: it consumes no log_seq
      }
      arrived_++;
    }
    if (arrived_ == pending_.size())  // drops after the last record happen too
      for (; di_ < dropped_.size(); di_++) {
        p_[R_LOG_DROPS / 4] = p_[R_LOG_DROPS / 4] + 1;
        last_seq_ = uint32_t(int64_t(dropped_[di_].second) + seq_shift_);
      }
  }
  bool enabled(uint8_t kind) const {
    uint32_t en = p_[R_LOG_CTRL / 4];
    for (int i = 0; i < 9; i++)
      if (kLogKinds[i] == kind) return en & (1u << i);
    return true;
  }
  std::string file_;
  int fd_ = -1;
  volatile uint32_t* p_ = nullptr;
  std::vector<tp::LogRecord> pending_, fifo_;
  std::vector<std::pair<size_t, uint32_t>> dropped_;  // (position, log_seq)
  size_t head_ = 0, arrived_ = 0, di_ = 0;
  uint32_t word_ = 0, visible_, drop_every_, last_seq_ = 0;
  int64_t seq_shift_ = 0;  // renumbering after inserted register-write records / skipped kinds
  bool en_ = false, stalled_ = false, loaded_ = false, wb_pend_ = false, aborted_ = false, ka_exp_ = false;
  uint64_t dhead_ = 0, drecs_ = 0, dtlps_ = 0, dstalls_ = 0, abort_recs_ = 0, ka_t_ = 0, t_arr0_ = 0, n_arr_ = 0;
  uint32_t hi_hold_ = 0;
  uint64_t tbl_[64] = {};
  std::vector<tp::LogRecord> hold_;  // the engine's buffer
};

// Serializes all accesses to a Bar: the DMA session's keep-alive thread writes LDMA_TAIL and reads
// LDMA_STATUS while the main thread polls (on the card each access is one MMIO load/store anyway;
// the fake BAR's model is not thread-safe).
class LockedBar : public Bar {
 public:
  explicit LockedBar(std::unique_ptr<Bar> b) : b_(std::move(b)) {}
  uint32_t rd(uint32_t off) override {
    std::lock_guard<std::mutex> g(m_);
    return b_->rd(off);
  }
  void wr(uint32_t off, uint32_t v) override {
    std::lock_guard<std::mutex> g(m_);
    b_->wr(off, v);
  }
  std::string where() const override { return b_->where(); }
  void enable_bus_master() override {
    std::lock_guard<std::mutex> g(m_);
    b_->enable_bus_master();
  }
  void tick() override {
    std::lock_guard<std::mutex> g(m_);
    b_->tick();
  }
  bool fake() const override { return b_->fake(); }

 private:
  std::unique_ptr<Bar> b_;
  std::mutex m_;
};

// ---- device selection (as fpgaflash) ---------------------------------------------------------
inline std::string read1(const std::string& p) {
  std::ifstream f(p);
  std::string s;
  std::getline(f, s);
  return s;
}
inline std::vector<std::string> scan(const Target& t) {
  std::vector<std::string> out;
  DIR* d = opendir("/sys/bus/pci/devices");
  if (!d) die("cannot open /sys/bus/pci/devices");
  while (dirent* e = readdir(d)) {
    if (e->d_name[0] == '.') continue;
    std::string b = std::string("/sys/bus/pci/devices/") + e->d_name;
    if (std::strtoul(read1(b + "/vendor").c_str(), nullptr, 16) == t.vendor &&
        std::strtoul(read1(b + "/device").c_str(), nullptr, 16) == t.device)
      out.push_back(e->d_name);
  }
  closedir(d);
  return out;
}

// ---- decoding --------------------------------------------------------------------------------
inline char pc(uint8_t c) { return c >= 32 && c < 127 ? char(c) : '?'; }
inline std::string ip_str(uint32_t ip) {
  char b[20];
  std::snprintf(b, sizeof b, "%u.%u.%u.%u", ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255);
  return b;
}
inline const char* comp_name(uint8_t c) {
  return c == tp::kCompExchange ? "EX" : c == tp::kCompTrader ? "TR" : c == tp::kCompClient ? "CL" : "??";
}
inline const char* kind_name(uint8_t k) {
  switch (k) {
    case tp::kLogOeIn: return "OE-in ";
    case tp::kLogOeOut: return "OE-out";
    case tp::kLogMdOut: return "MD-out";
    case tp::kLogMdIn: return "MD-in ";
    case tp::kLogHdr: return "HDR   ";
    case tp::kLogDecision: return "DECIDE";
    case tp::kLogState: return "STATE ";
    case tp::kLogError: return "ERROR ";
    case tp::kLogStats: return "STATS ";
  }
  return "KIND? ";
}

// One 32-byte protocol message. `request`: client -> exchange set ('O'/'X'); else responses or MD.
inline std::string fmt_msg(const tp::Msg& m, bool md, bool request) {
  char b[200];
  if (md) {
    switch (m.type) {
      case tp::kMdAdd:
        std::snprintf(b, sizeof b, "A add     sym %u %c %u@%u ref %u", m.md_add.symbol, pc(m.md_add.side),
                      m.md_add.qty, m.md_add.price, m.md_add.order_ref);
        return b;
      case tp::kMdExec:
        std::snprintf(b, sizeof b, "E exec    sym %u %c %u@%u ref %u match %u", m.md_exec.symbol,
                      pc(m.md_exec.side), m.md_exec.qty, m.md_exec.price, m.md_exec.order_ref, m.md_exec.match_id);
        return b;
      case tp::kMdCancel:
        std::snprintf(b, sizeof b, "X reduce  sym %u %c ref %u canceled %u remaining %u", m.md_cancel.symbol,
                      pc(m.md_cancel.side), m.md_cancel.order_ref, m.md_cancel.canceled, m.md_cancel.remaining);
        return b;
      case tp::kMdTop: {
        auto& q = m.md_top;
        char bid[32] = "--", ask[32] = "--";
        if (q.flags & tp::kTopBidValid) std::snprintf(bid, sizeof bid, "%u@%u", q.bid_qty, q.bid_px);
        if (q.flags & tp::kTopAskValid) std::snprintf(ask, sizeof ask, "%u@%u", q.ask_qty, q.ask_px);
        std::snprintf(b, sizeof b, "Q top     sym %u bid %s ask %s", q.symbol, bid, ask);
        return b;
      }
    }
  } else if (request) {
    if (m.type == tp::kEnter) {
      auto& e = m.enter;
      std::snprintf(b, sizeof b, "O enter   sym %u %c %s %u@%u user %u tok %u", e.symbol, pc(e.side),
                    e.tif == tp::kIoc ? "IOC" : e.tif == tp::kDay ? "DAY" : "tif?", e.qty, e.price, e.user, e.token);
      return b;
    }
    if (m.type == tp::kCancel) {
      auto& x = m.cancel;
      std::snprintf(b, sizeof b, "X cancel  sym %u ref %u user %u tok %u", x.symbol, x.order_ref, x.user, x.token);
      return b;
    }
  } else {
    switch (m.type) {
      case tp::kAccepted: {
        auto& a = m.accepted;
        std::snprintf(b, sizeof b, "A accept  sym %u %c %s %u@%u user %u tok %u ref %u", a.symbol, pc(a.side),
                      a.tif == tp::kIoc ? "IOC" : "DAY", a.qty, a.price, a.user, a.token, a.order_ref);
        return b;
      }
      case tp::kExecuted: {
        auto& e = m.executed;
        std::snprintf(b, sizeof b, "E exec    sym %u %c %u@%u %c user %u tok %u ref %u match %u leaves %u", e.symbol,
                      pc(e.side), e.qty, e.price, pc(e.liquidity), e.user, e.token, e.order_ref, e.match_id, e.leaves);
        return b;
      }
      case tp::kCanceled: {
        auto& c = m.canceled;
        std::snprintf(b, sizeof b, "C cancel  sym %u qty %u reason %c user %u tok %u ref %u", c.symbol, c.qty,
                      pc(c.reason), c.user, c.token, c.order_ref);
        return b;
      }
      case tp::kRejected: {
        auto& j = m.rejected;
        std::snprintf(b, sizeof b, "J reject  sym %u of '%c' reason %c user %u tok %u", j.symbol, pc(j.rej_type),
                      pc(j.reason), j.user, j.token);
        return b;
      }
    }
  }
  std::string s = std::string(1, pc(m.type)) + " ?       ";
  for (int i = 0; i < 32; i++) {
    std::snprintf(b, sizeof b, "%02x%s", m.raw[i], i % 4 == 3 && i != 31 ? " " : "");
    s += b;
  }
  return s;
}

inline std::string fmt_record(const tp::LogRecord& r) {
  char pre[160];
  std::snprintf(pre, sizeof pre, "%llu %s #%-8u p%u d%-5u %s ", (unsigned long long)r.ts, comp_name(r.component),
                r.log_seq, r.port, r.dgram_id, kind_name(r.kind));
  std::string s = pre;
  tp::Msg m;
  std::memcpy(m.raw, r.msg, 32);
  // Message sets: on the exchange OE-in = requests; on the trader/client OE-out = requests.
  bool exch = r.component == tp::kCompExchange;
  char b[200];
  std::string peer = " [" + ip_str(r.peer_ip) + ":" + std::to_string(r.peer_port) + "]";
  std::string lat = r.aux ? " lat " + std::to_string(r.aux) + (r.component == tp::kCompClient ? " ns" : " cyc") : "";
  switch (r.kind) {
    case tp::kLogOeIn: return s + fmt_msg(m, false, exch) + peer + lat;
    case tp::kLogOeOut: return s + fmt_msg(m, false, !exch) + peer + lat;
    case tp::kLogMdOut:
    case tp::kLogMdIn: return s + fmt_msg(m, true, false) + peer + lat;
    case tp::kLogHdr: {
      tp::Header h;
      std::memcpy(&h, r.msg, sizeof h);
      std::snprintf(b, sizeof b, "%s %s(%04x) v%u count %u seq %u epoch %u flags %u ts48 %llu",
                    r.code == 1 ? "in " : r.code == 2 ? "out" : "?  ",
                    h.magic == tp::kMagicOE ? "OE" : h.magic == tp::kMagicMD ? "MD" : "??", h.magic, h.version,
                    h.count, h.seq, h.epoch, h.flags, (unsigned long long)tp::get_ts48(h));
      return s + b + peer;
    }
    default: {
      if (g_target && g_target->describe) {
        std::string d = g_target->describe(r);
        if (!d.empty()) return s + d;
      }
      if (r.kind == tp::kLogState && r.code == kCodeRegWrite)
        return s + reg_write_text(r.peer_ip, r.aux, log_reg_name(r.peer_ip));
      uint32_t w[8];
      std::memcpy(w, r.msg, 32);
      // Event codes are per component (each README); printed numerically.
      std::snprintf(b, sizeof b, "code %u w20 0x%x w24 %u aux %u words %x %x %x %x %x %x %x %x", r.code, r.peer_ip,
                    r.peer_port, r.aux, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
      return s + b;
    }
  }
}

// ---- drain -----------------------------------------------------------------------------------
inline volatile std::sig_atomic_t g_stop = 0;

// Decoded output to stdout, written so that a reader that stops reading can't keep a stop request
// from being acted on: buffered here, written with poll() and at most PIPE_BUF bytes per write()
// (never blocks on a pipe), checking g_stop every 100 ms. Once a stop was requested, stdout gets
// 1 s more; then the output is given up (an output error: the raw -o file stays complete).
struct StdoutWriter {
  std::string buf;
  bool failed = false, timed_out = false;
  uint64_t stop_seen_ns = 0;
  static uint64_t now_ns() {
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return uint64_t(t.tv_sec) * 1000000000ull + uint64_t(t.tv_nsec);
  }
  bool line(const std::string& s) {
    if (failed) return false;
    buf += s;
    buf += '\n';
    return buf.size() < (1u << 16) || flush();
  }
  bool flush() {
    size_t off = 0;
    while (!failed && off < buf.size()) {
      pollfd pf{1, POLLOUT, 0};
      int r = poll(&pf, 1, 100);
      if (r < 0 && errno != EINTR) failed = true;
      if (r > 0 && (pf.revents & (POLLERR | POLLHUP | POLLNVAL))) { errno = EPIPE; failed = true; }
      if (r > 0 && (pf.revents & POLLOUT)) {
        ssize_t w = write(1, buf.data() + off, std::min<size_t>(buf.size() - off, 4096));
        if (w > 0) off += size_t(w);
        else if (w < 0 && errno != EINTR && errno != EAGAIN) failed = true;
        continue;
      }
      if (g_stop) {
        if (!stop_seen_ns) stop_seen_ns = now_ns();
        else if (now_ns() - stop_seen_ns > 1000000000ull) { timed_out = failed = true; errno = ETIMEDOUT; }
      }
    }
    buf.erase(0, off);
    return !failed;
  }
};

struct Options {
  std::string bdf, out, fake_bar, fake_fifo;
  bool decode = false, follow = false, quiet = false, clear = false, stats = false, strict = false, startup_timing = false;
  int enable = -1;  // LOG_CTRL enable mask to write (-1 = leave)
  int expect_major = -1;
  uint32_t batch = 256, visible = 0, drop_every = 0, preload = 0;
  double duration = 0;
  int interval_us = -1;  // poll interval when idle: PIO 1000, DMA 100
  std::string transport = "auto";  // auto | pio | dma
  std::string fake_ring_file;      // test: the fake ring in a kept, never-cleared file
  uint32_t ring_mb = 16, ka_ms = 200;
  bool fake_dma = false;
  uint32_t fake_dma_burst = 0, fake_ring_shift = 12, fake_ring_blocks = 2, fake_bad_head_at = 0, fake_arrive_us = 0, fake_arrive_at_en = 0;
};

inline void usage(const Target& t) {
  std::fprintf(stderr,
               "usage: %s [-d BDF] [-o FILE] [--decode] [--follow] [--duration S] [--interval-us N] [--batch N]\n"
               "          [--transport auto|pio|dma] [--ring-mb N]\n"
               "       %s --list\n"
               "  Drains the %s event log (protocol.md \"Logging\"): v1 PIO (BAR0 LOG_COUNT/LOG_DATA,\n"
               "  ~35k records/s at most) or the v2 log DMA into a ring of 2 MB hugepages (logdma.md).\n"
               "  -o FILE       append raw 64-byte records to FILE (default: decode to stdout)\n"
               "  --decode      also decode to stdout when -o is given\n"
               "  --follow      keep polling until Ctrl-C / --duration (default: drain once and exit)\n"
               "  --strict      records dropped before the drainer started also give rc 1\n"
               "  --startup-timing  print where the time from start to the log DMA's EN went\n"
               "  --batch N     PIO: at most N records per LOG_COUNT read (256)\n"
               "  --transport T auto (default: DMA if the card has it, else PIO) | pio | dma\n"
               "  --ring-mb N   DMA ring size, 2..128 MB, even (16); root, hugepages, no IOMMU\n"
               "  --ka-ms N     DMA keep-alive: the card aborts N ms after the last TAIL write (200; 0 = off)\n"
               "  --interval-us N  poll interval when idle (PIO 1000, DMA 100)\n"
               "  --stats       print the design's BAR0 counters (read-only) and exit\n"
               "  --clear       LOG_CLEAR first: empty the FIFO, zero LOG_DROPS (log_seq continues)\n"
               "  --enable K,.. set the LOG_CTRL kind enables first (all | none | 0x01,0x02,..,0x40)\n"
               "  --expect-major 0xNNNN  accept another VERSION family (bring-up only)\n"
               "  test: --fake-bar FILE [--fake-fifo RECORDS] [--fake-visible N] [--fake-drop-every N] [--fake-preload N]\n"
               "        [--fake-dma [--fake-dma-burst N] [--fake-ring-shift S] [--fake-ring-blocks N] [--fake-dma-bad-head-at N] [--fake-arrive-us N] [--fake-ring-file F] [--fake-arrive-at-en N]]\n",
               t.tool, t.tool, t.design);
}

inline uint32_t num(const char* opt, const char* v) {
  // base 10, or explicit 0x hex; no trailing junk
  if (!v || !*v) die(std::string(opt) + " needs a value");
  bool hex = v[0] == '0' && (v[1] == 'x' || v[1] == 'X');
  char* e;
  errno = 0;
  unsigned long long x = std::strtoull(v + (hex ? 2 : 0), &e, hex ? 16 : 10);
  if (*e || errno || x > 0xFFFFFFFFull || v[0] == '-') die(std::string("bad value for ") + opt + ": " + v);
  return uint32_t(x);
}

// Opens BAR0 of the target (the single matching PCI function, or -d BDF), or a fake BAR file.
inline std::unique_ptr<Bar> open_bar(const Target& t, const std::string& bdf_in, const std::string& fake_bar,
                                     const std::string& fake_fifo = "", uint32_t visible = 0, uint32_t drop_every = 0,
                                     uint32_t preload = 0, uint32_t apply_delay_us = 0) {
  std::unique_ptr<Bar> bar;
  if (!fake_bar.empty()) {
    auto* fb = new FakeBar(fake_bar, fake_fifo, visible, drop_every, preload);
    fb->apply_delay_ns = uint64_t(apply_delay_us) * 1000;
    fb->component_ = t.component;
    fb->writable_ = t.writable;
    fb->effects_ = t.fake_effects;
    bar.reset(fb);
    return bar;
  }
  std::string bdf = bdf_in;
  if (!bdf.empty() && bdf.find(':') == bdf.rfind(':')) bdf = "0000:" + bdf;
  char pid[16];
  std::snprintf(pid, sizeof pid, "%04x:%04x", t.vendor, t.device);
  if (!bdf.empty()) {  // -d: check that one function instead of scanning the bus (start-up time)
    std::string b = "/sys/bus/pci/devices/" + bdf;
    if (std::strtoul(read1(b + "/vendor").c_str(), nullptr, 16) != t.vendor ||
        std::strtoul(read1(b + "/device").c_str(), nullptr, 16) != t.device)
      die(bdf + " is not a " + t.design + " device (wrong PCI ID or not present)");
    bar.reset(new SysfsBar(bdf));
    return bar;
  }
  auto all = scan(t);
  if (all.empty()) die("no " + std::string(t.design) + " device (PCI ID " + pid + ") found");
  if (all.size() > 1) {
    std::string m = "several devices found, pick one with -d:";
    for (auto& b : all) m += "\n  " + b;
    die(m);
  }
  bdf = all[0];
  bar.reset(new SysfsBar(bdf));
  return bar;
}

// Refuses anything but the target design: ID, VERSION family and MAGIC. Returns VERSION.
inline uint32_t identify(Bar& bar, const Target& t, int expect_major) {
  uint32_t id = bar.rd(R_ID), ver = bar.rd(R_VER);
  if (id == kAllOnes && ver == kAllOnes) die("BAR0 reads all-ones: link down or device gone");
  uint16_t want = expect_major >= 0 ? uint16_t(expect_major) : t.ver_major;
  uint32_t magic = (id == t.id && (ver >> 16) == want) ? bar.rd(R_MAGIC) : 0;
  if (id != t.id || (ver >> 16) != want || magic != t.magic) {
    char b[240];
    std::snprintf(b, sizeof b,
                  "%s: ID 0x%08x VERSION 0x%08x MAGIC 0x%08x is not %s (want ID 0x%08x, VERSION 0x%04xxxxx, MAGIC 0x%08x)",
                  bar.where().c_str(), id, ver, magic, t.design, t.id, want, t.magic);
    die(b);
  }
  return ver;
}

// ---- log DMA (logdma.md) --------------------------------------------------------------------
// Host memory of the ring: `nblocks` blocks of 2^shift bytes, virtually contiguous at `va` (so a
// record at ring offset o is at va + o), block i at bus address bus[i]; plus an 8-byte head
// writeback word. Real card: 2 MB hugepages (shift 21) and the physical addresses from
// /proc/self/pagemap (root, no IOMMU: as k7cap). The pages are a hugetlbfs file
// (/dev/hugepages/fpgalog-<bdf>.ring, kept after exit), so whatever the card still writes after
// the process is gone lands in pages nobody else gets; the next run reuses the file. Without a
// hugetlbfs mount: anonymous hugepages, with a warning. Fake BAR: heap memory, bus address = virtual.
class DmaRing {
 public:
  static constexpr size_t kHuge = size_t(1) << 21;
  DmaRing(bool fake, uint32_t nblocks, uint32_t shift, const std::string& file = "")
      : fake_(fake), nblocks_(nblocks), shift_(shift) {
    size_t blk = size_t(1) << shift;
    if (fake) {
      bytes_ = size_t(nblocks) * blk + 4096;  // ring, then the writeback page
      if (!file.empty()) {
        // --fake-ring-file: a regular file kept between runs and never cleared, like the real
        // hugetlbfs ring (so a test can show that a stale head from the last session is never used)
        int fd = open(file.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (fd < 0) die("open " + file + ": " + strerror(errno));
        if (ftruncate(fd, off_t(bytes_)) < 0) { close(fd); die("ftruncate " + file); }
        void* p = mmap(nullptr, bytes_, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        close(fd);
        if (p == MAP_FAILED) die("mmap " + file);
        base_ = static_cast<uint8_t*>(p);
        mapped_ = true;
      } else {
        void* p = std::aligned_alloc(blk > 4096 ? blk : 4096, (bytes_ + blk - 1) / blk * blk);
        if (!p) die("fake ring: out of memory");
        base_ = static_cast<uint8_t*>(p);
        std::memset(base_, 0xA5, bytes_);  // not zero: nothing may depend on a cleared ring
      }
      for (uint32_t i = 0; i < nblocks; i++) bus_.push_back(reinterpret_cast<uint64_t>(base_ + i * blk));
      stat_ = base_ + size_t(nblocks) * blk;
      stat_bus_ = reinterpret_cast<uint64_t>(stat_);
      zero_head();
      return;
    }
    if (shift != 21) die("log DMA ring: hugepage blocks are 2 MB");
    size_t pages = nblocks + 1;  // + the writeback page
    startup_mark("ring setup start");
    long freep = std::strtol(read1("/sys/kernel/mm/hugepages/hugepages-2048kB/free_hugepages").c_str(), nullptr, 10);
    if (freep < long(pages)) {  // ask for more (root), as k7cap
      long have = std::strtol(read1("/proc/sys/vm/nr_hugepages").c_str(), nullptr, 10);
      if (FILE* f = std::fopen("/proc/sys/vm/nr_hugepages", "w")) {
        std::fprintf(f, "%ld\n", have + long(pages) - freep);
        std::fclose(f);
      }
    }
    startup_mark("hugepage pool checked");
    bytes_ = pages * kHuge;
    int fd = -1;
    struct statfs sf;
    const long kHugetlbfsMagic = 0x958458f6;
    if (!file.empty()) {
      std::string dir = file.substr(0, file.rfind('/'));
      if (statfs(dir.c_str(), &sf) == 0 && long(sf.f_type) == kHugetlbfsMagic) {
        fd = open(file.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
        if (fd < 0) die("open " + file + ": " + strerror(errno));
        if (ftruncate(fd, off_t(bytes_)) < 0) {
          close(fd);
          die("ftruncate " + file + ": " + strerror(errno) + " (not enough hugepages?)");
        }
        file_ = file;
      } else {
        std::fprintf(stderr, "WARNING %s is not a hugetlbfs mount: anonymous hugepages, which go back to the kernel "
                             "if this process dies with the DMA on\n", dir.c_str());
      }
    }
    void* p = fd >= 0 ? mmap(nullptr, bytes_, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE | MAP_LOCKED, fd, 0)
                      : mmap(nullptr, bytes_, PROT_READ | PROT_WRITE,
                             MAP_PRIVATE | MAP_ANONYMOUS | MAP_HUGETLB | MAP_POPULATE | MAP_LOCKED, -1, 0);
    if (fd >= 0) close(fd);
    if (p == MAP_FAILED)
      die("cannot map " + std::to_string(pages) + " x 2 MB hugepages for the log DMA ring (see /proc/meminfo; --ring-mb or --transport pio)");
    base_ = static_cast<uint8_t*>(p);
    hugepages_ = true;
    startup_mark("ring mapped (hugetlbfs file, pre-faulted)");
    // The ring itself is not cleared: the host only reads below a head the card wrote back, and
    // MAP_POPULATE has faulted every page in (a new file's pages come zeroed from the kernel; a
    // reused file keeps its pages, so a restart costs no zeroing). Only the head writeback word
    // must be 0 before EN: a reused file holds the last session's head.
    stat_ = base_ + size_t(nblocks) * kHuge;
    zero_head();
    int pm = open("/proc/self/pagemap", O_RDONLY | O_CLOEXEC);
    if (pm < 0) die("open /proc/self/pagemap");
    for (size_t i = 0; i < pages; i++) {
      uint64_t pa = phys(pm, base_ + i * kHuge);
      if (phys(pm, base_ + i * kHuge + kHuge - 4096) != pa + kHuge - 4096) { close(pm); die("hugepage not physically contiguous"); }
      if (i < nblocks) bus_.push_back(pa);
      else stat_bus_ = pa;
    }
    close(pm);
    startup_mark("physical addresses (pagemap)");
  }
  ~DmaRing() {
    if (hugepages_ || mapped_) munmap(base_, bytes_);
    else std::free(base_);
  }
  // The head writeback word must be 0 before EN: a reused ring (file) holds the last session's head.
  void zero_head() { __atomic_store_n(reinterpret_cast<uint64_t*>(stat_), uint64_t(0), __ATOMIC_RELEASE); }
  DmaRing(const DmaRing&) = delete;
  DmaRing& operator=(const DmaRing&) = delete;
  uint64_t ring_bytes() const { return uint64_t(nblocks_) << shift_; }
  const uint8_t* rec(uint64_t off) const { return base_ + off % ring_bytes(); }
  uint64_t head() const { return __atomic_load_n(reinterpret_cast<const uint64_t*>(stat_), __ATOMIC_ACQUIRE); }
  const std::vector<uint64_t>& bus() const { return bus_; }
  uint64_t stat_bus() const { return stat_bus_; }
  uint32_t nblocks() const { return nblocks_; }
  uint32_t shift() const { return shift_; }
  const std::string& file() const { return file_; }

 private:
  static uint64_t phys(int fd, const void* v) {
    uint64_t va = reinterpret_cast<uint64_t>(v), ent = 0;
    ssize_t n = pread(fd, &ent, 8, off_t(va / 4096 * 8));
    if (n != 8) die("read /proc/self/pagemap");
    if (!(ent >> 63) || (ent & ((uint64_t(1) << 55) - 1)) == 0) die("pagemap gives no physical address (run as root)");
    return (ent & ((uint64_t(1) << 55) - 1)) * 4096 + (va & 4095);
  }
  bool fake_, hugepages_ = false, mapped_ = false;
  std::string file_;
  uint32_t nblocks_, shift_;
  size_t bytes_ = 0;
  uint8_t* base_ = nullptr;
  uint8_t* stat_ = nullptr;
  uint64_t stat_bus_ = 0;
  std::vector<uint64_t> bus_;
};

// Before any FIFO access on a card with the log DMA block (logdma.md step 1): if the engine is on
// or busy (a previous drainer went away), ABORT it and wait for BUSY = 0. On a card built before
// ABORT existed the same write is EN = 0, which drains (into the old ring) instead. Returns the
// records the abort discarded.
inline uint32_t ldma_quiesce(Bar& bar, const char* tool) {
  uint32_t st = bar.rd(L_STATUS);
  if (!(st & (kLdmaStEn | kLdmaBusy))) return 0;
  uint32_t ab0 = bar.rd(L_ABORT_RECS);
  bar.wr(L_CTRL, kLdmaAbort);
  for (int i = 0; i <= 1000 && (bar.rd(L_STATUS) & kLdmaBusy); i++) {
    bar.tick();
    usleep(100);
  }
  if (bar.rd(L_STATUS) & kLdmaBusy) die("log DMA left running by a previous drainer is still BUSY 100 ms after ABORT");
  uint32_t ab = bar.rd(L_ABORT_RECS) - ab0;
  std::fprintf(stderr, "%s: WARNING the log DMA was left %s (a previous drainer went away): aborted, %u records it held "
                       "discarded (a log_seq gap)\n", tool, st & kLdmaStEn ? "running" : "busy", ab);
  return ab;
}

// Programs and runs the card's log DMA (logdma.md "Polling contract", steps 2-3); the stop is
// step 4. LDMA_TAIL is written by a keep-alive thread only, never by the consumer: every 1 ms it
// writes the consumed position the main thread published (when it moved, and at least every
// LDMA_KA_MS/4 even when it did not), so neither a slow --decode reader nor a blocking file write
// can let the card's keep-alive run out while the process lives. The same thread reads
// LDMA_STATUS and latches ABORTED, which the drain loop checks. TAIL always means "consumed".
// The destructor stops the thread and the engine (EN = 0, then ABORT if it is still BUSY after
// 100 ms), so an exception never leaves the card writing into memory about to be unmapped.
// Whatever else ends the process is covered by the card's keep-alive.
class DmaSession {
 public:
  DmaSession(Bar& bar, DmaRing& ring, uint32_t ka_ms) : bar_(bar), ring_(ring), ka_ms_(ka_ms) {
    if (bar.rd(L_ID) != kLdmaId) die("the card has no log DMA (LDMA_ID)");
    if (bar.rd(L_STATUS) & (kLdmaStEn | kLdmaBusy)) die("log DMA busy at session start (quiesce first)");
    bar.enable_bus_master();
    bar.wr(L_CTRL, kLdmaReset);
    bar.wr(L_BLKCFG, ring.nblocks() << 16 | ring.shift());
    for (uint32_t i = 0; i < ring.nblocks(); i++) {
      bar.wr(L_TBL_IDX, i);
      bar.wr(L_TBL_LO, uint32_t(ring.bus()[i]));
      bar.wr(L_TBL_HI, uint32_t(ring.bus()[i] >> 32));
    }
    bar.wr(L_STAT_LO, uint32_t(ring.stat_bus()));
    bar.wr(L_STAT_HI, uint32_t(ring.stat_bus() >> 32));
    bar.wr(L_STAT_THR, 4096);
    bar.wr(L_TIMEOUT, 2500);  // 10 us
    bar.wr(L_KA, ka_ms);
    bar.wr(L_TAIL, 0);
    if (bar.rd(L_HEAD_LO) != 0 || bar.rd(L_BLKCFG) != (ring.nblocks() << 16 | ring.shift()))
      die("log DMA: RESET / BLKCFG did not apply");
    bar.wr(L_CTRL, kLdmaEn);
    running_ = true;
    th_ = std::thread([this] { keepalive_loop(); });
  }
  ~DmaSession() {
    stop_thread();
    if (!running_) return;
    bar_.wr(L_CTRL, 0);
    if (!wait_idle(100)) {
      bar_.wr(L_CTRL, kLdmaAbort);
      wait_idle(100);
    }
  }
  // records [tail, head) are in host memory
  uint64_t head() const { return ring_.head(); }
  // the consumer's position: records below it are read and their space may be given back
  void publish(uint64_t consumed) { consumed_.store(consumed, std::memory_order_release); }
  // the card aborted the DMA (ABORT or keep-alive), as seen by the keep-alive thread
  bool aborted() const { return aborted_.load(std::memory_order_acquire); }
  void stop_request() { bar_.wr(L_CTRL, 0); }
  uint32_t status() { return bar_.rd(L_STATUS); }
  uint64_t head_reg() {
    uint64_t lo = bar_.rd(L_HEAD_LO);
    return lo | uint64_t(bar_.rd(L_HEAD_HI)) << 32;
  }
  // after the stop: no more TAIL writes; the destructor leaves the engine alone
  void stopped() {
    stop_thread();
    running_ = false;
  }

 private:
  static uint64_t now_ns() {
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return uint64_t(t.tv_sec) * 1000000000ull + uint64_t(t.tv_nsec);
  }
  void keepalive_loop() {
    sigset_t ss;  // stop signals go to the main thread, which may be waiting on stdout
    sigemptyset(&ss);
    for (int sig : {SIGINT, SIGTERM, SIGHUP, SIGQUIT}) sigaddset(&ss, sig);
    pthread_sigmask(SIG_BLOCK, &ss, nullptr);
    uint64_t tail_wr = 0, last_wr = now_ns();
    while (!quit_.load(std::memory_order_acquire)) {
      timespec ts{0, 1000000};  // 1 ms
      nanosleep(&ts, nullptr);
      uint64_t t = consumed_.load(std::memory_order_acquire), now = now_ns();
      if (t != tail_wr || (ka_ms_ && now - last_wr >= uint64_t(ka_ms_) * 250000)) {
        bar_.wr(L_TAIL, uint32_t(t));
        tail_wr = t;
        last_wr = now;
      }
      if (bar_.rd(L_STATUS) & kLdmaAborted) aborted_.store(true, std::memory_order_release);
    }
  }
  void stop_thread() {
    if (th_.joinable()) {
      quit_.store(true, std::memory_order_release);
      th_.join();
    }
  }
  bool wait_idle(int ms) {
    for (int i = 0; i <= ms * 10; i++) {
      bar_.tick();
      if (!(bar_.rd(L_STATUS) & kLdmaBusy)) return true;
      usleep(100);
    }
    return false;
  }
  Bar& bar_;
  DmaRing& ring_;
  uint32_t ka_ms_;
  bool running_ = false;
  std::atomic<uint64_t> consumed_{0};
  std::atomic<bool> quit_{false}, aborted_{false};
  std::thread th_;
};

// DMA with physical addresses needs no IOMMU translation for the device: no IOMMU group, or a group
// in pass-through ("identity"). Returns "" if fine, else why not.
inline std::string iommu_problem(const std::string& bdf) {
  std::string g = "/sys/bus/pci/devices/" + bdf + "/iommu_group";
  char buf[512];
  ssize_t n = readlink(g.c_str(), buf, sizeof buf - 1);
  if (n < 0) return "";
  buf[n] = 0;
  std::string grp = buf;
  grp = grp.substr(grp.rfind('/') + 1);
  std::string type = read1("/sys/kernel/iommu_groups/" + grp + "/type");
  if (type == "identity") return "";
  return "the device is in IOMMU group " + grp + " (type " + (type.empty() ? "?" : type) +
         "): physical addresses would not reach memory (needs no IOMMU or iommu=pt)";
}

// --stats: the log DMA block, if the card has one.
inline void print_ldma(Bar& b) {
  if (b.rd(L_ID) != kLdmaId) {
    std::printf("LDMA          none (v1 PIO only)\n");
    return;
  }
  uint32_t st = b.rd(L_STATUS), cfg = b.rd(L_BLKCFG);
  uint64_t head = b.rd(L_HEAD_LO);
  head |= uint64_t(b.rd(L_HEAD_HI)) << 32;
  std::printf("LDMA          %s%s%s%s%s%s, %u x %u KB, head %llu, tail %u, records %u, tlps %u, stalls %u, aborted %u, "
              "keep-alive %u ms\n",
              st & kLdmaStEn ? "EN" : "off", st & kLdmaBusy ? " BUSY" : "", st & kLdmaBme ? "" : " NO-BUS-MASTER",
              st & kLdmaStall ? " RING-FULL" : "", st & kLdmaAborted ? " ABORTED" : "", st & kLdmaKaExpired ? " KA-EXPIRED" : "",
              (cfg >> 16) & 0x7FF, (1u << (cfg & 31)) / 1024, (unsigned long long)head, b.rd(L_TAIL), b.rd(L_RECORDS),
              b.rd(L_TLPS), b.rd(L_STALLS), b.rd(L_ABORT_RECS), b.rd(L_KA) & 0xFFFF);
}

// "all" | "none" | comma list of record kinds (0x01..0x05, 0x10, 0x20, 0x30, 0x40) -> LOG_CTRL bits.
inline uint32_t parse_enable(const std::string& s) {
  if (s == "all") return kCtrlEnableMask;
  if (s == "none") return 0;
  uint32_t m = 0;
  size_t p = 0;
  while (p <= s.size()) {
    size_t e = s.find(',', p);
    std::string k = s.substr(p, e == std::string::npos ? std::string::npos : e - p);
    uint32_t v = num("--enable", k.c_str());
    int bit = -1;
    for (int i = 0; i < 9; i++)
      if (kLogKinds[i] == v) bit = i;
    if (bit < 0) die("--enable: " + k + " is not a log kind (0x01..0x05, 0x10, 0x20, 0x30, 0x40)");
    m |= 1u << bit;
    if (e == std::string::npos) break;
    p = e + 1;
  }
  return m;
}

inline int run(const Target& t, int argc, char** argv) {
  g_target = &t;
  g_t0_ns = mono_ns();
  Options o;
  bool list = false;
  try {
    for (int i = 1; i < argc; i++) {
      std::string a = argv[i];
      auto val = [&]() -> const char* { return i + 1 < argc ? argv[++i] : nullptr; };
      if (a == "-d") o.bdf = val() ? argv[i] : "";
      else if (a == "-o") { const char* v = val(); if (!v) die("-o needs a file"); o.out = v; }
      else if (a == "--decode") o.decode = true;
      else if (a == "--follow") o.follow = true;
      else if (a == "--strict") o.strict = true;
      else if (a == "--startup-timing") o.startup_timing = true;
      else if (a == "--quiet" || a == "-q") o.quiet = true;
      else if (a == "--list") list = true;
      else if (a == "--clear") o.clear = true;
      else if (a == "--stats") o.stats = true;
      else if (a == "--enable") { const char* v = val(); if (!v) die("--enable needs a value"); o.enable = int(parse_enable(v)); }
      else if (a == "--duration") { const char* v = val(); if (!v) die("--duration needs a value"); o.duration = std::atof(v); }
      else if (a == "--interval-us") o.interval_us = int(num("--interval-us", val()));
      else if (a == "--batch") o.batch = num("--batch", val());
      else if (a == "--transport") { const char* v = val(); if (!v) die("--transport needs a value"); o.transport = v; }
      else if (a == "--ring-mb") o.ring_mb = num("--ring-mb", val());
      else if (a == "--ka-ms") o.ka_ms = num("--ka-ms", val());
      else if (a == "--fake-dma-bad-head-at") o.fake_bad_head_at = num("--fake-dma-bad-head-at", val());
      else if (a == "--fake-arrive-us") o.fake_arrive_us = num("--fake-arrive-us", val());
      else if (a == "--fake-arrive-at-en") o.fake_arrive_at_en = num("--fake-arrive-at-en", val());
      else if (a == "--fake-ring-file") { const char* v = val(); if (!v) die("--fake-ring-file needs a file"); o.fake_ring_file = v; }
      else if (a == "--fake-dma") o.fake_dma = true;
      else if (a == "--fake-dma-burst") o.fake_dma_burst = num("--fake-dma-burst", val());
      else if (a == "--fake-ring-shift") o.fake_ring_shift = num("--fake-ring-shift", val());
      else if (a == "--fake-ring-blocks") o.fake_ring_blocks = num("--fake-ring-blocks", val());
      else if (a == "--expect-major") o.expect_major = int(num("--expect-major", val()) & 0xFFFF);
      else if (a == "--fake-bar") { const char* v = val(); if (!v) die("--fake-bar needs a file"); o.fake_bar = v; }
      else if (a == "--fake-fifo") { const char* v = val(); if (!v) die("--fake-fifo needs a file"); o.fake_fifo = v; }
      else if (a == "--fake-visible") o.visible = num("--fake-visible", val());
      else if (a == "--fake-drop-every") o.drop_every = num("--fake-drop-every", val());
      else if (a == "--fake-preload") o.preload = num("--fake-preload", val());
      else if (a == "-h" || a == "--help") { usage(t); return 0; }
      else { usage(t); die("unknown argument " + a); }
    }
    if (o.batch == 0) die("--batch must be >= 1");
    if (o.transport != "auto" && o.transport != "pio" && o.transport != "dma") die("--transport: auto, pio or dma");
    if (o.ring_mb < 2 || o.ring_mb > 128 || o.ring_mb % 2) die("--ring-mb: 2..128, even (2 MB hugepages)");
    if (o.ka_ms < 20 && o.ka_ms != 0) die("--ka-ms: 0 (off) or >= 20");
    if (o.ka_ms > 0xFFFF) die("--ka-ms: at most 65535");
    if (o.fake_ring_shift < 12 || o.fake_ring_shift > 21 || o.fake_ring_blocks < 1 || o.fake_ring_blocks > 64)
      die("--fake-ring-shift 12..21, --fake-ring-blocks 1..64");
    if (o.out.empty()) o.decode = true;

    if (list) {
      for (auto& b : scan(t)) std::printf("%s  %04x:%04x\n", b.c_str(), t.vendor, t.device);
      return 0;
    }
    std::unique_ptr<Bar> bar = open_bar(t, o.bdf, o.fake_bar, o.fake_fifo, o.visible, o.drop_every, o.preload);
    if (auto* fb = dynamic_cast<FakeBar*>(bar.get())) {
      fb->dma = o.fake_dma;
      fb->dma_burst = o.fake_dma_burst;
      fb->dma_bad_head_at = o.fake_bad_head_at;
      fb->dma_arrive_ns = uint64_t(o.fake_arrive_us) * 1000;
      fb->dma_arrive_at_en = o.fake_arrive_at_en;
    }
    bar.reset(new LockedBar(std::move(bar)));  // the DMA keep-alive thread shares it

    // Identify the design before touching the FIFO (a LOG_DATA read pops a record).
    uint32_t ver = identify(*bar, t, o.expect_major);
    startup_mark("device opened and identified");
    if (o.stats) {  // read-only: no FIFO access, no writes
      if (!t.stats) die(std::string("--stats: no counter map for ") + t.design + " yet");
      if (o.clear || o.enable >= 0) die("--stats cannot be combined with --clear / --enable");
      t.stats(*bar);
      print_ldma(*bar);
      return 0;
    }
    // One drainer per card (taken only now: --stats above reads no FIFO register and runs lock-free
    // next to a drainer): LOG_DATA pops and a LOG_COUNT read restarts the head record, so two
    // readers would corrupt each other's records. Advisory lock per device (per fake BAR file).
    std::string lock_path = o.fake_bar.empty() ? "/run/lock/fpgalog-" + bar->where() + ".lock" : o.fake_bar + ".lock";
    int lock_fd = open(lock_path.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (lock_fd < 0) die("cannot open lock " + lock_path + ": " + strerror(errno));
    if (flock(lock_fd, LOCK_EX | LOCK_NB) < 0)
      die("another drainer (exlog/trlog) holds " + lock_path + " for this card; only one may read the log FIFO");
    // (the lock is released when the process exits)
    startup_mark("drainer lock");

    // Optional control writes (the FPGA logs every one as kind 0x20 code 0x0100).
    if (o.enable >= 0 || o.clear) {
      uint32_t cur = bar->rd(R_LOG_CTRL) & kCtrlEnableMask;
      uint32_t v = (o.enable >= 0 ? uint32_t(o.enable) : cur) | (o.clear ? kCtrlClear : 0);
      bar->wr(R_LOG_CTRL, v);
      if (!o.quiet) std::fprintf(stderr, "%s: LOG_CTRL <- 0x%08x%s\n", t.tool, v, o.clear ? " (LOG_CLEAR)" : "");
    }
    // Transport: DMA when asked, or (auto) when the card has the log DMA block.
    bool has_ldma = bar->rd(L_ID) == kLdmaId;
    if (o.transport == "dma" && !has_ldma) die("--transport dma: this card has no log DMA (LDMA_ID); it is v1 PIO only");
    bool use_dma = o.transport == "dma" || (o.transport == "auto" && has_ldma);
    // A card left with the DMA on (a drainer that went away): stop it first, for PIO too, since
    // LOG_DATA reads 0 while the DMA is on or busy. We hold the drainer lock, so it is nobody's.
    if (has_ldma) ldma_quiesce(*bar, t.tool);
    startup_mark("engine quiesced");
    std::unique_ptr<DmaRing> ring;
    if (use_dma) {
      try {
        if (bar->fake()) ring.reset(new DmaRing(true, o.fake_ring_blocks, o.fake_ring_shift, o.fake_ring_file));
        else {
          std::string why = iommu_problem(bar->where());
          if (!why.empty()) die(why);
          ring.reset(new DmaRing(false, o.ring_mb / 2, 21, "/dev/hugepages/fpgalog-" + bar->where() + ".ring"));
        }
      } catch (const std::exception& e) {
        if (o.transport == "dma") throw;
        std::fprintf(stderr, "%s: WARNING log DMA unavailable (%s); using PIO\n", t.tool, e.what());
        use_dma = false;
      }
    }
    if (o.interval_us < 0) o.interval_us = use_dma ? 100 : 1000;

    // The output file is opened and the signal handlers installed before EN (both cost microseconds):
    // a bad -o then stops before the engine takes any record, and a signal never finds the engine on
    // without a handler.
    FILE* out = nullptr;
    if (!o.out.empty()) {
      out = std::fopen(o.out.c_str(), "ab");
      if (!out) die("open " + o.out + ": " + strerror(errno));
      std::setvbuf(out, nullptr, _IOFBF, 1 << 20);
    }
    // Every way a drain is normally ended goes through the stop sequence below (and the DMA stop):
    // Ctrl-C, kill, a dropped ssh session, Ctrl-\. A closed stdout / output file (EPIPE, ENOSPC)
    // shows as a write error, which also stops it (exit 2).
    for (int sig : {SIGINT, SIGTERM, SIGHUP, SIGQUIT}) std::signal(sig, [](int) { g_stop = 1; });
    std::signal(SIGPIPE, SIG_IGN);
    startup_mark("output open, signal handlers");
    uint32_t ctrl = bar->rd(R_LOG_CTRL), drops0 = bar->rd(R_LOG_DROPS), seq0 = bar->rd(R_LOG_SEQ);
    // EN as early as possible: under load the card's FIFO covers ~20 ms; only the header text and the
    // rest of the start-up report come after
    std::unique_ptr<DmaSession> sessp;
    // LOG_SEQ / LOG_DROPS again right after EN: records numbered in between (the start-up window,
    // ~0.5 ms) the card may still have dropped from a full FIFO; like the backlog they are reported
    // apart, not counted as loss (unless --strict). SEQ before DROPS, so a drop in between counts as
    // after EN. PIO has no window.
    uint32_t seq_en = seq0, drops_en = drops0;
    if (use_dma) {
      sessp.reset(new DmaSession(*bar, *ring, o.ka_ms));
      startup_mark("log DMA enabled (EN)");
      seq_en = bar->rd(R_LOG_SEQ);
      drops_en = bar->rd(R_LOG_DROPS);
    }
    if (!o.quiet) {
      std::string en;
      for (int i = 0; i < 9; i++)
        if (ctrl & (1u << i)) {
          char k[8];
          std::snprintf(k, sizeof k, "%s0x%02x", en.empty() ? "" : ",", kLogKinds[i]);
          en += k;
        }
      char tr[80] = "PIO";
      if (use_dma)
        std::snprintf(tr, sizeof tr, "DMA, ring %u x %u KB, keep-alive %u ms", ring->nblocks(), (1u << ring->shift()) / 1024,
                      o.ka_ms);
      std::fprintf(stderr, "%s: %s on %s, VERSION 0x%08x, LOG_CTRL 0x%08x (kinds %s), LOG_DROPS %u, LOG_SEQ %u, transport %s\n",
                   t.tool, t.design, bar->where().c_str(), ver, ctrl, en.empty() ? "none" : en.c_str(), drops0, seq0, tr);
    }
    if (use_dma && !o.quiet && !g_phases.empty())
      std::fprintf(stderr, "%s: log DMA on %.2f ms after start\n", t.tool, (g_phases.back().second - g_t0_ns) / 1e6);
    if (o.startup_timing) {
      uint64_t prev = g_t0_ns;
      for (auto& ph : g_phases) {
        std::fprintf(stderr, "%s: startup %8.3f ms (+%7.3f) %s\n", t.tool, (ph.second - g_t0_ns) / 1e6,
                     (ph.second - prev) / 1e6, ph.first);
        prev = ph.second;
      }
    }

    bool out_error = false, dma_aborted = false;
    StdoutWriter sout;

    uint64_t n = 0, gaps = 0, lost = 0, other_comp = 0, clear_gaps = 0;
    // Records numbered up to LOG_SEQ at start (seq0) were in the FIFO or already dropped before this
    // drainer ran (a record's fate is decided when it is numbered): their gaps are the idle backlog,
    // reported separately and not a reason for rc 1. Only gaps and drops after the start are.
    uint64_t pre_gaps = 0, pre_lost = 0;
    // splits the missing seqs (a, b) (exclusive) into pre-start and during-drain counts
    // Splits the missing seqs (a, b) (exclusive): up to seq0 = before the start (pre), seq0 < s <= seq_en
    // = in the start-up window between the start and EN (win: the card dropped them while its FIFO
    // was still full and the engine not yet on), the rest = lost while draining (returned).
    auto split_missing = [&](uint32_t a, uint32_t b, uint64_t& pre, uint64_t& win) -> uint32_t {
      if (b <= a + 1) return 0;
      uint32_t lo = a + 1, hi = b - 1;
      uint32_t np = std::min(hi, seq0) >= lo ? std::min(hi, seq0) - lo + 1 : 0;
      uint32_t wlo = std::max(lo, seq0 + 1), whi = std::min(hi, seq_en);
      uint32_t nw = whi >= wlo ? whi - wlo + 1 : 0;
      pre += np;
      win += nw;
      return (b - a - 1) - np - nw;
    };
    uint32_t last_seq = 0;
    bool have_seq = false;
    timespec t0;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    auto elapsed = [&]() {
      timespec t1;
      clock_gettime(CLOCK_MONOTONIC, &t1);
      return double(t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9;
    };
    uint64_t tail_lost = 0, tail_pre = 0, tail_win = 0, win_lost = 0;
    uint32_t left_in_fifo = 0;
    uint32_t drops_base = drops_en;  // LOG_DROPS value that means "nothing new dropped" (after the start-up window)

    uint64_t markers = 0;
    // One record, from either transport: gap accounting, output.
    auto handle = [&](const tp::LogRecord& r) {
      if (r.kind == 0xFF) {  // a LOG_CLEAR marker that got through (logdma.md): no log_seq, not a record
        markers++;
        return;
      }
      n++;
      if (r.component != t.component) other_comp++;
      // log_seq is u32; a wrap (2^32 records) would look like one huge gap. Not reachable in v1.
      if (have_seq && r.log_seq != last_seq + 1) {
        uint32_t miss = r.log_seq > last_seq ? r.log_seq - last_seq - 1 : 0;
        // A LOG_CLEAR discards the FIFO; its own register-write record comes right after the gap.
        bool by_clear = r.kind == tp::kLogState && r.code == kCodeRegWrite && r.peer_ip == R_LOG_CTRL &&
                        (r.aux & kCtrlClear);
        if (by_clear) {
          clear_gaps++;
          if (!o.quiet)
            std::fprintf(stderr, "%s: log_seq gap %u -> %u explained by LOG_CLEAR (%u records cleared)\n", t.tool,
                         last_seq, r.log_seq, miss);
        } else {
          uint64_t pre = 0;
          uint64_t win = 0;
          uint32_t during = r.log_seq > last_seq ? split_missing(last_seq, r.log_seq, pre, win) : 0;
          win_lost += win;
          pre += win;  // reported apart below; neither is loss
          if (pre) {
            pre_gaps++;
            pre_lost += pre;
            if (!o.quiet)
              std::fprintf(stderr, "%s: log_seq gap %u -> %u: %llu records dropped before this drainer's log DMA was on%s\n", t.tool,
                           last_seq, r.log_seq, (unsigned long long)pre, during ? " (and some after, below)" : "");
          }
          if (during || !pre) {
            gaps++;
            lost += during;
            if (!o.quiet)
              std::fprintf(stderr, "%s: WARNING log_seq gap: %u -> %u (%u records lost; LOG_DROPS now %u)\n", t.tool,
                           last_seq, r.log_seq, during ? during : miss, bar->rd(R_LOG_DROPS));
          }
        }
      }
      if (r.kind == tp::kLogState && r.code == kCodeRegWrite && r.peer_ip == R_LOG_CTRL && (r.aux & kCtrlClear))
        drops_base = 0;  // LOG_CLEAR zeroed LOG_DROPS
      last_seq = r.log_seq;
      have_seq = true;
      tail_lost = 0;
      tail_pre = 0;  tail_win = 0;
      if (out && std::fwrite(&r, sizeof r, 1, out) != 1) out_error = true;
      if (o.decode && !sout.line(fmt_record(r))) out_error = true;
      if (out_error) g_stop = 1;
    };

    if (!use_dma) {
      while (!g_stop) {
        if (o.duration > 0 && elapsed() >= o.duration) break;
        // LOG_SEQ before LOG_COUNT: a record numbered by then is either in the FIFO or dropped.
        uint32_t seqnow = bar->rd(R_LOG_SEQ);
        uint32_t cnt = bar->rd(R_LOG_COUNT);
        if (cnt == kAllOnes) die("LOG_COUNT reads all-ones: link down or device gone");
        if (cnt == 0) {
          // FIFO empty: everything numbered up to LOG_SEQ that we have not seen was dropped. This also
          // reveals drops after the last record, which no log_seq gap can show.
          tail_pre = 0;  tail_win = 0;
          tail_lost = have_seq ? split_missing(last_seq, seqnow + 1, tail_pre, tail_win) : 0;
          if (!o.follow) break;
          if ((out && std::fflush(out) != 0) || !sout.flush()) { out_error = true; break; }
          usleep(useconds_t(o.interval_us));
          continue;
        }
        uint32_t take = cnt < o.batch ? cnt : o.batch;
        for (uint32_t k = 0; k < take && !out_error; k++) {
          uint32_t w[16];
          for (int i = 0; i < 16; i++) w[i] = bar->rd(R_LOG_DATA);  // popped on the 16th read
          tp::LogRecord r;
          std::memcpy(&r, w, sizeof r);
          handle(r);
        }
      }
    } else {
      // logdma.md "Polling contract": consume [tail, head) from host memory and publish the
      // position; the session's keep-alive thread returns it to the card through LDMA_TAIL. No BAR
      // reads while records flow.
      DmaSession& sess = *sessp;
      const uint64_t rb = ring->ring_bytes();
      uint64_t tail = 0;
      auto bad_head = [&](uint64_t h) { return h % kRecBytes || h < tail || h - tail > rb; };
      auto consume_to = [&](uint64_t h) -> uint64_t {
        if (bad_head(h)) {
          char b[160];
          std::snprintf(b, sizeof b, "log DMA head %llu is not a valid ring position (tail %llu, ring %llu bytes)",
                        (unsigned long long)h, (unsigned long long)tail, (unsigned long long)rb);
          die(b);
        }
        uint64_t k = 0;
        for (; tail < h && !out_error; tail += kRecBytes, k++) {
          tp::LogRecord r;
          std::memcpy(&r, ring->rec(tail), sizeof r);
          handle(r);
          sess.publish(tail + kRecBytes);
        }
        return k;
      };
      auto consume = [&]() -> uint64_t {
        uint64_t h = sess.head();
        if (bad_head(h)) {  // once more: a torn read is not a reason to die
          usleep(10);
          h = sess.head();
        }
        return consume_to(h);
      };
      // The card aborted (its keep-alive ran out, e.g. the process was stopped, or another tool
      // wrote ABORT): no head writeback follows, so take the records up to LDMA_HEAD (the MMIO read
      // completes after the card's earlier writes), report what was discarded, and stop: rc 2.
      bool card_aborted = false;
      auto on_abort = [&]() {
        card_aborted = true;
        uint32_t st = sess.status();
        uint64_t wb = sess.head(), hr = sess.head_reg();
        consume_to(hr);
        sess.stopped();
        std::fprintf(stderr, "%s: ERROR the card aborted the log DMA (%s): records up to LDMA_HEAD %llu taken (last "
                     "writeback %llu), %u records it held were discarded (LDMA_ABORT_RECS), %u wait in the card's FIFO; "
                     "stopped\n", t.tool,
                     st & kLdmaKaExpired ? "keep-alive expired: no LDMA_TAIL write for --ka-ms" : "ABORT written",
                     (unsigned long long)hr, (unsigned long long)wb, bar->rd(L_ABORT_RECS), bar->rd(R_LOG_COUNT));
      };
      int idle = 0;
      while (!g_stop) {
        if (o.duration > 0 && elapsed() >= o.duration) break;
        if (sess.aborted()) break;
        bar->tick();
        if (consume()) { idle = 0; continue; }
        // drain once: stop after three empty polls with nothing left in the card's FIFO
        if (!o.follow && ++idle >= 3 && bar->rd(R_LOG_COUNT) == 0) break;
        if ((out && std::fflush(out) != 0) || !sout.flush()) { out_error = true; break; }
        usleep(useconds_t(o.interval_us));
      }
      if (sess.aborted() || (sess.status() & kLdmaAborted)) {
        on_abort();
      } else {
        // Stop (step 4): EN = 0; the engine sends what it holds; keep consuming until BUSY = 0.
        sess.stop_request();
        bool idle_now = false;
        for (int i = 0; i < 10000 && !idle_now; i++) {
          bar->tick();
          if (out_error) sess.publish(sess.head());  // output gone: let the engine finish anyway
          else consume();
          idle_now = !(sess.status() & kLdmaBusy);
          if (!idle_now) usleep(100);
        }
        if (!out_error) consume();
        if (sess.status() & kLdmaAborted) {
          on_abort();
        } else if (!idle_now) {
          std::fprintf(stderr, "%s: WARNING log DMA still BUSY 1 s after EN = 0\n", t.tool);
        } else {
          sess.stopped();
          uint64_t hr = sess.head_reg();
          if (hr != tail && !out_error)
            std::fprintf(stderr, "%s: WARNING log DMA HEAD %llu but %llu bytes consumed\n", t.tool, (unsigned long long)hr,
                         (unsigned long long)tail);
          // Engine empty: a record numbered by LOG_SEQ is consumed, dropped, or still in the FIFO.
          uint32_t seqnow = bar->rd(R_LOG_SEQ);
          uint32_t cnt = bar->rd(R_LOG_COUNT);
          tail_pre = 0;  tail_win = 0;
          if (cnt == 0) tail_lost = have_seq ? split_missing(last_seq, seqnow + 1, tail_pre, tail_win) : 0;
          else left_in_fifo = cnt;
        }
      }
      if (card_aborted) dma_aborted = true;
    }
    if (out && std::fclose(out) != 0) out_error = true;
    if (!sout.flush()) out_error = true;
    uint32_t drops1 = bar->rd(R_LOG_DROPS);
    if (drops1 < drops_base) drops_base = 0;  // zeroed by a LOG_CLEAR whose record we did not see
    uint32_t new_drops = drops1 - drops_base;
    uint64_t win_all = win_lost + tail_win, pre_all = pre_lost + tail_pre - win_lost;  // (pre_lost includes the window)
    bool inexact = gaps || tail_lost || new_drops || (o.strict && (pre_all || win_all));
    if (!o.quiet || inexact)
      std::fprintf(stderr,
                   "%s: %llu records in %.2f s, log_seq gaps %llu (%llu lost), LOG_CLEAR gaps %llu, lost after the "
                   "last record %llu (LOG_SEQ %u), LOG_DROPS %u -> %u (+%u)%s%s\n",
                   t.tool, (unsigned long long)n, elapsed(), (unsigned long long)gaps, (unsigned long long)lost,
                   (unsigned long long)clear_gaps, (unsigned long long)tail_lost, bar->rd(R_LOG_SEQ), drops0, drops1,
                   new_drops,
                   other_comp ? ", WARNING records of another component" : "", inexact ? " -- replay is not exact" : "");
    if (pre_all)
      std::fprintf(stderr, "%s: %llu records were dropped before this drainer started (idle backlog: FIFO full; "
                   "LOG_DROPS %u at start): %s\n", t.tool, (unsigned long long)pre_all, drops0,
                   o.strict ? "counted as loss (--strict)" : "not counted as loss (--strict counts them)");
    if (win_all || drops_en != drops0)
      std::fprintf(stderr, "%s: %llu records were dropped in the start-up window, before the log DMA was on "
                   "(LOG_DROPS %u -> %u): %s\n", t.tool, (unsigned long long)win_all, drops0, drops_en,
                   o.strict ? "counted as loss (--strict)" : "not counted as loss (--strict counts them)");
    if (markers && !o.quiet) std::fprintf(stderr, "%s: %llu LOG_CLEAR marker records skipped\n", t.tool, (unsigned long long)markers);
    if (out_error) {
      std::fprintf(stderr, "%s: output error (%s): stopped\n", t.tool,
                   sout.timed_out ? "stdout still blocked 1 s after the stop request; decoded output cut, the -o file "
                                    "is complete" : std::strerror(errno));
      return 2;
    }
    if (dma_aborted) return 2;
    if (left_in_fifo && !o.quiet)
      std::fprintf(stderr, "%s: %u records arrived after the stop and wait in the card's FIFO for the next reader\n", t.tool,
                   left_in_fifo);
    return inexact ? 1 : 0;
  } catch (const std::exception& e) {
    std::fprintf(stderr, "%s: %s\n", t.tool, e.what());
    return 2;
  }
}

}  // namespace fpgalog
