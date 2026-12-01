# order_client

`oec`: C++17 order entry client for zlab (single orders, CSV batches, flow mode, market data listener, log decode/merge). Part of the trading sim; see `ku5p_exchange/doc/architecture.md` and `ku5p_exchange/doc/protocol.md`.

`include/trading_proto.h` is a byte-identical copy of the canonical `ku5p_exchange/include/trading_proto.h` (sha256 prefix `17bc4acf34d6d9b4`); change all three copies together.

## Build

On the build VM, in the `hw-cxx:1` image (node 0):

    docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -v $PWD:/w -w /w hw-cxx:1 make

This produces `build/oec` and `build/oec-stub`, both static, so they run on zlab (Ubuntu 24.04) as they are. Don't build on the lab hosts.

- `src/`: `oec`. `main.cpp` (CLI), `common.cpp` (clock, log file, UDP, decoding, response tracker), `orders.cpp` (buy/sell/cancel/batch), `flow.cpp`, `md.cpp`, `logdump.cpp`.
- `test/stub.cpp`: `oec-stub`, a loopback stand-in for the exchange that `oec`'s regression tests use. It is **not** a matching engine: orders never match. For real testing use `exsim` (`ku5p_exchange/model`). Options:
  - `--port`, `--md-port`;
  - `--drop-md N`: drops every Nth MD datagram;
  - `--clear-after N`: CLEAR after N input messages;
  - `--fill-ioc`: a canned full `'E'` for IOC orders;
  - `--delay-every N --delay-ms D`: late responses to every Nth order;
  - `--reject-first-cancel N`: `'J'` `'W'` to the first cancel of every Nth ref;
  - `--reject-all-cancels`;
  - `--no-respond`: orders are processed but never answered;
  - `--dup-every N`: every Nth OE response datagram is sent twice;
  - `--seq-start S --seq-restart-at N`: sessions start at seq S, and the Nth response datagram restarts at 1 (same epoch);
  - `--split-md`: a snapshot between an event's L3 and its `'Q'`.

  On SIGTERM the stub prints `resting N` and `rx_dropped N` (kernel drops on its OE socket).
- **Socket buffers:** `net.core.rmem_max` on the build VM is 212992, which caps `SO_RCVBUF` for oec and the stub (both ask for 4-8 MB). On loopback under load the kernel can drop datagrams; oec counts them per socket (`SO_RXQ_OVFL`), logs them (0x30 code 12) and prints them in the batch and md summaries.
- `test/regress.sh [build dir]`: regression tests against the stub. Each case uses its own port pair; the exit code is the number of failures. Run it on node 0: `numactl --cpunodebind=0 --membind=0 test/regress.sh`. `make asan` builds `build/oec-asan` (ASan + UBSan, dynamic); inside `hw-cxx:1`, `OEC_MD=/w/build/oec-asan test/regress.sh /w/build` runs the md cases under the sanitizers. Case 22 compares a seeded flow's decisions with `test/flow-seed11.dec`; when flow's decision logic changes on purpose, regenerate that file (the command is in the case) and review the diff. `OEC_LOG_RING=N` (records, a power of 2 ≥ 16) shrinks the log ring for case 20.

## Usage

    oec [common options] COMMAND ...

Common options: `--host IP` (the target exchange; **required for sending commands**, see below), `--port N` (9000), `--md-port N` (9100), `--bind IP` (local address, e.g. 10.30.0.2 on zlab), `--src-port N` (9000 + user), `--user N` (1; flow 2), `--tick T` (0.01), `--log FILE` (`oec-<date>.log`, appended), `--no-log`, `--wait MS` (200), `--timeout MS` (1000), `--quiet` (`-q`), `--cpu N` and `--spin` (see Performance). `oec COMMAND --help` prints that command's options without running it.

| command | what |
|---|---|
| `buy\|sell SYM QTY@PRICE [--ioc] [--user N] [--token T]` | one order; prints the request and every response (`->` / `<-`, with the latency of `'A'`/`'J'`) |
| `cancel SYM REF [--user N] [--token T]` | cancel by order ref (from the `'A'`) |
| `batch FILE.csv [--pack N] [--rate R]` | lines `side,symbol,qty,price,tif[,user,token]`; `#` comments and a `side,...` header are skipped; `--pack` = messages per datagram (1..40); `--rate` = messages/s (default 10000, so a big file can't overrun the exchange's 512-message input FIFO; 0 = unpaced), with responses drained while pacing |
| `flow [options]` | liquidity (below) |
| `flow --replay FILE.csv [--cleanup] [-v]` | timed replay (below) |
| `md [--top] [--check] [--hb] [--duration S] [--count N] [--from IP]` | market data listener |
| `log-dump [--offset NS] FILE [[--offset NS] FILE ...] [--kind 1,2] [--comp ex,tr,cl] [--rel] [--no-merge] [--raw]` | decode and merge logs |

