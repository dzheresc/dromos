# trading_sim: system-level software simulation and log checker

The whole trading sim in software, before hardware:
- `exsim` (ku5p_exchange/model), the exchange;
- `oec flow` (order_client), the liquidity;
- `trsim` (k7_trader/model), the trader;
- `oec md`, a market-data listener with an L3 check.

One script runs them with a config, collects every log, merges them with `oec log-dump`, and runs
`simcheck`, which prints the summary and checks every invariant. The exit code is non-zero on any
violation, so this is the system regression.

`simcheck` reads only the 64-byte log records (protocol.md "Logging"), so it checks FPGA logs from
`exlog` / `trlog` the same way (see "FPGA logs").

This folder is the one place that ties the three projects together. It builds them from their own
folders and copies nothing out of them.

## Run

    trading_sim/run.sh [-c CONFIG] [-o OUTDIR] [--native] [--node 0|1]   # build VM: in hw-cxx:1, pinned
    trading_sim/remote.sh zlab [-c CONFIG] [-o OUTDIR]                   # long runs on the build pool

- `run.sh` without `--native` runs everything in one `hw-cxx:1` container pinned to `--node` (default
  1), because the VM has no g++.
- `remote.sh` copies only what the run needs to a fresh `~/build/tsim-XXXX` on the host, runs natively
  under `nice`, fetches the output and removes the remote directory. The run starts under `setsid` and
  records its process group in `$R/pgid`; a normal finish removes that file in the same ssh. On Ctrl-C
  or a dropped connection, the trap (`remote_cleanup.sh`) signals that group only if the file still
  exists and every member's cwd or argv is under `$R`, so a reused PGID is never touched. It then
  removes the directory. Nothing is killed by name or pattern.
- `remote.sh` refuses to start (exit 2) when:
  - the load is above 2;
  - any bench process (`oec`, `exsim`, `trsim`, `exlog`, `trlog`) is running;
  - a bench port (9000, 9100, 9001, 9002, 9200) or one of the sim's own ports is bound.

  So a sim never disturbs a live bench session on zlab.
- **Ports:** every process binds 127.0.0.1, on ports away from the bench defaults (`PORT_BASE`, default
  29000): OE `PORT_BASE`, `oec md` +100, trader MD +101, flow source +2, trader source +200.
- `OEC_DIR` overrides where `order_client` comes from (default `../order_client`).

Exit codes: 0 means every invariant holds, 1 means a violation (or `oec flow` failed), 2 means a
setup error.

OUTDIR:
- `logs/{exsim,trsim,flow,md}.log`: raw records;
- `merged.txt` (or `.gz`): the log-dump merge;
- `summary.txt` / `summary.json`: simcheck's output;
- `*.out`: each process's stdout;
- `config.conf` and `build/`.

## Config (bash syntax, see `configs/`)

| key | meaning |
|---|---|
| `DURATION` | seconds of `oec flow` |
| `SYMS` | symbols with liquidity, e.g. `0,1` |
| `FLOW_ARGS` | `oec flow` options (`--rate --spread --depth --size --walk-hz --seed ...`) |
| `TRADER_ARGS` | `trsim` options (`--rate --ack-timeout --sym S:fv=..,edge=..,clip=..,max_pos=..,enable=1 ...`) |
| `SCHEDULE` | `t:command; ...`: trsim stdin commands (`fv S V`, `maxpos S V`, `kill 0/1`, `enable S 0/1`, `w OFF VAL`, ...) at `t` seconds after the flow starts |
| `EX_SCHEDULE` | the same for exsim (`clear`, `halt S`, `band S B`, `w OFF VAL`, ...) |
| `EXSIM_ARGS` | extra exsim options |
| `MERGE` | `full` (default: `merged.txt`), `gz` (`merged.txt.gz`; long runs produce about 7 MB/s of text), `off` |

Configs:
- `default.conf`: 10 s, 2 symbols, one mispriced on each side; then max_pos up, kill on/off, fv moved.
- `clear.conf`: a CLEAR in the middle (epoch change on MD and OE).
- `long.conf`: 120 s, 4 symbols, 2000 msg/s, an fv schedule through and away from the market, kill,
  enable off/on, and a CLEAR. `MERGE=gz`.

