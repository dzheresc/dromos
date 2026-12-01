// common.cpp - clock, log file, UDP sessions, message formatting, option helpers, tracker.
#include "oec.h"
#include <arpa/inet.h>
#include <algorithm>
#include <cctype>
#include <cerrno>
#include <cmath>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <linux/sock_diag.h>
#include <unistd.h>

namespace oec {

volatile int g_stop = 0;
Log g_log;

uint64_t now_ns() {
  timespec t;
  clock_gettime(CLOCK_REALTIME, &t);
  return uint64_t(t.tv_sec) * 1000000000ull + t.tv_nsec;
}
uint64_t mono_ns() {
  timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return uint64_t(t.tv_sec) * 1000000000ull + t.tv_nsec;
}

// ---- log ---------------------------------------------------------------------------------------
std::string default_log_path() {
  time_t t = time(nullptr);
  tm lt;
  localtime_r(&t, &lt);
  char b[64];
  strftime(b, sizeof b, "oec-%Y%m%d.log", &lt);
  return b;
}

bool Log::open(const std::string& path, bool async) {
  fd_ = ::open(path.c_str(), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0666);
  if (fd_ < 0) {
    fprintf(stderr, "oec: cannot open log %s: %s\n", path.c_str(), strerror(errno));
    return false;
  }
  path_ = path;
  static bool at_exit = (atexit([] { g_log.close(); }), true);  // exit() from option errors
  (void)at_exit;
  if (!async) return true;
  // 2^19 records = 32 MB: ~9 s of a 20k msg/s flow (~55k records/s) if the disk stops dead.
  // Allocated (and so faulted in) here, not on the hot path; that costs ~30 ms, which is why the
  // one-shot commands log synchronously. OEC_LOG_RING (records, a power of 2 >= 16) is a test hook.
  size_t n = size_t(1) << 19;
  if (const char* e = getenv("OEC_LOG_RING")) {
    unsigned long v = strtoul(e, nullptr, 10);
    if (v >= 16 && (v & (v - 1)) == 0) n = v;
    else fprintf(stderr, "oec: OEC_LOG_RING=%s ignored (a power of 2 >= 16)\n", e);
  }
  ring_.assign(n, tp::LogRecord{});
  head_ = tail_ = tail_seen_ = 0;
  stop_ = false;
  writer_ = std::thread([this] { write_loop(); });
  return true;
}
bool Log::close() {
  bool ok = true;
  if (writer_.joinable()) {
    stop_.store(true, std::memory_order_release);
    writer_.join();
  }
  if (fd_ >= 0) {
    if (::close(fd_) != 0 && !lost_errno_) lost_errno_ = errno;
    if (lost_ || lost_errno_) {
      fprintf(stderr, "oec: log %s: write error (%s): %llu records not written\n", path_.c_str(),
              strerror(lost_errno_), (unsigned long long)lost_);
      ok = false;
    }
  }
  fd_ = -1;
  ring_.clear();
  return ok;
}
void Log::avoid_cpu(int cpu) {
  if (writer_.joinable()) oec::avoid_cpu(&writer_, cpu);
}
void Log::write(const tp::LogRecord* r, size_t n) {
  const char* p = reinterpret_cast<const char*>(r);
  size_t left = n * sizeof *r;
  while (left) {
    ssize_t w = ::write(fd_, p, left);
    if (w < 0 && errno == EINTR) continue;
    if (w <= 0) {  // disk full, I/O error: said at once, counted, reported at close, exit code 1
      if (!lost_errno_) {
        lost_errno_ = w < 0 ? errno : EIO;
        fprintf(stderr, "oec: log %s: write error (%s): records are being lost\n", path_.c_str(),
                strerror(lost_errno_));
      }
      lost_ += (left + sizeof *r - 1) / sizeof *r;  // a partly written record counts as lost
      return;
    }
    p += w, left -= size_t(w);
  }
}
void Log::write_loop() {
  const uint64_t mask = ring_.size() - 1;
  uint64_t t = tail_.load(std::memory_order_relaxed);
  for (;;) {
    uint64_t h = head_.load(std::memory_order_acquire);
    if (h == t) {
      if (stop_.load(std::memory_order_acquire)) {
        if (head_.load(std::memory_order_acquire) == t) break;
        continue;
      }
      timespec ts{0, 500000};  // idle: 0.5 ms (~30 records at 55k/s; the ring holds seconds)
      nanosleep(&ts, nullptr);
      continue;
    }
    while (t != h) {
      size_t i = size_t(t & mask), n = size_t(std::min<uint64_t>(h - t, ring_.size() - i));
      write(&ring_[i], n);
      t += n;
    }
    tail_.store(t, std::memory_order_release);  // only now may the logging thread reuse the slots
  }
}
void Log::put(tp::LogRecord& r) {
  if (fd_ < 0) return;
  r.component = tp::kCompClient;
  r.port = 0;
  r.log_seq = ++seq_;
  if (ring_.empty()) return write(&r, 1);
  const uint64_t h = head_.load(std::memory_order_relaxed);
  if (h - tail_seen_ >= ring_.size()) {
    // Full: the writer is behind (disk stalled). Wait for it; never drop a record.
    while (h - (tail_seen_ = tail_.load(std::memory_order_acquire)) >= ring_.size()) std::this_thread::yield();
  }
  ring_[size_t(h & (ring_.size() - 1))] = r;
  head_.store(h + 1, std::memory_order_release);
}
void Log::msg(uint8_t kind, uint64_t ts, uint32_t ip, uint16_t port, const tp::Msg& m, uint32_t aux) {
  if (fd_ < 0) return;
  tp::LogRecord r{};
  r.ts = ts;
  r.kind = kind;
  r.dgram_id = dgram_;
  r.peer_ip = ip;
  r.peer_port = port;
  r.aux = aux;
  memcpy(r.msg, m.raw, 32);
  put(r);
}
void Log::hdr(bool out, uint64_t ts, uint32_t ip, uint16_t port, const tp::Header& h) {
  if (fd_ < 0) return;
  tp::LogRecord r{};
  r.ts = ts;
  r.kind = tp::kLogHdr;
  r.code = out ? kHdrOut : kHdrIn;
  if (++dgram_ == 0) dgram_ = 1;
  r.dgram_id = dgram_;
  r.peer_ip = ip;
  r.peer_port = port;
  memcpy(r.msg, &h, sizeof h);
  put(r);
}
void Log::event(uint8_t kind, uint16_t code, uint32_t w20, uint16_t w24, uint32_t aux,
                const uint32_t* words, int nwords) {
  if (fd_ >= 0) event_at(now_ns(), kind, code, w20, w24, aux, words, nwords);
}
void Log::event_at(uint64_t ts, uint8_t kind, uint16_t code, uint32_t w20, uint16_t w24, uint32_t aux,
                   const uint32_t* words, int nwords) {
  if (fd_ < 0) return;
  tp::LogRecord r{};
  r.ts = ts;
  r.kind = kind;
  r.code = code;
  r.peer_ip = w20;
  r.peer_port = w24;
  r.aux = aux;
  if (words) memcpy(r.msg, words, 4 * (nwords > 8 ? 8 : nwords));
  put(r);
}

// ---- network -----------------------------------------------------------------------------------
uint32_t parse_ip(const std::string& s) {
  if (s == "localhost") return 0x7f000001;
  in_addr a;
  if (inet_pton(AF_INET, s.c_str(), &a) != 1) return 0;
  return ntohl(a.s_addr);
}
std::string ip_str(uint32_t ip) {
  char b[20];
  snprintf(b, sizeof b, "%u.%u.%u.%u", ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255);
  return b;
}

static bool bind_local(int fd, const std::string& ip, uint16_t port) {
  sockaddr_in a{};
  a.sin_family = AF_INET;
  a.sin_port = htons(port);
  a.sin_addr.s_addr = ip.empty() ? htonl(INADDR_ANY) : htonl(parse_ip(ip));
  if (bind(fd, (sockaddr*)&a, sizeof a) < 0) {
    int e = errno;
    fprintf(stderr, "oec: bind %s:%u: %s\n", ip.empty() ? "0.0.0.0" : ip.c_str(), port, strerror(e));
    errno = e;
    return false;
  }
  return true;
}

bool OeSession::open(const Common& c) {
  peer_ip_ = parse_ip(c.host);
  peer_port_ = c.port;
  if (!peer_ip_) {
    fprintf(stderr, "oec: bad --host %s (IPv4 address or localhost)\n", c.host.c_str());
    return false;
  }
  fd_ = socket(AF_INET, SOCK_DGRAM, 0);
  if (fd_ < 0) return false;
  set_sock_buf(fd_, 4 << 20, true, "oe");
  enable_drop_count(fd_);
  spin_ = c.spin;
  rx_buf_.assign(size_t(kBatch) * kRxBytes, 0);
  // Fixed source port = session key at the exchange. No SO_REUSEADDR: on Linux it would let a
  // second oec bind the same UDP port silently and steal half of the responses.
  if ((!c.bind_ip.empty() || c.src_port > 0) && !bind_local(fd_, c.bind_ip, uint16_t(c.src_port > 0 ? c.src_port : 0))) {
    if (errno == EADDRINUSE)
      fprintf(stderr, "oec: source port %d is in use: another oec for this user is running; use --src-port\n",
              c.src_port);
    return false;
  }
  sockaddr_in a{};
  a.sin_family = AF_INET;
  a.sin_port = htons(peer_port_);
  a.sin_addr.s_addr = htonl(peer_ip_);
  if (connect(fd_, (sockaddr*)&a, sizeof a) < 0) {
    fprintf(stderr, "oec: connect %s:%u: %s\n", c.host.c_str(), c.port, strerror(errno));
    return false;
  }
  // count = 0 heartbeat: creates the session before the first order (no response).
  return send(nullptr, 0);
}

bool OeSession::send(const tp::Msg* msgs, int n) {
  uint8_t buf[tp::kHdrBytes + tp::kMaxMsgsPerDgram * tp::kMsgBytes];
  tp::Header h{};
  h.magic = tp::kMagicOE;
  h.count = uint8_t(n);
  h.version = tp::kVersion;
  h.seq = ++tx_seq_;
  h.epoch = 0;
  h.flags = 0;
  uint64_t t = now_ns();
  tp::set_ts48(h, t);
  memcpy(buf, &h, sizeof h);
  if (n) memcpy(buf + sizeof h, msgs, size_t(n) * 32);
  g_log.hdr(true, t, peer_ip_, peer_port_, h);
  for (int i = 0; i < n; i++) {
    g_log.msg(tp::kLogOeOut, t, peer_ip_, peer_port_, msgs[i]);
    if (msgs[i].type == tp::kEnter || msgs[i].type == tp::kCancel) pending_[msgs[i].enter.token] = t;
  }
  if (pending_.size() > 100000) pending_.clear();  // requests that never got an answer
  ssize_t r = ::send(fd_, buf, sizeof h + size_t(n) * 32, 0);
  if (r < 0) {
    fprintf(stderr, "oec: send: %s\n", strerror(errno));
    g_log.event(tp::kLogError, kErrSocket, uint32_t(errno), 0, 0);
    return false;
  }
  if (n) tx_dgrams++;
  else tx_heartbeats++;
  return true;
}

int OeSession::read_batch(uint32_t* lens, uint32_t* drops) {
  mmsghdr mh[kBatch];
  iovec iov[kBatch];
  char ctl[kBatch][CMSG_SPACE(sizeof(uint32_t))];
  for (int i = 0; i < kBatch; i++) {
    iov[i] = {rx_buf_.data() + size_t(i) * kRxBytes, kRxBytes};
    mh[i].msg_hdr = msghdr{};
    mh[i].msg_hdr.msg_iov = &iov[i];
    mh[i].msg_hdr.msg_iovlen = 1;
    mh[i].msg_hdr.msg_control = ctl[i];
    mh[i].msg_hdr.msg_controllen = sizeof ctl[i];
  }
  int n = recvmmsg(fd_, mh, kBatch, MSG_DONTWAIT, nullptr);
  uint32_t d = sock_drops;
  for (int i = 0; i < n; i++) {
    lens[i] = mh[i].msg_len;
    for (cmsghdr* cm = CMSG_FIRSTHDR(&mh[i].msg_hdr); cm; cm = CMSG_NXTHDR(&mh[i].msg_hdr, cm))
      if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SO_RXQ_OVFL) memcpy(&d, CMSG_DATA(cm), sizeof d);
    drops[i] = d;  // the kernel's running count, as of this datagram (unchanged if not reported)
  }
  return n;
}

