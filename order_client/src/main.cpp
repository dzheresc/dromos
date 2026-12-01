// main.cpp - oec: order entry client for the trading sim (order_client/README.md).
#include "oec.h"
#include <csignal>
#include <cstring>
#include <sched.h>
#include <sys/prctl.h>

using namespace oec;

static const char* const kLabExchange = "10.30.0.1";  // KU5P lane 2, reached from zlab ens6 (BENCH.md)

static void on_sig(int) { g_stop = 1; }

std::string oec::cmd_usage(const std::string& cmd) {
  if (cmd == "buy" || cmd == "sell")
    return "usage: oec [common options] buy|sell SYM QTY@PRICE [--ioc] [--user N] [--token T]\n"
           "  enter one order (DAY, or IOC with --ioc) and print every response\n";
  if (cmd == "cancel")
    return "usage: oec [common options] cancel SYM REF [--user N] [--token T]\n"
           "  cancel the order with ref REF (from its 'A')\n";
  if (cmd == "batch")
    return "usage: oec [common options] batch FILE.csv [--pack 1..40] [--rate MSG_PER_S]\n"
           "  lines side,symbol,qty,price,tif[,user,token]; --pack: messages per datagram (1);\n"
           "  --rate: messages/s (10000; 0 = unpaced)\n";
  if (cmd == "flow")
    return "usage: oec [common options] flow [--syms 0,1] [--mid T] [--band-base T] [--spread T>=1] [--depth 1..64]\n"
           "                [--size Q] [--rate MSG/S] [--duration S] [--walk-hz F] [--replace 0..1]\n"
           "                [--seed N] [--no-cleanup] [--stats-ms N] [-v|--verbose]\n"
           "       oec [common options] flow --replay FILE.csv [--cleanup] [-v|--verbose]\n"
           "  defaults: --syms 0 --mid band middle --band-base 10000 --spread 2 --depth 5 --size 10\n"
           "            --rate 100 --duration 10 --walk-hz 5 --replace 1.0 --seed clock --stats-ms 1000\n";
  if (cmd == "md")
    return "usage: oec [common options] md [--top] [--check] [--hb] [--duration S] [--count N] [--from IP]\n"
           "  --top live top of book; --check L3 book vs every 'Q'; --hb print snapshots;\n"
           "  --from IP only datagrams from IP; runs until Ctrl-C, --duration or --count\n";
  if (cmd == "log-dump")
    return "usage: oec log-dump [--offset NS] FILE [[--offset NS] FILE ...] [--kind 1,2,..] [--comp ex,tr,cl]\n"
           "                    [--rel] [--no-merge] [--raw]\n"
           "  --offset NS applies to the next FILE; --rel: seconds from the first record\n";
  return "";
}

static void usage() {
  fprintf(stderr,
          "usage: oec [common options] COMMAND ...\n"
          "  buy|sell SYM QTY@PRICE [--ioc] [--user N] [--token T]   enter one order, print the responses\n"
          "  cancel SYM REF [--user N] [--token T]                   cancel by order ref\n"
          "  batch FILE.csv [--pack N] [--rate R]                    side,symbol,qty,price,tif[,user,token]\n"
          "  flow [options] | flow --replay FILE.csv                 liquidity: random-walk ladder, or replay\n"
          "  md [--top] [--check] [--hb] [--duration S] [--count N]  market data listener\n"
          "  log-dump [--offset NS] FILE... [--kind ..] [--rel]      decode / merge 64-byte log records\n"
          "common options:\n"
          "  --host IP|default (required to send: default = 10.30.0.1, or $OEC_HOST)  --port N (9000)  --md-port N (9100)  --bind IP  --src-port N\n"
          "  --user N (1; flow 2)  --tick T (0.01)  --log FILE (oec-<date>.log)  --no-log  --wait MS (200)  --timeout MS (1000)  --quiet\n"
          "  --cpu N (pin the socket thread to CPU N)  --spin (busy-poll the socket: lowest latency, one core at 100%%)\n"
          "PRICE: integer = ticks; with a decimal point = price / tick (12.34 = 1234 ticks at --tick 0.01).\n"
          "  -q (= --quiet)\n"
          "Source port: 9000 + user (users 1..99), else --src-port.\n"
          "oec COMMAND --help prints the command's options.\n");
}