## Scenarios (acceptance suite)

    trading_sim/run.sh -s NAME                 # one scenario (configs/scenarios/NAME.conf + NAME.expect)
    trading_sim/suite.sh [--remote zlab] [-o OUT] [NAME...]   # all of them, with a PASS/FAIL table; exit 1 on any miss

Each scenario is a config plus an expect file. The expect file lists the checks that are *supposed* to
fire (with a count range) and the metrics that must land in a range. Every check it doesn't list must
stay at 0, so a scenario fails both when its target path misbehaves and when anything else breaks.
Phase 5 replays the same scenarios against the FPGAs. There the faults are injected on the bench
instead of by exsim, and the expect files apply unchanged.

| scenario | stresses | key expectations |
|---|---|---|
| `baseline` | nothing: the reference run | all checks 0, fills, positions exactly at max_pos, positive edge |
| `rate_limit` | 4 symbols mispriced at once, rate 1/ms | thousands of orders, most evaluations rate limited, "trader rate" holds |
| `ack_timeout` | exsim delays every response to the trader by 3 ms (> ack 1 ms) | timeouts and late responses, but no fill lost: position = exchange fills |
| `oe_drop` | exsim drops every 4th response datagram to the trader | the loss is caught: OE gaps, missing fills (checks expected to fire) |
| `md_loss` | exsim drops every 20th MD datagram to the trader's lane | trader MD gaps logged; `oec md` (other lane) sees none |
| `clear_mid` | two CLEARs while the flow runs | 2 epochs, empty replayed book after each, trading resumes |
| `halt_band` | halt with the trader buying, band writes on non-empty and empty books | `'H'` rejects for both, one band write ignored and one applied, then `'P'` rejects |
| `book_full` | 30 order slots for 40 wanted | `'F'` rejects for the flow and the trader's IOCs |
| `max_pos_edge` | clip > room left, max_pos 1 and 0 | positions exactly 3 / 1 / 0 |

Fault injection is a test-only exsim feature: `--drop-oe-every N`, `--delay-oe-us US` and `--drop-md-every
N[:LANE]`, applied to responses to `--fault-port` (the trader). Every injected fault is logged as
0x30/0x0130, exsim prints a banner when any fault option is on, and `simcheck` counts the faults under
`fault.*`. Any fault record is also the violation "test faults injected". It is exempt only when every fault type
that occurred is listed in the expect file with a range that excludes 0 (`metric fault.oe_delay 7..21`;
`fault.oe_drop 0` exempts nothing). So a fault option left on in a normal run fails it. Throughput metrics in the expect files
carry ±50% bands around the observed medians; exact metrics (limits, operator actions, zeros) stay exact.
Scenarios that aren't about timeouts run with `--ack-timeout 20000`, so one slow response under load
can't time an order out. `ack_timeout` and `oe_drop` keep 1 ms.

Expect file syntax: one line each, `#` for comments.

    check  "MD gaps = 0"   20..       # a check by its name in simcheck's invariant list; range N, MIN.., ..MAX, MIN..MAX, any
    metric trader.fills    8..        # `simcheck --list-metrics` lists the names

Configs may set `FLOW_MUST_PASS=0` when the scenario is expected to make `oec flow` exit non-zero (for
example, when its orders are rejected while a symbol is halted).

## simcheck

    simcheck [--trader-port 9200] [--t2t-scale 1.0|k7|F] [--stall-ms 10] [--max-violations 20] [--json FILE] [--expect FILE] LOG...
    simcheck --list-metrics

`--trader-port` is the trader's OE source port: 9200 on the lab network (the default), and `PORT_BASE + 200`
in `run.sh` logs. `run.sh` passes it.

`--stall-ms N` (default 10; 0 = off, and off by default when `--t2t-scale` is not 1, since FPGA cards each have
their own clock) detects host stalls: stretches of more than N ms in which no log has a record, within the time
range every log covers. In a sim that only happens when the VM or container freezes, because exsim alone logs a
snapshot every 1 ms. Metrics `sim.stalls` and `sim.stall_max_ms`. A trader timeout counts as
`trader.timeouts_stall` only if its order's response did arrive late (0x30/4, same token) and that latency minus
the stall time inside it is within the ack timeout; every other timeout, a lost order or response included, is
`trader.timeouts_real` (`trader.timeouts` is the total). The scenario expect files require `trader.timeouts_real 0`.
Pass `--stall-ms 0` whenever ANY of the logs comes from a card (exlog / trlog), also in mixed card + software runs:
each card has its own clock, so the "every log silent" test across files means nothing. The automatic off only
triggers on `--t2t-scale` != 1, which a run with the KU5P exchange and trsim doesn't set.