- **Numbers** are decimal (a leading zero is not octal: `010` = 10), or hex with an explicit `0x`; trailing junk is an error.
- **Target:** buy/sell/cancel/batch/flow send only to an explicit target: `--host IP`, `--host default` (10.30.0.1, the KU5P exchange on zlab `ens6`), or the environment variable `OEC_HOST`. Without one they refuse (exit 2) before opening a log or a socket, so a bare `oec flow` can't send anywhere by accident. The target used is printed on stderr. `md` only listens; with no `--duration`/`--count` it says `(Ctrl-C to stop)`.
- **SYM** is the numeric symbol id (0..3). **PRICE** is integer ticks, or a decimal price that must be a multiple of `--tick` (`12.34` = 1234 ticks at the default 0.01). Output shows ticks with the decimal price in parentheses: `10125(101.25)`.
- **Users:** 1 for manual commands, 2 for flow (both changed with `--user`); bots use 100+.
- **Token:** if not given, a per-run counter seeded from the clock (milliseconds × 4096).
- **Done:** a command ends when every order is settled: `'J'`, fully filled, IOC with its final `'C'`, or DAY with an `'A'`. Then it waits `--wait` ms for late fills. An order with no response within `--timeout` ms is a timeout (exit code 1, log kind 0x30).
- **Source port and sessions** (protocol.md "Sessions"): the exchange keys sessions by (lane, source IP, source port), and its 16-entry table is only emptied by `CLEAR`. So `oec` binds a **fixed source port 9000 + user** (users 1..99; `--user` ≥ 100 needs `--src-port`; 9000 and 9100 are refused), and repeated runs of one user share one session.
  - **Busy port:** a second oec for the same user at the same time fails with "source port in use"; give it another `--src-port`. The socket deliberately has no `SO_REUSEADDR`: on Linux that would let the second process bind the same UDP port silently and take some of the responses.
  - **Heartbeat:** every OE command first sends a `count = 0` heartbeat, which creates the session before the first order.
  - **Late fills:** responses to orders entered by an earlier run show as `(unmatched)`.
- **Response order:** OE responses carry a per-session seq, compared modulo 2^32. Within the same epoch:
  - **1..1024 behind:** a duplicate or replay; dropped and logged (0x30 code 13).
  - **Further behind, or a datagram starting at seq 1** whose header ts48 differs from the session's last seq-1 datagram: the exchange restarted its numbering; logged (code 14), resynced, processed. A seq-1 datagram with the **same** ts48 is a duplicate of that one and is dropped.
  - **Ahead:** a gap; logged (code 8), processed.

  An epoch change resets the expectation.
- **Receive checks:** every datagram must have the right magic, `version` = 2, `count` ≤ 40 and a UDP payload of exactly `16 + 32 × count` bytes. Anything else is dropped and logged (0x30 code 4). Ethernet padding never reaches a host socket.

### flow

Rests DAY orders on both sides of a drifting mid and keeps cancel/replacing them. Each message slot (1/rate) does one of the following, round-robin over the symbols:

1. cancel an order that is no longer on the ladder;
2. otherwise, enter an order at the first empty ladder level (best first, alternating sides);
3. otherwise, with probability `--replace`, cancel a random resting order; its level is refilled once the `'C'` arrives.

The mid moves ±1 tick at random, `--walk-hz` times per second per symbol. The ladder is `depth` levels per side: bids at `mid - spread/2 - i`, asks at `best bid + spread + i`, clamped to the band. A status line is printed every `--stats-ms`.

- **Late 'A':** an order with no `'A'` within `--timeout` no longer holds its ladder level (the level is refilled), but it stays tracked. If its `'A'` arrives late, it is canceled at once (log 0x10 code 7, counted as `late-A`).
- **Rejected cancel:** a `'J'` `'R'` to a cancel means the order is gone. Any other `'J'` keeps the order, which is retried later. After 3 rejected cancels the order is left alone and reported.
- **Cleanup:** when the run ends (`--no-cleanup` skips this), every open order is canceled, including orders acked during cleanup, until nothing is open or nothing has progressed for max(2 s, 2 × `--timeout`). A cleanup that leaves orders open says how many and why (never acked, cancel unanswered, cancel rejected 3×), logs 0x30 code 10, and exits 1.