int OeSession::recv(std::vector<tp::Msg>& out, int64_t timeout_ns) {
  if (timeout_ns < 0) timeout_ns = 0;
  batch_n_ = 0;
  uint32_t lens[kBatch], drops[kBatch];
  int n;
  if (timeout_ns == 0) {
    n = read_batch(lens, drops);  // whatever is queued, no wait
  } else if (spin_) {             // --spin: no sleep, no wake-up latency; burns this thread's CPU
    const uint64_t dl = mono_ns() + uint64_t(timeout_ns);
    while ((n = read_batch(lens, drops)) < 0 && errno == EAGAIN && !g_stop && mono_ns() < dl) {
    }
  } else {
    timespec ts{time_t(timeout_ns / 1000000000), long(timeout_ns % 1000000000)};
    pollfd p{fd_, POLLIN, 0};
    int pr = ppoll(&p, 1, &ts, nullptr);
    if (pr < 0 && errno != EINTR) return -1;
    if (pr > 0) n = read_batch(lens, drops);
    else n = -1, errno = EAGAIN;  // timeout or signal
  }
  const uint64_t t = now_ns();  // one receive time for the batch: when oec read it
  if (n < 0) {
    if (errno == EINTR || errno == EAGAIN) return 0;
    // ECONNREFUSED: nothing listens at the exchange port (localhost exsim not running).
    fprintf(stderr, "oec: recv: %s\n", strerror(errno));
    g_log.event(tp::kLogError, kErrSocket, uint32_t(errno), 1, 0);
    return -1;
  }
  batch_n_ = n;
  int msgs = 0;
  for (int i = 0; i < n; i++) {
    if (drops[i] != sock_drops) {  // responses lost in the kernel before we could read them
      g_log.event(tp::kLogError, kErrSockDrop, drops[i] - sock_drops, 0, drops[i]);
      fprintf(stderr, "oec: receive socket dropped %u datagrams (buffer full; total %u)\n", drops[i] - sock_drops,
              drops[i]);
      sock_drops = drops[i];
    }
    msgs += process(rx_buf_.data() + size_t(i) * kRxBytes, ssize_t(lens[i]), t, out);
  }
  return msgs;
}

