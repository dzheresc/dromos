// oec.h - shared declarations for the order_client tool (oec).
#pragma once
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <string>
#include <thread>
#include <vector>
#include <map>
#include <netinet/in.h>
#include <sys/types.h>
#include "../include/trading_proto.h"

namespace oec {

// ---- clock ----------------------------------------------------------------------------------
// Client protocol clock: CLOCK_REALTIME ns (header ts and log ts). See README "Clock".
uint64_t now_ns();
uint64_t mono_ns();  // CLOCK_MONOTONIC, for scheduling only

// ---- options common to all commands -----------------------------------------------------------
struct Common {
  std::string host;              // sending commands: --host IP | --host default | $OEC_HOST (no silent default)
  uint16_t port = tp::kPortOE;
  uint16_t md_port = tp::kPortMD;
  int src_port = -1;             // OE source port; -1 = kClientSrcPortBase + user (session key)
  std::string bind_ip;           // local address (empty = any)
  uint16_t user = 1;
  std::string log_path;          // empty = default oec-<date>.log
  bool no_log = false;
  int wait_ms = 200;             // linger after the last expected response
  int timeout_ms = 1000;         // no first response within this -> timeout
  bool quiet = false;
  int cpu = -1;                  // --cpu N: pin the socket thread to CPU N (README "Performance")
  bool spin = false;             // --spin: busy-poll the socket instead of sleeping in poll
};

// ---- log file (protocol.md "Logging", component 3) -------------------------------------------
// Event codes of the client (README "Log event codes").
enum : uint16_t {
  kHdrIn = 1, kHdrOut = 2,                          // kind 0x05
  kEvMidMove = 1, kEvEnter = 2, kEvCancelOff = 3,   // kind 0x10 (flow schedule)
  kEvReplace = 4, kEvCleanup = 5, kEvReplay = 6, kEvLateAck = 7,
  kStStart = 1, kStStop = 2,                        // kind 0x20
  kErrTimeout = 1, kErrSocket = 2, kErrMdGap = 3,   // kind 0x30
  kErrMalformed = 4, kErrMdReset = 5, kErrBookCheck = 6, kErrUnmatched = 7, kErrOeGap = 8,
  kErrCancelRej = 9, kErrCleanup = 10, kErrNotMd = 11, kErrSockDrop = 12, kErrOeDup = 13, kErrOeRestart = 14,
  kStatFlow = 1, kStatMd = 2,                       // kind 0x40
};

// Records are built and numbered by the one thread that logs. Async (flow, md, batch): they are
// queued in a ring that a writer thread copies to the file, so a write() that blocks (page cache,
// journal commit) never stalls the socket loop; the ring never drops: when it is full, the logging
// thread waits for the writer. Sync (the one-shot commands): written directly, no thread, no ring.
class Log {
 public:
  bool open(const std::string& path, bool async);
  bool close();                  // drains the ring, closes the file (also at exit); false: records lost
  void avoid_cpu(int cpu);       // keep the writer thread off the socket thread's CPU
  bool enabled() const { return fd_ >= 0; }
  // message copy (kinds 0x01..0x04)
  // A header record starts a datagram: it takes a new datagram id that the following msg()
  // records of the same datagram carry (protocol.md "Log record", offset 14).
  void hdr(bool out, uint64_t ts, uint32_t ip, uint16_t port, const tp::Header& h);
  void msg(uint8_t kind, uint64_t ts, uint32_t ip, uint16_t port, const tp::Msg& m, uint32_t aux = 0);
  // event record: up to 8 words in msg[], plus the three event words; ts = now_ns()
  void event(uint8_t kind, uint16_t code, uint32_t w20 = 0, uint16_t w24 = 0, uint32_t aux = 0,
             const uint32_t* words = nullptr, int nwords = 0);
  // the same with a given ts: an event about a datagram carries that datagram's receive time
  void event_at(uint64_t ts, uint8_t kind, uint16_t code, uint32_t w20 = 0, uint16_t w24 = 0, uint32_t aux = 0,
                const uint32_t* words = nullptr, int nwords = 0);
  const std::string& path() const { return path_; }
  uint32_t records() const { return seq_; }
 private:
  int fd_ = -1;                                // the log file (write(2): no stdio buffer, exact loss count)
  std::string path_;
  uint32_t seq_ = 0;
  uint16_t dgram_ = 0;
  uint64_t lost_ = 0;                          // records write(2) failed to write (writer thread, or the
                                               // logging thread when sync)
  int lost_errno_ = 0;
  std::vector<tp::LogRecord> ring_;            // power-of-2 size; empty = sync
  alignas(64) std::atomic<uint64_t> head_{0};  // written by the logging thread
  alignas(64) std::atomic<uint64_t> tail_{0};  // written by the writer thread
  alignas(64) uint64_t tail_seen_ = 0;         // logging thread's copy of tail_
  std::atomic<bool> stop_{false};
  std::thread writer_;
  void put(tp::LogRecord& r);
  void write(const tp::LogRecord* r, size_t n);
  void write_loop();
};
extern Log g_log;
std::string default_log_path();

// ---- network ---------------------------------------------------------------------------------
uint32_t parse_ip(const std::string& s);     // dotted quad or "localhost"; numeric host order; 0 on error
std::string ip_str(uint32_t ip);

// Order-entry session: one UDP socket "connected" to the exchange OE port.
class OeSession {
 public:
  bool open(const Common& c);
  // Sends msgs (1..40) in one datagram. Logs header + every message. Returns false on error.
  bool send(const tp::Msg* msgs, int n);
  // Reads every datagram already queued (up to kBatch per call, one recvmmsg); if there is none,
  // waits up to timeout_ns for the first (poll, or a busy loop with --spin). Appends their messages
  // to out and logs everything. Returns number of messages appended (0 on timeout), -1 on socket
  // error. last_batch(): datagrams read by the last call (0 = the socket was empty).
  int recv(std::vector<tp::Msg>& out, int64_t timeout_ns);
  int last_batch() const { return batch_n_; }
  // Drops after the last datagram read reach SO_RXQ_OVFL only with a later datagram: at the end
  // of a run, take the socket's total (SO_MEMINFO) and log / print the rest.
  void sync_drops();
  int fd() const { return fd_; }
  static constexpr int kBatch = 32;
  uint32_t tx_seq() const { return tx_seq_; }
  uint64_t tx_dgrams = 0, tx_heartbeats = 0, rx_dgrams = 0, rx_bad = 0;  // tx_dgrams: count > 0 only
 private:
  int fd_ = -1;
  uint32_t peer_ip_ = 0;
  uint16_t peer_port_ = 0;
  uint32_t tx_seq_ = 0;
  std::map<uint32_t, uint64_t> pending_;  // request token -> send ns, for the first response's aux
  uint32_t rx_next_ = 0;   // expected seq of the next response message (0 = unknown)
  bool have_seq1_ = false;  // ts48 of this session's last datagram that started at seq 1 (this epoch)
  uint64_t seq1_ts48_ = 0;
  uint8_t rx_epoch_ = 0;
  bool spin_ = false;
  int batch_n_ = 0;
  std::vector<uint8_t> rx_buf_;  // kBatch x kRxBytes
  static constexpr size_t kRxBytes = 2048;
  int read_batch(uint32_t* lens, uint32_t* drops);  // non-blocking recvmmsg: datagrams read, -1 + errno
  int process(const uint8_t* buf, ssize_t r, uint64_t t, std::vector<tp::Msg>& out);
 public:
  uint64_t rx_gaps = 0, rx_lost = 0, rx_dups = 0, rx_restarts = 0;
  uint32_t sock_drops = 0;  // kernel drops on our receive socket (responses lost before oec saw them)
};

int open_md_socket(const Common& c);  // bound to bind_ip:md_port (no SO_REUSEADDR)
// The kernel's drop counter (SO_RXQ_OVFL) on received datagrams: datagrams it dropped on this
// socket so far because the receive buffer was full.
void enable_drop_count(int fd);
uint32_t socket_drops_total(int fd, uint32_t known);  // max(known, the socket's SO_MEMINFO drop count)
// Sets SO_RCVBUF (and SO_SNDBUF if snd) to bytes. Unprivileged, Linux caps the request at
// net.core.rmem_max / wmem_max without an error: a receive buffer smaller than asked is reported
// on stderr (README "Performance").
int set_sock_buf(int fd, int bytes, bool snd, const char* who);  // returns SO_RCVBUF as getsockopt reports it

// ---- CPU placement ---------------------------------------------------------------------------
bool pin_this_thread(int cpu);           // false + message if the CPU is not usable
// Thread t (nullptr = the calling thread) gets the calling thread's CPU mask without cpu (if that
// leaves any CPU). Call it before the calling thread pins itself.
void avoid_cpu(std::thread* t, int cpu);

// ---- message building / formatting -----------------------------------------------------------
tp::Msg make_enter(uint8_t side, uint8_t tif, uint16_t sym, uint16_t user, uint32_t token,
                   uint32_t price, uint32_t qty);
tp::Msg make_cancel(uint16_t sym, uint16_t user, uint32_t token, uint32_t ref);

enum class Dir { Request, Response, Md };   // which message set a 32-byte message belongs to
std::string fmt_msg(Dir d, const tp::Msg& m);
std::string fmt_hdr(const tp::Header& h);
std::string fmt_log(const tp::LogRecord& r);  // one line (without file prefix)
std::string reason_str(uint8_t type, uint8_t reason);

// ---- helpers ---------------------------------------------------------------------------------
bool parse_u32(const std::string& s, uint32_t& v);  // decimal, or 0x hex; no trailing junk
bool parse_u64(const std::string& s, uint64_t& v);
bool parse_price(const std::string& s, uint32_t& ticks);  // "1234" ticks, or "12.34" = 12.34 / g_tick
std::string px_str(uint32_t ticks);                       // "1234(12.34)"
bool set_tick(const std::string& s);                      // --tick
extern double g_tick;
bool parse_qty_px(const std::string& s, uint32_t& qty, uint32_t& px);  // QTY@PRICE
bool parse_side(const std::string& s, uint8_t& side);
bool parse_tif(const std::string& s, uint8_t& tif);
std::vector<std::string> split(const std::string& s, char sep);
uint32_t next_token();
void set_token_base(uint32_t base);  // flow --seed: tokens repeat from run to run
extern volatile int g_stop;  // set by SIGINT/SIGTERM

// ---- commands --------------------------------------------------------------------------------
int cmd_order(Common& c, uint8_t side, std::vector<std::string>& args);
int cmd_cancel(Common& c, std::vector<std::string>& args);
int cmd_batch(Common& c, std::vector<std::string>& args);
int cmd_flow(Common& c, std::vector<std::string>& args);
int cmd_md(Common& c, std::vector<std::string>& args);
int cmd_logdump(std::vector<std::string>& args);
// Usage text of one command ("buy", "flow", ...): the one source for `oec CMD --help` and the
// commands' own usage errors. Empty for an unknown command.
std::string cmd_usage(const std::string& cmd);

// Option parsing helper: removes "--name value" / "--flag" from args.
struct Opts {
  std::vector<std::string>& a;
  explicit Opts(std::vector<std::string>& args) : a(args) {}
  bool flag(const char* name);
  bool str(const char* name, std::string& v);
  bool u32(const char* name, uint32_t& v);
  bool i64(const char* name, int64_t& v);
  bool dbl(const char* name, double& v);
  bool bad_left(const char* cmd);  // any "--x" left -> error message, true
};

// Response tracker shared by single/batch/replay/flow: follows each order by token.
struct OrderState {
  uint16_t sym = 0, user = 0;
  uint8_t side = 0, tif = 0;
  uint32_t price = 0, qty = 0, leaves = 0, ref = 0, filled = 0;
  bool acked = false, done = false, cancel_sent = false;
  bool zombie = false;   // flow: no 'A' within --timeout; stays tracked, canceled if the 'A' comes late
  uint8_t cancel_rejects = 0;  // 'J' (not 'R') answers to our cancels; flow stops retrying at 3
  uint64_t sent_ns = 0, ack_ns = 0;
};
struct Tracker {
  std::map<uint32_t, OrderState> orders;          // by token
  std::map<uint32_t, uint32_t> cancels;           // cancel token -> order ref
  std::map<uint32_t, uint32_t> ref2tok;           // order ref -> token (acked orders)
  uint64_t n_a = 0, n_e = 0, n_c = 0, n_j = 0, fill_qty = 0, unmatched = 0;
  // Applies one response; returns token of the order it belongs to (0 = unknown).
  uint32_t apply(const tp::Msg& m, uint64_t now);
  bool all_done() const;
  size_t open_count() const;
  void prune_done();                              // drop finished orders (flow mode)
};

}  // namespace oec