Each file's component is identified from its records.

**OE response order** (protocol.md "Order entry: exchange -> client", 2026-12-05): responses for different symbols
may interleave on one session; per token and per symbol the order must hold. On every stream (the exchange's OE-out
per destination, each trader / client log's OE-in):
- "OE token order": a token's first response is 'A' / 'J' (or 'C' 'U' / 'J' to a cancel); its 'E' and 'C' 'I'/'K' come
  after its 'A'; nothing after its final until the token is reused; 'E' leaves fall. A token first seen through an
  'E' / 'C' is taken as opened before the log started (an 'A' for it later is flagged).
- "OE symbol order": per symbol, first-response tokens increase; on the exchange stream 'E' match ids do not decrease
  (a self-cross sends both 'E's of one match to the session, with two different tokens, resting ('A') before
  aggressor ('R'); the same token twice, or the pair in the other order, is flagged; reset at a CLEAR). Only a 'J' 'T' is exempt (its symbol
  field means nothing). A token restart starts the symbol order afresh, with a "note:" line: a drop of more than 1024
  to a token < 1024 (the K7 after a shell reset) or by more than 2^24 (a restarted oec's new clock-based base). A
  late response more than 1024 tokens behind is still flagged (mutant late_1024).
- Not visible in the logs: a resting-order 'E' caused by another session's input overtaking the session's own later
  'A' on the same symbol; tb_model checks the full per-symbol order against the golden model.
- The exchange summary's "OE in -> first response" pairs an input with the next output datagram to that peer, so with
  cross-symbol reorder it can pair with another symbol's response (a metric, not a check); the trader's order -> first
  response pairs by token.

**Summary:**
- exchange: OE datagrams in, fills, MD messages and `'Q'`s, CLEARs, the last stats record, rejects by
  reason, and the latency from OE datagram in to the first response datagram out;
- trader: orders, fills, qty, timeouts, late/unmatched fills, dropped duplicates;
- per symbol: position, max |pos|, max_pos and realised edge, recomputed from the fills and the fv
  logged with each fired order;
- trader evaluations per reason (the 0x40 code-2 record) and the number of 0x10 records;
- distributions (n, min, p50, p90, p99, max, in ns): trader tick-to-trade, trader order → first
  response, and client request → first response. Order → first response runs from the order datagram's
  header record (0x05/2) to the first OE-in record with its token. The header is found by dgram id, which is
  16 bits and wraps: simcheck takes the header record of that id NEAREST the order copy in the file (trsim logs
  the header first, the K7 after the copy), so a header from 65536 datagrams earlier is never used. The
  exchange's OE in → first response pairs an input datagram with the first output datagram to the same peer
  that was created after it (a later dgram id, mod 2^16). An output created earlier, such as an `'E'` to that
  peer's resting order that leaves while its new order comes in, is not its response (R3's sw500: 12 ns).

**Invariants:** each is a named check. The first `--max-violations` hits are printed.

| check | how |
|---|---|
| crossed book | every `'Q'` the exchange sent or anyone received has bid < ask when both are valid |
| \|pos\| ≤ max_pos | every trader position record, against the max_pos param timeline; the only slack is the qty of late / unmatched fills (the spec accepts those after a timeout) |
| MD gaps = 0 | no trader 0x30/0x0118 and no `oec md` gap or backwards record (a mid-stream join is only a note) |
| duplicate-counted fill | the trader never receives the same (order ref, match id) twice |
| trader fills = exchange fills | the fills the exchange sent to the trader's session (`--trader-port`) and the fills the trader received are the same set |
| position = exchange fills | each final trader position equals the signed sum of the exchange's fills to the trader |
| fill consistency | each (epoch, match id) has exactly one resting `'E'`, one aggressor `'E'` and one MD `'E'`, with the same qty and price |
| exchange MD seq | the exchange's MD datagrams are numbered consecutively (snapshots carry the next number; a new epoch starts at 1) |
| exchange MD vs L3 replay | an L3 book rebuilt from the exchange's MD `'A'`/`'E'`/`'X'` matches every `'Q'` |
| exchange CLEAR | the replayed book is empty when CLEAR completes |
| OE responses complete | no OE response gap or restart (trader 0x011A / 0x011F, `oec` 0x30/8) |
| client L3 check, timeouts, cleanup | `oec`'s own records 0x30/6, /1, /10 |
| socket drops | `oec` 0x30/12: the kernel dropped datagrams. On the VM and zlab `net.core.rmem_max` is 212992, so a very fast run can hit this. It counts as a violation because the run didn't see all the data. |
| log records lost | no `log_seq` gap in any file |
| transport drops | exchange 0x0110..0x0117, trader 0x0110..0x0117 and 0x011B..0x011E |
| trader order | every trader order is IOC |
| test faults injected | no exsim test-fault record (0x30/0x0130), except fault types the scenario's expect file lists with a range excluding 0 |
| trader rate | orders per 1 ms window of the trader's decision time ≤ the rate parameter in force (its timeline from the 0x20/1 records). See below. |

**trader rate, in detail.** The core counts orders per window `now_ms` = floor(now_ns / 1 ms), where `now_ns`
is the counter that also stamps every log record (k7_trader `tr_shell.v`: same clock, same reset; trsim: the
strategy's clock). The core latches it once per event, when it pops the message, and no record carries that
latch: the OE-out copy is stamped at TX, up to one tick-to-trade later. So simcheck bounds each order's decision
time:
- earliest: its trigger record, the MD-in `'Q'` of the order's symbol in the datagram named by the fired 0x10
  record's dgram id (the K7 core wrapper and trsim write the id of the input being processed; with several such
  `'Q'`s, the earliest). It is stamped when the core was handed that message: at most 84 ns before the 0x10
  record on R3's K7 runs, and the same `now` as the 0x10 record in trsim (span 0, exact). Without one: the rx of
  the trigger's datagram = OE-out ts − t2t (+ 1 cycle + 1 ns of stamping skew on the K7). That frame bound alone
  is too early for the later messages of a multi-message datagram (a snapshot received before a ms edge can have
  its sym-1 `'Q'` popped after it), and in trsim it is one software t2t wide (17-73 us);
- an order with no t2t (`aux` 0: fired by a parameter write, e.g. the KILL release) starts no earlier than the
  register write (0x20/0x0100) of the parameter the core handled last before its 0x10 record (0x20/1 or 0x30/2):
  the shell logs that write as it queues the parameter for the core (64 ns before the 0x10 record in killB).
  Its trigger record, if one is found, bounds it as well. Without either, no earlier than the previous order's
  earliest (only when records were lost, which simcheck reports itself); that order is outside the zone below;
- latest: its fired 0x10 record (written after the decision), else the OE-out ts (a TX stalled past an edge does
  not move the order);
- both of those bounds are moved one K7 cycle (7 ns) earlier: the HLS core samples `now_ms` (an `ap_none`
  port) at least one cycle before the pop that stamps the trigger record. R3's 10-min soak (soak650) had a
  trigger stamped at exactly ms + 0 whose order was decided in the previous ms;
- the trigger or register write found could be too late only if the core popped the next datagram's message
  before the 0x10 record left (log backpressure), or the same parameter was written again within those tens of
  ns. That can only add a violation, never hide one.
Orders are decided in sequence, so their windows never go backwards. simcheck places each order in the
earliest window its span allows that still has room. That placement is the most favourable one, so an order that
finds no room means rate + 1 orders whose decisions all fell inside one window: a real violation. The slack is at
most one span per order (K7 ≤ 91 ns; trsim 7 ns for a `'Q'`-fired order, one software t2t for a
parameter-fired one, which has dgram id 0), only for an order whose span crosses a window boundary.
Example (R3's K7 killB run, rate 2): orders out at 38.330000019 s (t2t 61 cycles), .330119180 and .330999897 are 3 in one window by TX time, but the
first one's trigger `'Q'` record is at .329999929, so its decision may have been in the previous window: no
violation. A third order decided inside 38.330 ms, also 11 ns after the boundary, is still caught
(`test/test_layout.py`). On R3's K7 runs killB, sw500 and sw5k every fired order has its trigger record, and 6, 16
and 1 of 23047, 53096 and 115474 orders have a span that crosses a ms edge.

`test/test_simcheck.sh SIMCHECK LOGDIR [TRADER_PORT]` takes a clean run's logs. It applies one corruption
at a time with `test/mutate.py`, one per check (all 24 checks), and requires exit 1 with that check
flagged. The clean logs must exit 0. The corruptions:
- a duplicated fill, and a missing fill;
- a lost MD `'A'`, a crossed `'Q'`, and an MD seq jump;
- a position past max_pos, and a wrong final position;
- a resting `'E'` deleted, and a CLEAR record while orders rest;
- trader OE-gap, MD-gap and transport-drop records;
- client L3, timeout and cleanup records, and a client socket drop;
- an exchange transport drop;
- a DAY trader order;
- a dropped log record, and an exchange record spliced into the trader log;
- OE response order (one mutant per rule): a trader 'E' before its 'A', a response after the final one, an 'E' whose
  leaves don't fall (OE token order); a same-symbol 'A' moved ahead of the earlier one, two same-symbol match ids
  swapped, a same-symbol 'C' 'U' moved ahead and turned into 'J' 'R' (jr_swap), a client 'A' moved after > 1024 later
  tokens (late_1024) (OE symbol order). A trader 'A' moved ahead of an earlier one on ANOTHER symbol must pass.

`test/test_layout.py` builds logs by hand in the FPGA/spec record layouts:
- trader 0x10 fired: `peer_ip` = fv, `peer_port` = side << 8 | symbol;
- 0x20/1 and 0x20/3: `peer_ip` = position;
- t2t `aux` in K7 cycles.

It checks the decoded position, edge and t2t exactly, and that a wrong position is caught. It also checks:
- a self-cross (both 'E's of one match to one session, resting then aggressor, tokens 5 / 6) passes, and the same pair
  the other way round is flagged as OE symbol order (positive and negative control: the run logs have no self-cross);
- trader rate on K7 records: the killB orders above pass; one more order inside the window, or right after its
  start, fails; one whose `'Q'` came before the boundary passes; R3's sw500 snapshot case passes, and fails
  once its trigger record puts a third order into a full window (the frame-rx bound alone would pass it); a
  stalled TX (copy 15 us after its 0x10 record, past the edge) can't move an order out of a full window; a
  parameter-write order (aux 0) 10 ns before the edge passes and 10 ns after it fails, also when the parameter
  was written once before (the latest write counts), and an aux-0 order bounded only by its trigger fails; an order whose trigger is
  stamped at exactly ms + 0 may belong to the previous ms (passes), one at ms + 7 ns can't (fails);
- trader rate on trsim-style records (trigger `'Q'`, 0x10 and copy at the same `now`, t2t 50 us): an order 10 us
  after the edge is caught; without dgram ids (the old trsim) it would pass;
- exchange OE in → first response skips an output datagram created before the input, also across the id wrap;
- order → first response across a dgram id wrap (70000 datagrams), in both the K7 and the trsim record order:
  both latencies must be the 1184 ns the log holds.

## FPGA logs

`exlog` / `trlog` write the same 64-byte records, so the same command applies:

    simcheck --t2t-scale k7 --stall-ms 0 exlog.bin trlog.bin [oec logs...]

Keep `--stall-ms 0` whenever any log comes from a card, also with only one card (for example exlog.bin with
trsim.log, where `--t2t-scale` stays 1 and would leave the stall check on).

On the K7, `aux` is in counted cycles of the gated clock: 156.25 M per second, so ns = cycles × 32/5 = 6.4 ns
per cycle (`k7`). That is not the 6.206 ns period of the 161.13 MHz clock, because one edge in 33 isn't
counted. The FPGA loggers write the same header
records (kind 0x05) and message copies as exsim and trsim, so every check applies unchanged. The
exchange's fills to the trader are found by the trader's source port 9200, which is the same on the lab
network. FPGA `ts` values are per-card clocks, so cross-component latencies are only meaningful with
log-dump's per-file offsets; simcheck's distributions are all within one component.

## Results (2026-11-29)

| config | where | result |
|---|---|---|
| default (10 s) | VM node 1 | PASS: 18 fills, sym 0 +40 / sym 1 −30 at their limits, edge +320 / +373 |
| clear (10 s, CLEAR at 4 s) | VM node 1 | PASS: 1 epoch change, trading resumes |
| long (120 s, 4 symbols, 2000 msg/s, CLEAR at 80 s) | zlab | PASS: 240k OE datagrams, 341 fills, every position held at its limit |
| test_simcheck | VM | 8/8 corruptions caught, clean logs pass |