// One response datagram: checks, seq tracking, logging; appends its messages to out.
int OeSession::process(const uint8_t* buf, ssize_t r, uint64_t t, std::vector<tp::Msg>& out) {
  tp::Header h;
  if (r < tp::kHdrBytes) {
    rx_bad++;
    g_log.event(tp::kLogError, kErrMalformed, uint32_t(r), 0, 0);
    return 0;
  }
  memcpy(&h, buf, sizeof h);
  g_log.hdr(false, t, peer_ip_, peer_port_, h);
  if (h.magic != tp::kMagicOE || h.version != tp::kVersion || h.count > tp::kMaxMsgsPerDgram ||
      r != tp::kHdrBytes + h.count * tp::kMsgBytes) {
    rx_bad++;
    uint32_t w[2] = {h.magic, h.version};
    g_log.event(tp::kLogError, kErrMalformed, uint32_t(r), h.count, 0, w, 2);
    if (!g_stop) fprintf(stderr, "oec: malformed OE datagram (%zd bytes, magic %04x, ver %u, count %u)\n",
                         r, h.magic, h.version, h.count);
    return 0;
  }
  rx_dgrams++;
  // Per-session response numbering: seq = number of the first message; restarts at 1 per epoch.
  // The first datagram of a run only syncs (the session may have existed before this process).
  // Behind the expected seq by 1..1024 (same epoch) = duplicate or replay: dropped (logged, not
  // applied). Further behind = the exchange restarted its numbering: logged, resynced, processed.
  // Ahead = gap: logged, then processed. Compared modulo 2^32. A datagram starting at seq 1 that is
  // behind is a restart (fresh numbering) unless its header ts48 equals that of the last seq-1
  // datagram of this session: then it is a duplicate of that datagram.
  constexpr uint32_t kDupWindow = 1024;
  int32_t ahead = int32_t(h.seq - rx_next_);
  uint64_t ts48 = tp::get_ts48(h);
  if (h.epoch != rx_epoch_) have_seq1_ = false;
  bool seq1_dup = h.seq == 1 && have_seq1_ && ts48 == seq1_ts48_;
  if (rx_next_ && h.epoch == rx_epoch_ && ahead < 0 && (h.seq != 1 || seq1_dup) &&
      (seq1_dup || uint32_t(-int64_t(ahead)) <= kDupWindow)) {
    rx_dups++;
    uint32_t w[4];
    memcpy(w, &h, sizeof h);
    g_log.event(tp::kLogError, kErrOeDup, rx_next_, h.count, h.seq, w, 4);
    if (!g_stop) fprintf(stderr, "oec: duplicate OE response datagram dropped: seq %u count %u, expected %u\n", h.seq,
                         h.count, rx_next_);
    return 0;
  }
  if (rx_next_ && h.epoch == rx_epoch_ && ahead < 0) {
    rx_restarts++;
    uint32_t w[4];
    memcpy(w, &h, sizeof h);
    g_log.event(tp::kLogError, kErrOeRestart, rx_next_, h.count, h.seq, w, 4);
    fprintf(stderr, "oec: OE response seq restart: expected %u, got %u (%s): resynced\n", rx_next_, h.seq,
            h.seq == 1 ? "numbering restarted at 1" : "more than 1024 behind");
  } else if (rx_next_ && h.epoch == rx_epoch_ && ahead > 0) {
    uint32_t w[3] = {rx_next_, h.seq, h.epoch};
    rx_gaps++, rx_lost += uint32_t(ahead);
    g_log.event(tp::kLogError, kErrOeGap, rx_next_, 0, uint32_t(ahead), w, 3);
    fprintf(stderr, "oec: OE response seq gap: expected %u, got %u (%u lost)\n", rx_next_, h.seq, uint32_t(ahead));
  } else if (rx_next_ && h.epoch != rx_epoch_ && !g_stop) {
    fprintf(stderr, "oec: exchange epoch %u -> %u (CLEAR): session restarted\n", rx_epoch_, h.epoch);
  }
  rx_epoch_ = h.epoch;
  rx_next_ = h.seq + h.count;
  if (h.seq == 1) have_seq1_ = true, seq1_ts48_ = ts48;
  for (int i = 0; i < h.count; i++) {
    tp::Msg m;
    memcpy(m.raw, buf + tp::kHdrBytes + i * 32, 32);
    // aux = ns from sending the request to its first response ('A'/'J' for 'O', 'C'/'J' for 'X';
    // all of them echo the request's token at offset 8). The client clock is ns, not cycles.
    uint32_t aux = 0;
    if (m.type == tp::kAccepted || m.type == tp::kRejected || m.type == tp::kCanceled) {
      auto it = pending_.find(m.accepted.token);
      if (it != pending_.end()) {
        aux = uint32_t(std::min<uint64_t>(t - it->second, 0xffffffffull));
        pending_.erase(it);
      }
    }
    g_log.msg(tp::kLogOeIn, t, peer_ip_, peer_port_, m, aux);
    out.push_back(m);
  }
  return h.count;
}