Options: `--syms 0,1` (0), `--mid T` (band middle), `--band-base T` (10000), `--spread T` (2), `--depth N` (5), `--size Q` (10; each order is random in size/2 .. 1.5·size), `--rate MSG/S` (100), `--duration S` (10), `--walk-hz F` (5), `--replace F` (1.0), `--seed N` (clock; see Determinism below), `-v` / `--verbose` (print every message). Flow trades as user 2 (source port 9002) unless `--user` is given.

Replay CSV:

- `t_us,O,side,sym,qty,price[,tif[,user[,token]]]` enters an order.
- `t_us,X,sym,REF` cancels. REF is an order ref, or `#N` for the order on line N of the same file (physical line number); if that order has no ref yet, the cancel is skipped and counted.

Events are sent at `t_us` after the start. Replay leaves orders resting unless `--cleanup` is given. Example (`test/replay-example.csv`):

    # comment lines and the header are skipped
    t_us,action
    0,O,B,0,10,10100
    1000,O,S,0,5,101.10,DAY
    2000,O,B,1,7,10050,0,1,777
    50000,X,0,#4
    60000,X,1,#5
    70000,O,B,0,2,10200,IOC

Line 6 cancels the sell entered on line 4 and line 7 the buy of line 5; the IOC on line 8 is matched or canceled by the exchange.

**Determinism.** With `--seed`, every random draw (mid walk, sizes, the replace choice) comes from the seed, and so do the tokens. A seeded run against an exchange that answers the same way in the same timing therefore repeats exactly. What stays nondeterministic is anything that depends on when responses arrive relative to the send schedule: a slot sees a level as empty or full, and an order as acked or not, according to the responses that have arrived by then, and a late `'A'` makes a zombie. On a busy host or a real network, two seeded runs agree on the random choices, but the message sequence can differ after the first such timing difference. For an exactly repeatable order stream, use `--replay`. Against a silent exchange (`oec-stub --no-respond`) every decision depends on the seed alone; regress case 9 checks exactly that.

**Don't reuse a seed while an earlier run's orders may still rest** (after `--no-cleanup` or an incomplete cleanup). The same seed gives the same tokens on the same session (source port 9000 + user), so the old orders' `'E'`/`'C'` would be counted as the new run's.

### md

Binds `--md-port` and decodes every MD datagram. It prints one line per message, or a live top-of-book screen with `--top`.

- **Sequence:** `seq` is the number of the first message. A forward jump is a gap: it is reported, logged (0x30 code 3) and makes the top of book unknown until the next `'Q'`. A `SNAPSHOT` datagram (the 1 ms heartbeat) carries the next number and doesn't consume it; its `'Q'`s refresh the top of book. Pass `--hb` to print snapshot lines.
- **Epoch:** an epoch change (CLEAR) resets all state and expects `seq` 1 next.
- Snapshots arrive every 1 ms even under traffic. Anything on the MD port that isn't `magic` MD / `version` 2 is dropped with a log record.
- **`--check`:** keeps an L3 book from `'A'`/`'E'`/`'X'` and checks every `'Q'` against it, and every snapshot `'Q'` against the last sequenced `'Q'`; this second check is skipped when the last sequenced datagram did not end with a `'Q'`, because an event may be split around the snapshot. The L3 check stops after a gap, and when the listener joins mid-stream (its first datagram is not seq 1), since orders added before that are unknown; it resumes at the next epoch. Start `oec md` before the exchange for a full check.

### Performance

What keeps flow at 20k msg/s and md without socket drops (zlab, 2026-11-30 analysis):