int main(int argc, char** argv) {
  std::vector<std::string> a(argv + 1, argv + argc);
  if (a.empty() || a[0] == "-h" || a[0] == "--help" || a[0] == "help") {
    usage();
    return a.empty() ? 2 : 0;
  }
  // The command is the first word that is not an option or an option's value.
  static const char* with_val[] = {"--host", "--port", "--md-port", "--bind", "--user", "--log",
                                   "--wait", "--timeout", "--src-port", "--tick", "--cpu"};
  size_t ci = 0;
  while (ci < a.size() && a[ci].size() > 1 && a[ci][0] == '-') {
    bool v = false;
    for (auto w : with_val) v = v || a[ci] == w;
    ci += v ? 2 : 1;
  }
  if (ci >= a.size()) {
    usage();
    return 2;
  }
  std::string cmd = a[ci];
  a.erase(a.begin() + ci);
  // oec CMD --help: the command's usage, before any log file or socket is opened (md and flow
  // would otherwise start running).
  for (auto& x : a)
    if (x == "--help" || x == "-h") {
      std::string u = cmd_usage(cmd);
      if (u.empty()) {
        fprintf(stderr, "oec: unknown command %s\n", cmd.c_str());
        usage();
        return 2;
      }
      fputs(u.c_str(), stdout);
      return 0;
    }
  if (cmd == "log-dump") return cmd_logdump(a);

  Common c;
  Opts o(a);
  uint32_t v;
  o.str("--host", c.host);
  if (o.u32("--port", v)) c.port = uint16_t(v);
  if (o.u32("--md-port", v)) c.md_port = uint16_t(v);
  o.str("--bind", c.bind_ip);
  if (o.u32("--src-port", v)) {
    if (v == 0 || v > 0xffff) return fprintf(stderr, "oec: --src-port %u out of range\n", v), 2;
    c.src_port = int(v);
  }
  if (o.u32("--user", v)) {
    if (v > 0xffff) return fprintf(stderr, "oec: --user %u out of range\n", v), 2;
    c.user = uint16_t(v);
  }
  o.str("--log", c.log_path);
  c.no_log = o.flag("--no-log");
  if (o.u32("--wait", v)) c.wait_ms = int(v);
  if (o.u32("--timeout", v)) c.timeout_ms = int(v);
  c.quiet = o.flag("--quiet") || o.flag("-q");
  if (o.u32("--cpu", v)) {
    cpu_set_t m;
    if (v >= CPU_SETSIZE || sched_getaffinity(0, sizeof m, &m) != 0 || !CPU_ISSET(v, &m))
      return fprintf(stderr, "oec: --cpu %u is not a CPU this process may use (taskset / cpuset)\n", v), 2;
    c.cpu = int(v);
  }
  c.spin = o.flag("--spin");
  std::string tick;
  if (o.str("--tick", tick) && !set_tick(tick)) return fprintf(stderr, "oec: bad --tick %s\n", tick.c_str()), 2;
  // Flow trades as user 2 unless --user is given (README).
  bool user_given = false;
  for (int i = 1; i < argc; i++) user_given = user_given || !strcmp(argv[i], "--user") || !strncmp(argv[i], "--user=", 7);
  if (cmd == "flow" && !user_given) c.user = 2;
  // Sending commands need an explicit target: --host IP, --host default (the lab exchange) or
  // $OEC_HOST. There is no silent default, so a bare `oec flow` can't send anywhere by accident.
  const bool sends = cmd == "buy" || cmd == "sell" || cmd == "cancel" || cmd == "batch" || cmd == "flow";
  if (sends) {
    std::string how = "--host";
    if (c.host.empty()) {
      const char* e = getenv("OEC_HOST");
      if (e && *e) c.host = e, how = "OEC_HOST";
    }
    if (c.host.empty()) {
      fprintf(stderr, "oec %s: no target exchange: give --host IP (or --host default = %s, the KU5P on zlab ens6),\n"
                      "  or set OEC_HOST. Nothing was sent.\n", cmd.c_str(), kLabExchange);
      return 2;
    }
    if (c.host == "default") c.host = kLabExchange, how += " default";
    // Always printed, also with -q: a safety line that says where this run sends.
    fprintf(stderr, "oec %s: target %s:%u (%s)\n", cmd.c_str(), c.host.c_str(), c.port, how.c_str());
  }
  // Fixed source port 9000 + user (protocol.md "Sessions"): the exchange keys sessions by source
  // port and frees them only at CLEAR. 9100 is the MD port, so users >= 100 need --src-port.
  if (c.src_port < 0 && (cmd == "buy" || cmd == "sell" || cmd == "cancel" || cmd == "batch" || cmd == "flow")) {
    if (c.user < 1 || c.user > 99) {
      fprintf(stderr, "oec: --user %u needs an explicit --src-port (default 9000+user is only for users 1..99)\n",
              c.user);
      return 2;
    }
    c.src_port = tp::kClientSrcPortBase + c.user;
  }
  if (c.src_port == tp::kPortMD || c.src_port == tp::kPortOE) {
    fprintf(stderr, "oec: --src-port %d is reserved (OE 9000 / MD 9100)\n", c.src_port);
    return 2;
  }

  signal(SIGINT, on_sig);
  signal(SIGTERM, on_sig);
  // Timer slack 1 us (default 50 us): poll timeouts pace flow's sends; a 20k msg/s schedule has 50 us gaps.
  prctl(PR_SET_TIMERSLACK, 1000UL, 0, 0, 0);
  if (!c.no_log) {
    if (c.log_path.empty()) c.log_path = default_log_path();
    // flow, md and batch log through the writer thread; buy/sell/cancel write directly (no ~30 ms ring set-up)
    if (!g_log.open(c.log_path, cmd == "flow" || cmd == "md" || cmd == "batch")) return 1;
  }
  if (c.cpu >= 0) {
    g_log.avoid_cpu(c.cpu);  // the log writer runs anywhere but there
    // md receives in a thread of its own and pins that one (md.cpp)
    if (cmd != "md" && !pin_this_thread(c.cpu)) return 2;
  }
  int rc;
  if (cmd == "buy") rc = cmd_order(c, tp::kBuy, a);
  else if (cmd == "sell") rc = cmd_order(c, tp::kSell, a);
  else if (cmd == "cancel") rc = cmd_cancel(c, a);
  else if (cmd == "batch") rc = cmd_batch(c, a);
  else if (cmd == "flow") rc = cmd_flow(c, a);
  else if (cmd == "md") rc = cmd_md(c, a);
  else {
    fprintf(stderr, "oec: unknown command %s\n", cmd.c_str());
    usage();
    rc = 2;
  }
  if (g_log.enabled()) {
    if (!c.quiet) fprintf(stderr, "log: %u records -> %s\n", g_log.records(), g_log.path().c_str());
    if (!g_log.close() && rc == 0) rc = 1;  // the log lost records: the run is not clean
  }
  return rc;
}