int set_sock_buf(int fd, int bytes, bool snd, const char* who) {
  if (snd) setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bytes, sizeof bytes);
  setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bytes, sizeof bytes);
  int v = 0;
  socklen_t l = sizeof v;
  getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &v, &l);  // Linux reports twice the size granted (bookkeeping)
  if (v < 2 * bytes)
    fprintf(stderr, "oec %s: receive buffer %d KB, asked for %d KB: capped by net.core.rmem_max "
                    "(README \"Performance\")\n", who, v / 2 / 1024, bytes / 1024);
  return v;
}

bool pin_this_thread(int cpu) {
  cpu_set_t m;
  CPU_ZERO(&m);
  CPU_SET(cpu, &m);
  int e = pthread_setaffinity_np(pthread_self(), sizeof m, &m);
  if (e) fprintf(stderr, "oec: --cpu %d: %s\n", cpu, strerror(e));
  return e == 0;
}
void avoid_cpu(std::thread* t, int cpu) {
  cpu_set_t m;
  if (sched_getaffinity(0, sizeof m, &m) != 0) return;  // the calling thread's mask (call before pinning it)
  CPU_CLR(cpu, &m);
  if (CPU_COUNT(&m) > 0) pthread_setaffinity_np(t ? t->native_handle() : pthread_self(), sizeof m, &m);
}

uint32_t socket_drops_total(int fd, uint32_t known) {
  uint32_t mi[SK_MEMINFO_VARS] = {};
  socklen_t l = sizeof mi;
  if (getsockopt(fd, SOL_SOCKET, SO_MEMINFO, mi, &l) != 0 || l <= SK_MEMINFO_DROPS * sizeof(uint32_t)) return known;
  return std::max(known, mi[SK_MEMINFO_DROPS]);
}

void OeSession::sync_drops() {
  uint32_t total = socket_drops_total(fd_, sock_drops);
  if (total == sock_drops) return;
  g_log.event(tp::kLogError, kErrSockDrop, total - sock_drops, 0, total);
  fprintf(stderr, "oec: receive socket dropped %u datagrams (buffer full; total %u)\n", total - sock_drops, total);
  sock_drops = total;
}