- **Threads.** For `flow`, `md` and `batch` the log file is written by a thread of its own: records are built and numbered as before, queued in a 32 MB ring, and copied to the file there, so a `write()` that blocks (page cache, ext4 journal commit) doesn't stall the socket loop. The ring never drops; if it fills, the logging thread waits. A failed write (disk full) is reported when it happens and at exit with the number of records lost, and the exit code is then 1 (the log is written with `write(2)`, so the count is exact). `buy`, `sell` and `cancel` write the log directly: setting up the ring costs ~30 ms, ten times such a command's run time. `md` also reads its socket in a thread of its own (`recvmmsg`, up to 32 datagrams per call, into a 17 MB ring of datagram slots, with the receive time and the drop count); the main thread checks, logs and prints from the ring. The log content is unchanged: the receive ts is still when oec read the datagram (one ts per `recvmmsg` batch), and md's error records about a datagram (gap, malformed, L3 mismatch, socket drop) carry that datagram's receive ts, not the later time the main thread got to it. md's 1 s stats record carries the receive ts of the next queued datagram while one is queued (everything it counts was received before), else the current time.
- **flow reads every slot.** Each slot reads whatever responses have arrived (`recvmmsg`), also when the send schedule is behind. Before, a flow that fell behind sent without reading: its ladder levels stayed blocked on unread `'A'`s, so it spun for up to 50 ms without sending or reading, and the responses aged in the socket (zlab 20k run: 974 such stalls, client latency p90 0.67 ms, p99 49 ms).
- **flow's slot is O(open orders).** A slot looks only at the orders not yet finished (about 2 × depth per symbol). Finished ones stay tracked until the 100 ms prune but aren't scanned, and the ladder is arithmetic, with no allocation. Before, each slot scanned every tracked order once per ladder level (~40 µs a slot on the VM): 10-11k msg/s was the ceiling.
- **`--cpu N`** pins the socket thread (flow's main thread, md's receiver) to CPU N and keeps oec's other threads off it. On zlab (6 cores, CPU n and n+6 are siblings) give flow and md separate physical cores, for example `--cpu 2` and `--cpu 3`, and leave 8 and 9 idle.
- **`--spin`** busy-polls the socket (non-blocking `recvmmsg` in a loop) instead of sleeping in `ppoll`: no wake-up latency and exact send pacing, at the cost of one core at 100%. Use it with `--cpu`.
- **Timer slack** is set to 1 µs (default 50 µs), so a `ppoll` timeout ends when asked: a 20k msg/s schedule has 50 µs slots.
- **Socket buffers.** oec asks for 4 MB (OE) and 8 MB (MD) receive buffers. Unprivileged, Linux silently caps `SO_RCVBUF` at `net.core.rmem_max`, 212992 on Ubuntu: 416 KB of kernel accounting. On zlab's CX3 at MTU 9000 each small datagram costs ~4 KB of it, so the MD socket holds ~100 datagrams, ~8 ms of MD at 13k datagrams/s (the 20k run lost 81 in a 14.6 ms stall). oec prints a warning when it got less than it asked for. To get the full size, a root on that host has to raise the cap, for example `sysctl -w net.core.rmem_max=16777216` (not persistent; ask the host's owner first).
- **md text output.** Without `--quiet` or `--top`, md prints every message (`oec md` at 15k msg/s: ~70 MB in 60 s). The log has every message anyway; use `--quiet` (or `--top`) above ~1k msg/s.

### log-dump

Reads 64-byte records from any component (oec, exlog, trlog) and merges them by timestamp; the sort is stable, so equal timestamps keep file and log order. `--offset NS` applies to the next file, because the component clocks are not synchronised. `--rel` prints seconds from the first record. With several files, each line is prefixed with `[file index]`. Each file's `log_seq` gaps are reported on stderr, since a gap means replay is not exact. A log appended by several runs restarts `log_seq` at 1 at each run; that is not counted as a gap. Give processes that run **at the same time** separate `--log` files: their record streams would interleave in a shared file and look like gaps.

## Log (component 3)

Every OE datagram sent or received is logged: a header record (kind 0x05, code 1 = in, 2 = out), followed by one record per message (0x02 OE out, 0x01 OE in), all with the same `dgram_id`. In `md`, every MD datagram is logged the same way (0x05, then 0x04 per message, snapshots included, about 5 records per ms when idle). `ts` is the client clock: `CLOCK_REALTIME` ns; the header carries its low 48 bits. `peer_ip` is the numeric IPv4 (10.30.0.1 = 0x0A1E0001). `port` is 0. On message copies, `aux` is 0, except on the first response to a request (`'A'`/`'J'` for `'O'`, `'C'`/`'J'` for `'X'`), where it is the latency in **ns** from sending the request (log-dump shows `lat N ns`).

Event codes:

| kind | code | meaning | w20 / w24 / aux / words |
|---|---|---|---|
| 0x10 | 1 | flow: mid move | sym / 0 / new mid / old mid |
| 0x10 | 2 | flow: enter | token / sym / mid / sym, side, price, qty |
| 0x10 | 3 | flow: cancel, off ladder | token / sym / ref / sym, side, price, leaves |
| 0x10 | 4 | flow: cancel/replace | as 3 |
| 0x10 | 5 | flow: cleanup | count, then one record per cancel as 3 |
| 0x10 | 6 | replay event sent | line / `'O'`,`'X'` / token or ref |
| 0x10 | 7 | flow: cancel of a late-acked order | as 3 |
| 0x20 | 1 | start | flow: nsyms / user / duration ms / mid, spread, depth, size, rate, seed; replay: events / 1; md: md port |
| 0x20 | 2 | stop | open orders / interrupted / skipped |
| 0x30 | 1 | timeout | token / 0 = order, 1 = cancel, 2 = replay ref missing / ref |
| 0x30 | 2 | socket error | errno / 0 send, 1 OE recv, 2 MD recv |
| 0x30 | 3 | MD gap | expected / 0 gap, 1 backwards, 2 joined mid-stream / lost / expected, got |
| 0x30 | 4 | malformed datagram | bytes / count / src ip / magic, version |
| 0x30 | 5 | MD epoch change | expected / old epoch / new epoch / old, new, seq |
| 0x30 | 6 | L3 / snapshot check mismatch | seq / sym / ref or 1 |
| 0x30 | 7 | unmatched OE response | type |
| 0x30 | 8 | OE response seq gap (the datagram is still processed) | expected / 0 / lost / expected, got, epoch |
| 0x30 | 9 | cancel rejected (not `'R'`), order kept | token / sym / rejects so far / reason, J symbol, ref |
| 0x30 | 10 | flow cleanup incomplete | open orders / 0 / 0 / never acked, cancel pending, rejected 3x, other |
| 0x30 | 11 | non-MD datagram on the MD port | bytes / count / src ip / magic, version |
| 0x30 | 12 | receive socket dropped datagrams (kernel, buffer full): OE session (flow, batch, orders) and md | new drops / 0 / total |
| 0x30 | 13 | duplicate OE response datagram dropped (1..1024 behind the expected seq) | expected / count / seq / header words |
| 0x30 | 14 | OE response seq restart (more than 1024 behind): resynced and processed | expected / count / seq / header words |
| 0x40 | 1 | flow stats (every --stats-ms) | open / 0 / elapsed ms / O, X, A, E, C, J, fill qty, timeouts |
| 0x40 | 2 | md stats (1 s, and final with w24 = 1) | next seq / 0 or 1 / 0 / dgrams, msgs, snapshots, gaps, lost, resets, malformed, mismatches |

## Status

- `test/regress.sh`: 30 cases against `oec-stub` (fault injection), all pass (2026-11-30). Cases 20-22 (log ring full, md drop records, seeded flow decisions) catch the five mutants that review of #69 found surviving (L1, L4, M3, F2, F3); case 21's three drop rounds and cases 23-25 (md event ts, log on /dev/full, batch end-of-run drops) catch review of #72's ten (E1-E3, W1/W3/W4, D1-D4); case 26 (flow end-of-run drops) catches review of #76's D5, and case 27 (md stats ts while md stalls in a draw) its stats-ts mutants.
- `test/e2e-exsim.sh EXSIM [OUT] [SECONDS]`: end to end against `exsim` (ku5p_exchange/model, tx-model e3bc3e6) on localhost ports 29000/29100. All 22 checks pass (2026-11-29, node 0):
  - every command: DAY rest, IOC full fill (no `'C'`), IOC partial (`'E'` then `'C'` `'I'`), rejects P/S/Q/H/W/R, cancel `'C'` `'U'`, halt/resume, batch, replay, and CLEAR (`'C'` `'K'` to the live session, MD epoch change);
  - flow for 60 s at 1000 msg/s on 4 symbols, with an IOC taker (user 3, 20/s): 30168 O and 29716 X at 994 msg/s, 1047 fills, 0 timeouts, nothing open after cleanup, exsim `live 0` and `drops 0`. The 3 `'J'` `'R'` were cancels racing a full fill;
  - `oec md --check` over the whole run: 142929 datagrams, 0 gaps, 0 L3 mismatches, 1 epoch change;
  - `log-dump` of the 4 client logs and `ex.log` merged: 1.9 M records, no log_seq gaps.
- Not deployed to zlab yet.