void enable_drop_count(int fd) {
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_RXQ_OVFL, &one, sizeof one);
}
int open_md_socket(const Common& c) {
  int fd = socket(AF_INET, SOCK_DGRAM, 0);
  if (fd < 0) return -1;
  // No SO_REUSEADDR: a second listener on the MD port would bind silently and the unicast
  // datagrams would go to only one of them.
  set_sock_buf(fd, 8 << 20, false, "md");
  enable_drop_count(fd);
  if (!bind_local(fd, c.bind_ip, c.md_port)) {
    if (errno == EADDRINUSE)
      fprintf(stderr, "oec md: port %u is in use: another market data listener is running\n", c.md_port);
    ::close(fd);
    return -1;
  }
  return fd;
}

// ---- messages ----------------------------------------------------------------------------------
tp::Msg make_enter(uint8_t side, uint8_t tif, uint16_t sym, uint16_t user, uint32_t token,
                   uint32_t price, uint32_t qty) {
  tp::Msg m{};
  m.enter.type = tp::kEnter;
  m.enter.side = side;
  m.enter.tif = tif;
  m.enter.symbol = sym;
  m.enter.user = user;
  m.enter.token = token;
  m.enter.price = price;
  m.enter.qty = qty;
  return m;
}
tp::Msg make_cancel(uint16_t sym, uint16_t user, uint32_t token, uint32_t ref) {
  tp::Msg m{};
  m.cancel.type = tp::kCancel;
  m.cancel.symbol = sym;
  m.cancel.user = user;
  m.cancel.token = token;
  m.cancel.order_ref = ref;
  return m;
}

static char pc(uint8_t c) { return c >= 32 && c < 127 ? char(c) : '?'; }
static const char* tif_s(uint8_t t) { return t == tp::kDay ? "DAY" : t == tp::kIoc ? "IOC" : "tif?"; }

std::string reason_str(uint8_t type, uint8_t r) {
  if (type == tp::kCanceled) {
    switch (r) {
      case tp::kCxlUser: return "U user-cancel";
      case tp::kCxlIoc: return "I ioc-remainder";
      case tp::kCxlKilled: return "K killed";
    }
  } else {
    switch (r) {
      case tp::kRejSymbol: return "S bad-symbol";
      case tp::kRejPrice: return "P price-band";
      case tp::kRejQty: return "Q qty-0-or-too-big";
      case tp::kRejSideTif: return "D side/tif";
      case tp::kRejFull: return "F book-full";
      case tp::kRejUnknownRef: return "R unknown-ref";
      case tp::kRejNotOwner: return "W not-owner";
      case tp::kRejHalted: return "H halted";
      case tp::kRejType: return "T bad-type";
    }
  }
  char b[16];
  snprintf(b, sizeof b, "%c ?", pc(r));
  return b;
}

static std::string hex32(const tp::Msg& m) {
  std::string s;
  char b[4];
  for (int i = 0; i < 32; i++) {
    snprintf(b, sizeof b, "%02x", m.raw[i]);
    s += b;
    if (i % 4 == 3 && i != 31) s += ' ';
  }
  return s;
}

std::string fmt_msg(Dir d, const tp::Msg& m) {
  char b[256];
  if (d == Dir::Request) {
    if (m.type == tp::kEnter) {
      auto& e = m.enter;
      snprintf(b, sizeof b, "O enter   sym %u %c %s %u@%s user %u tok %u", e.symbol, pc(e.side),
               tif_s(e.tif), e.qty, px_str(e.price).c_str(), e.user, e.token);
    } else if (m.type == tp::kCancel) {
      auto& x = m.cancel;
      snprintf(b, sizeof b, "X cancel  sym %u ref %u user %u tok %u", x.symbol, x.order_ref, x.user, x.token);
    } else {
      snprintf(b, sizeof b, "%c ?req    %s", pc(m.type), hex32(m).c_str());
    }
  } else if (d == Dir::Response) {
    switch (m.type) {
      case tp::kAccepted: {
        auto& a = m.accepted;
        snprintf(b, sizeof b, "A accept  sym %u %c %s %u@%s user %u tok %u ref %u ts %llu", a.symbol,
                 pc(a.side), tif_s(a.tif), a.qty, px_str(a.price).c_str(), a.user, a.token, a.order_ref,
                 (unsigned long long)a.ts);
        break;
      }
      case tp::kExecuted: {
        auto& e = m.executed;
        snprintf(b, sizeof b, "E exec    sym %u %c %u@%s %s user %u tok %u ref %u match %u leaves %u",
                 e.symbol, pc(e.side), e.qty, px_str(e.price).c_str(),
                 e.liquidity == tp::kLiqAdded ? "added" : e.liquidity == tp::kLiqRemoved ? "removed" : "liq?",
                 e.user, e.token, e.order_ref, e.match_id, e.leaves);
        break;
      }
      case tp::kCanceled: {
        auto& c = m.canceled;
        snprintf(b, sizeof b, "C cancel  sym %u qty %u reason %s user %u tok %u ref %u ts %llu", c.symbol,
                 c.qty, reason_str(tp::kCanceled, c.reason).c_str(), c.user, c.token, c.order_ref,
                 (unsigned long long)c.ts);
        break;
      }
      case tp::kRejected: {
        auto& j = m.rejected;
        snprintf(b, sizeof b, "J reject  sym %u of '%c' reason %s user %u tok %u ts %llu", j.symbol,
                 pc(j.rej_type), reason_str(tp::kRejected, j.reason).c_str(), j.user, j.token,
                 (unsigned long long)j.ts);
        break;
      }
      default:
        snprintf(b, sizeof b, "%c ?resp   %s", pc(m.type), hex32(m).c_str());
    }
  } else {
    switch (m.type) {
      case tp::kMdAdd: {
        auto& a = m.md_add;
        snprintf(b, sizeof b, "A add     sym %u %c %u@%s ref %u ts %llu", a.symbol, pc(a.side), a.qty, px_str(a.price).c_str(),
                 a.order_ref, (unsigned long long)a.ts);
        break;
      }
      case tp::kMdExec: {
        auto& e = m.md_exec;
        snprintf(b, sizeof b, "E exec    sym %u %c %u@%s ref %u match %u ts %llu", e.symbol, pc(e.side), e.qty,
                 px_str(e.price).c_str(), e.order_ref, e.match_id, (unsigned long long)e.ts);
        break;
      }
      case tp::kMdCancel: {
        auto& x = m.md_cancel;
        snprintf(b, sizeof b, "X reduce  sym %u %c ref %u canceled %u remaining %u ts %llu", x.symbol,
                 pc(x.side), x.order_ref, x.canceled, x.remaining, (unsigned long long)x.ts);
        break;
      }
      case tp::kMdTop: {
        auto& q = m.md_top;
        char bid[40] = "--", ask[40] = "--";
        if (q.flags & tp::kTopBidValid) snprintf(bid, sizeof bid, "%u@%s", q.bid_qty, px_str(q.bid_px).c_str());
        if (q.flags & tp::kTopAskValid) snprintf(ask, sizeof ask, "%u@%s", q.ask_qty, px_str(q.ask_px).c_str());
        snprintf(b, sizeof b, "Q top     sym %u bid %s ask %s ts %llu", q.symbol, bid, ask,
                 (unsigned long long)q.ts);
        break;
      }
      default:
        snprintf(b, sizeof b, "%c ?md     %s", pc(m.type), hex32(m).c_str());
    }
  }
  return b;
}

std::string fmt_hdr(const tp::Header& h) {
  char b[128];
  const char* mg = h.magic == tp::kMagicOE ? "OE" : h.magic == tp::kMagicMD ? "MD" : "??";
  snprintf(b, sizeof b, "hdr %s(%04x) v%u count %u seq %u epoch %u flags %u%s ts48 %llu", mg, h.magic, h.version,
           h.count, h.seq, h.epoch, h.flags, h.flags & tp::kFlagSnapshot ? "(snapshot)" : "",
           (unsigned long long)tp::get_ts48(h));
  return b;
}

static const char* comp_s(uint8_t c) {
  return c == tp::kCompExchange ? "EX" : c == tp::kCompTrader ? "TR" : c == tp::kCompClient ? "CL" : "??";
}

std::string fmt_log(const tp::LogRecord& r) {
  char b[512];
  char pre[160];
  snprintf(pre, sizeof pre, "%llu %s #%-7u p%u d%-5u ", (unsigned long long)r.ts, comp_s(r.component), r.log_seq,
           r.port, r.dgram_id);
  std::string s = pre;
  tp::Msg m;
  memcpy(m.raw, r.msg, 32);
  // Which message set: OE requests flow client/trader -> exchange.
  bool is_exch = r.component == tp::kCompExchange;
  auto peer = [&]() {
    char p[48];
    snprintf(p, sizeof p, " [%s:%u]", ip_str(r.peer_ip).c_str(), r.peer_port);
    return std::string(p);
  };
  switch (r.kind) {
    case tp::kLogOeIn:
      s += "OE-in   " + fmt_msg(is_exch ? Dir::Request : Dir::Response, m) + peer();
      if (r.aux) s += r.component == tp::kCompClient ? " lat " + std::to_string(r.aux) + " ns"
                                                     : " lat " + std::to_string(r.aux) + " cyc";
      break;
    case tp::kLogOeOut:
      s += "OE-out  " + fmt_msg(is_exch ? Dir::Response : Dir::Request, m) + peer();
      if (r.aux) s += " lat " + std::to_string(r.aux) + (r.component == tp::kCompClient ? " ns" : " cyc");
      break;
    case tp::kLogMdOut:
      s += "MD-out  " + fmt_msg(Dir::Md, m) + peer();
      break;
    case tp::kLogMdIn:
      s += "MD-in   " + fmt_msg(Dir::Md, m) + peer();
      break;
    case tp::kLogHdr: {
      tp::Header h;
      memcpy(&h, r.msg, sizeof h);
      const char* dir = r.component == tp::kCompClient ? (r.code == kHdrOut ? "out" : r.code == kHdrIn ? "in " : "?  ")
                                                        : "   ";
      snprintf(b, sizeof b, "HDR-%s %s code %u", dir, fmt_hdr(h).c_str(), r.code);
      s += b + peer();
      break;
    }
    default: {
      const char* k = r.kind == tp::kLogDecision ? "DECIDE" : r.kind == tp::kLogState ? "STATE "
                    : r.kind == tp::kLogError ? "ERROR " : r.kind == tp::kLogStats ? "STATS " : "KIND? ";
      const char* name = "";
      if (r.kind == tp::kLogState && r.code == 0x0100) {  // PCIe register write (FPGA components)
        snprintf(b, sizeof b, "STATE  reg write 0x%03X = 0x%X", r.peer_ip, r.aux);
        s += b;
        break;
      }
      if (r.component == tp::kCompClient) {
        if (r.kind == tp::kLogDecision)
          name = r.code == kEvMidMove ? "mid-move" : r.code == kEvEnter ? "enter" : r.code == kEvCancelOff ? "cancel-off-ladder"
               : r.code == kEvReplace ? "replace" : r.code == kEvCleanup ? "cleanup" : r.code == kEvReplay ? "replay"
               : r.code == kEvLateAck ? "late-ack-cancel" : "";
        else if (r.kind == tp::kLogState) name = r.code == kStStart ? "start" : r.code == kStStop ? "stop" : "";
        else if (r.kind == tp::kLogError)
          name = r.code == kErrTimeout ? "timeout" : r.code == kErrSocket ? "socket" : r.code == kErrMdGap ? "md-gap"
               : r.code == kErrMalformed ? "malformed" : r.code == kErrMdReset ? "md-seq-reset"
               : r.code == kErrBookCheck ? "book-check" : r.code == kErrUnmatched ? "unmatched-response"
               : r.code == kErrOeGap ? "oe-seq-gap" : r.code == kErrCancelRej ? "cancel-rejected"
               : r.code == kErrCleanup ? "cleanup-incomplete" : r.code == kErrNotMd ? "not-md"
               : r.code == kErrSockDrop ? "socket-drop" : r.code == kErrOeDup ? "oe-duplicate-dropped"
               : r.code == kErrOeRestart ? "oe-seq-restart" : "";
        else if (r.kind == tp::kLogStats) name = r.code == kStatFlow ? "flow" : r.code == kStatMd ? "md" : "";
      }
      uint32_t w[8];
      memcpy(w, r.msg, 32);
      snprintf(b, sizeof b, "%s code %u %s w20 %u w24 %u aux %u words %u %u %u %u %u %u %u %u", k, r.code, name,
               r.peer_ip, r.peer_port, r.aux, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
      s += b;
    }
  }
  return s;
}

// ---- helpers -----------------------------------------------------------------------------------
bool parse_u64(const std::string& s, uint64_t& v) {
  // Base 10 (a leading zero is NOT octal: "010" = 10); "0x.." is accepted explicitly as hex.
  if (s.empty() || s[0] == '-' || s[0] == '+' || s[0] == ' ') return false;
  bool hex = s.size() > 2 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X');
  const char* p = s.c_str() + (hex ? 2 : 0);
  if (!*p || !isxdigit((unsigned char)*p)) return false;
  char* e;
  errno = 0;
  unsigned long long x = strtoull(p, &e, hex ? 16 : 10);
  if (*e || errno) return false;
  v = x;
  return true;
}
bool parse_u32(const std::string& s, uint32_t& v) {
  uint64_t x;
  if (!parse_u64(s, x) || x > 0xffffffffull) return false;
  v = uint32_t(x);
  return true;
}
double g_tick = 0.01;
static int g_tick_dec = 2;  // decimals shown for g_tick

bool set_tick(const std::string& s) {
  char* e;
  double v = strtod(s.c_str(), &e);
  if (*e || !(v > 0) || v > 1e6) return false;
  g_tick = v;
  size_t dot = s.find('.');
  g_tick_dec = dot == std::string::npos ? 0 : int(s.size() - dot - 1);
  return true;
}
bool parse_price(const std::string& s, uint32_t& t) {
  if (s.find('.') == std::string::npos) return parse_u32(s, t);
  char* e;
  double v = strtod(s.c_str(), &e);
  if (*e || s.empty() || v < 0) return false;
  double ticks = v / g_tick, r = std::floor(ticks + 0.5);
  if (std::fabs(ticks - r) > 1e-6 * std::max(1.0, r) || r > 4294967295.0) return false;  // not a tick multiple
  t = uint32_t(r);
  return true;
}
std::string px_str(uint32_t ticks) {
  char b[48];
  snprintf(b, sizeof b, "%u(%.*f)", ticks, g_tick_dec, ticks * g_tick);
  return b;
}
bool parse_qty_px(const std::string& s, uint32_t& q, uint32_t& p) {
  size_t at = s.find('@');
  if (at == std::string::npos) return false;
  return parse_u32(s.substr(0, at), q) && parse_price(s.substr(at + 1), p);
}
bool parse_side(const std::string& s, uint8_t& side) {
  if (s == "B" || s == "b" || s == "buy" || s == "BUY") side = tp::kBuy;
  else if (s == "S" || s == "s" || s == "sell" || s == "SELL") side = tp::kSell;
  else return false;
  return true;
}
bool parse_tif(const std::string& s, uint8_t& tif) {
  if (s.empty() || s == "0" || s == "DAY" || s == "day") tif = tp::kDay;
  else if (s == "1" || s == "IOC" || s == "ioc") tif = tp::kIoc;
  else return false;
  return true;
}
std::vector<std::string> split(const std::string& s, char sep) {
  std::vector<std::string> v;
  std::string cur;
  for (char c : s) {
    if (c == sep) {
      v.push_back(cur);
      cur.clear();
    } else if (c != '\r' && c != '\n') {
      cur += c;
    }
  }
  v.push_back(cur);
  for (auto& x : v) {  // trim
    size_t a = x.find_first_not_of(" \t"), e = x.find_last_not_of(" \t");
    x = a == std::string::npos ? "" : x.substr(a, e - a + 1);
  }
  return v;
}
static uint32_t g_tok = 0;
static bool g_tok_set = false;
void set_token_base(uint32_t base) {
  g_tok = base;
  g_tok_set = true;
}
uint32_t next_token() {
  // Default: per-run counter seeded from the clock (milliseconds x 4096, mod 2^32): runs started
  // >= 1 ms apart with < 4096 orders each get disjoint tokens (the pattern repeats every ~17.9 min).
  if (!g_tok_set) set_token_base(uint32_t((now_ns() / 1000000ull) << 12));
  return ++g_tok ? g_tok : ++g_tok;
}

// ---- options -----------------------------------------------------------------------------------
bool Opts::flag(const char* n) {
  for (size_t i = 0; i < a.size(); i++)
    if (a[i] == n) {
      a.erase(a.begin() + i);
      return true;
    }
  return false;
}
bool Opts::str(const char* n, std::string& v) {
  std::string pfx = std::string(n) + "=";
  for (size_t i = 0; i < a.size(); i++) {
    if (a[i] == n) {
      if (i + 1 >= a.size()) {
        fprintf(stderr, "oec: %s needs a value\n", n);
        exit(2);
      }
      v = a[i + 1];
      a.erase(a.begin() + i, a.begin() + i + 2);
      return true;
    }
    if (a[i].compare(0, pfx.size(), pfx) == 0) {
      v = a[i].substr(pfx.size());
      a.erase(a.begin() + i);
      return true;
    }
  }
  return false;
}
static void die_opt(const char* n, const std::string& v) {
  fprintf(stderr, "oec: bad value for %s: '%s'\n", n, v.c_str());
  exit(2);
}
bool Opts::u32(const char* n, uint32_t& v) {
  std::string s;
  if (!str(n, s)) return false;
  if (!parse_u32(s, v)) die_opt(n, s);
  return true;
}
bool Opts::i64(const char* n, int64_t& v) {
  std::string s;
  if (!str(n, s)) return false;
  char* e;
  errno = 0;
  v = strtoll(s.c_str(), &e, 10);
  if (*e || s.empty() || errno) die_opt(n, s);
  return true;
}
bool Opts::dbl(const char* n, double& v) {
  std::string s;
  if (!str(n, s)) return false;
  char* e;
  v = strtod(s.c_str(), &e);
  if (*e || s.empty()) die_opt(n, s);
  return true;
}
bool Opts::bad_left(const char* cmd) {
  for (auto& x : a)
    if (x.size() > 2 && x[0] == '-' && x[1] == '-') {
      fprintf(stderr, "oec %s: unknown option %s\n", cmd, x.c_str());
      return true;
    }
  return false;
}

// ---- tracker -----------------------------------------------------------------------------------
// Responses are matched by token first; 'C'/'E' also by order ref (a 'C' answering an 'X' may carry
// the cancel's token or the order's token; the spec only says "echoed").
uint32_t Tracker::apply(const tp::Msg& m, uint64_t now) {
  auto by_ref = [&](uint32_t ref) -> uint32_t {
    auto it = ref2tok.find(ref);
    return it == ref2tok.end() || !orders.count(it->second) ? 0 : it->second;
  };
  switch (m.type) {
    case tp::kAccepted: {
      n_a++;
      auto it = orders.find(m.accepted.token);
      if (it == orders.end()) break;
      it->second.acked = true;
      it->second.ref = m.accepted.order_ref;
      it->second.ack_ns = now;
      ref2tok[m.accepted.order_ref] = it->first;
      return it->first;
    }
    case tp::kExecuted: {
      n_e++;
      fill_qty += m.executed.qty;
      uint32_t tok = orders.count(m.executed.token) ? m.executed.token : by_ref(m.executed.order_ref);
      if (!tok) break;
      auto& o = orders[tok];
      o.filled += m.executed.qty;
      o.leaves = m.executed.leaves;
      if (o.leaves == 0) o.done = true;
      return tok;
    }
    case tp::kCanceled: {
      n_c++;
      uint32_t tok = by_ref(m.canceled.order_ref);
      if (!tok && orders.count(m.canceled.token)) tok = m.canceled.token;
      cancels.erase(m.canceled.token);
      if (!tok) break;
      orders[tok].done = true;
      orders[tok].leaves = 0;
      return tok;
    }
    case tp::kRejected: {
      n_j++;
      auto it = orders.find(m.rejected.token);
      if (it != orders.end()) {
        it->second.done = true;
        return it->first;
      }
      auto c = cancels.find(m.rejected.token);
      if (c != cancels.end()) {
        uint32_t tok = by_ref(c->second);
        cancels.erase(c);
        if (tok) {
          auto& o = orders[tok];
          o.cancel_sent = false;
          // 'R' with our own symbol: the ref is not live, the order is gone (filled/canceled/CLEAR).
          // Anything else ('S', 'W', 'R' for another symbol): the order may still rest -> keep it.
          if (m.rejected.reason == tp::kRejUnknownRef && m.rejected.symbol == o.sym) {
            o.done = true;
            o.leaves = 0;
          } else {
            o.cancel_rejects++;
            uint32_t w[3] = {m.rejected.reason, m.rejected.symbol, o.ref};
            g_log.event(tp::kLogError, kErrCancelRej, tok, o.sym, o.cancel_rejects, w, 3);
          }
        }
        return tok ? tok : m.rejected.token;
      }
      break;
    }
  }
  unmatched++;
  return 0;
}
bool Tracker::all_done() const {
  for (auto& kv : orders)
    if (!kv.second.done) return false;
  return cancels.empty();
}
void Tracker::prune_done() {
  for (auto it = orders.begin(); it != orders.end();) {
    if (it->second.done) {
      if (it->second.acked) ref2tok.erase(it->second.ref);
      it = orders.erase(it);
    } else {
      ++it;
    }
  }
}
size_t Tracker::open_count() const {
  size_t n = 0;
  for (auto& kv : orders) n += !kv.second.done;
  return n;
}

}  // namespace oec
