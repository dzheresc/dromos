# k7_trader/model: C++ reference model of the strategy, and trsim

The fair-value strategy of `ku5p_exchange/doc/architecture.md` "k7_trader" as plain C++17 (STL only, no
threads, deterministic, time passed in). It is the golden model for the HLS `strategy` core and the core of
`trsim`, the trader as a UDP process.

| file | what |
|---|---|
| `strategy.h/.cpp` | `tr::Strategy` |
| `test_strategy.cpp` | directed unit tests |
| `fuzz_strategy.cpp` | randomized streams, checked against a shadow trader and invariants |
| `trsim.cpp` | the trader over UDP |

## Build and test

    cd k7_trader
    docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -v $PWD:/w -w /w/model hw-cxx:1 make test

## API

```cpp
tr::Strategy st;                                  // defaults: every symbol disabled, kill 0, user 100, rate 1/ms
tr::Output out;                                   // cleared by every call
st.on_param(tr::kPFv, sym, value, now_ns, out);   // param_wr: kPFv kPEdge kPClip kPMaxPos kPEnable (per symbol),
                                                  //           kPKill kPUser kPRate (global)
st.on_md(msg, {gap, epoch_change, snapshot}, now_ns, out);  // each MD message; the flags go with the first message
                                                  // of a datagram (the transport tracks seq and epoch)
st.on_oe(msg, now_ns, out);                       // each OE response
st.log_opts.copies = false;                       // leave the message copies to the logger tap (HLS comparison)
```

`out.orders` holds the IOC `'O'` messages to send. `out.log` holds the component-2 log records. The
transport fills in `log_seq`, `dgram_id` (the datagram's for message copies; for every other record the input
datagram being processed, 0 for a parameter write, as the K7 core wrapper does), the peer address and the
tick-to-trade `aux` of the OE-out copy.

## Rules

The exact rules, including the core interface, are in `ku5p_exchange/doc/architecture.md` "Strategy core:
interface and exact rules", decided 2026-11-29. In short:

- **Check order:** top unknown, kill, disabled (enable 0, clip 0, or timed out), outstanding, edge,
  position limit, rate, fired.
- **Rate:** fixed 1 ms rate windows, and rate 0 blocks.
- **Ack timeout:** `ack_timeout_us` (param 19, BAR0 E3C, default 1000 µs; 0 = never) disables the
  symbol until the next enable write. Late responses still move the position.
- **Realised edge:** per side, against the fv at order time.
- **Decision records (dedup):** a 0x10 record is written only when the order fires, or when the reason changed
  for that symbol. Every evaluation is counted in `stats().decisions[code]`. `log_opts.all_decisions`
  writes every record, as a test aid.

`on_word(msg, flags16, now, out, rx_ts)` takes the core's 16-bit input flags directly.
`on_word_tag(msg, tag, flags16, now, out)` takes the shell's raw 128-bit tag as a `tr::Tag128`, which holds
the contract layout: {rx_ts[63:0], peer_ip, peer_port, dgram_id}, MSB first, so `rx_ts` is tag[127:64].
Adapters should decode the tag with it rather than their own offsets. `out.aux[i]` is the
t2t start of order i (low 32 bits of `rx_ts`, or 0 for a parameter-triggered order).

## Log codes (core range 1..0xFF; 0x0100+ belong to the shell)

Component 2, `port` 0 (SFP A). Decision records are deduped (see Rules); byte 11 stays reserved (0), the side
is in `peer_port`'s high byte. Message copies: 0x04 MD in, 0x01 OE in, 0x02 OE out (with `aux` =
tick-to-trade). Headers: 0x05 code 1 in, 2 out.

| kind | code | name | peer_ip | peer_port | aux | byte 11 | msg |
|---|---|---|---|---|---|---|---|
| 0x10 | 1 | fired | fv | 'B'/'S' << 8 \| symbol | order qty | 0 | the order |
| 0x10 | 2 | edge not met | fv | symbol | 0 | 0 | the top used |
| 0x10 | 3 | position limit | fv | side << 8 \| symbol | 0 | 0 | the top used |
| 0x10 | 4 | rate limit | fv | side << 8 \| symbol | the qty it would have sent | 0 | the top used |
| 0x10 | 5 | order outstanding | fv | symbol | 0 | 0 | the top used |
| 0x10 | 6 | kill switch | fv | symbol | 0 | 0 | the top used |
| 0x10 | 7 | disabled (enable 0, clip 0, or timed out) | fv | symbol | 0 | 0 | the top used |
| 0x10 | 8 | top unknown | fv | symbol | 0 | 0 | 0 |
| 0x20 | 1 | parameter written | param id | symbol (0 for global) | value after clamping | | |
| 0x20 | 2 | tops unknown | | | 1 gap / 2 epoch / 3 both | | |
| 0x20 | 3 | position change | new position (s32) | symbol | fill qty | | the `'E'` |
| 0x20 | 4 | order done | token | symbol | filled qty | | the final response |
| 0x30 | 1 | unmatched OE response | token | symbol | | | the response |
| 0x30 | 2 | bad parameter (id or symbol) | param id | symbol | value | | |
| 0x30 | 3 | order timeout (symbol disabled until the next enable write) | token | symbol | filled qty so far | | |
| 0x30 | 4 | late response to the latest timed-out order of the symbol | token | symbol | fill qty (0 if not an `'E'`) | | the response |
| 0x30 | 5 | unmatched fill: an `'E'` for no known order (it still moves the position, at the current fv) | token | symbol | fill qty | | the `'E'` |
| 0x20 | 0x0100 | register write (shell / trsim) | BAR0 offset | | value | | |
| 0x20 | 0x0101 | MD epoch change (shell / trsim) | old epoch | | new epoch | | |
| 0x30 | 0x0110..0x0113, 0x0117 | transport drops (shell / trsim; same codes as the exchange: bad magic, version, length, count; socket) | peer | peer port | value | | first 32 bytes |
| 0x30 | 0x0118 | MD sequence gap (shell / trsim) | seq received | expected seq (low 16) | messages lost | | |
| 0x30 | 0x0119 | duplicate / replayed OE response datagram, dropped (shell / trsim) | seq received | expected seq (low 16) | count | | |
| 0x30 | 0x011A | OE response seq gap, still processed (shell / trsim) | seq received | expected seq (low 16) | messages missing | | |
| 0x30 | 0x011F | OE response seq restart (more than 1024 behind): resync, processed (shell / trsim) | seq received | expected seq (low 16) | count | | |
| 0x30 | 0x011B..0x011E | shell only: bad FCS, IP fragment, RX buffer full, kill-gate drop | | | | | |
| 0x40 | 1 | stats (trsim, every 100 ms) | OE datagrams in | drops | datagrams out | | u32: orders, fills, filled qty, rejects, gaps, epochs, timeouts, MD datagrams |
| 0x40 | 2 | decision counters (trsim, every 100 ms) | late responses | | unmatched | | u32: evaluations by reason 1..8 (fired, edge, position, rate, outstanding, kill, disabled, unknown) |

Parameter ids: 1 fv, 2 edge, 3 clip, 4 max_pos, 5 enable, 16 kill, 17 user, 18 rate, 19 ack_timeout_us. R3's shell
also logs 0x20/0x0100 register writes and 0x20/0x0101 MD epoch changes, and trsim does the same. Every
parameter goes through a register write with R3's map: E0C LOG_CTRL, E10 KILL, E14 USER, E18 RATE, E1C/E20
EX_MAC, E24 T2T_CTRL, E3C ACK_TIMEOUT, and per symbol E40 + 0x20·s + {0 fv, 4 edge, 8 clip, C max_pos, 10 enable}
(k7_trader/README.md, R3's shell). On the FPGA, a PCIe
write is also logged with its address (protocol.md).

Log volume: a decision record per `'Q'`, so a quiet book with the 1 ms snapshots gives 4 records/ms (about
256 KB/s). That is fine for trsim. On the FPGA's v1 PIO log it would fill the 4096-record FIFO in about 1 s,
so v1 may need the log-control enable bit for kind 0x10, or to skip decisions on unchanged snapshot tops.

## Checks

- `test_strategy`: 220 checks. They cover:
  - every decision code and the check order;
  - the edge boundaries (equal fires, one tick short doesn't), one-sided and empty books, and signed
    fv ± edge at both ends of u32;
  - clip (0 = disabled), position and max_pos lowering;
  - the rate window edges and `rate = 0`;
  - kill over outstanding and disabled;
  - gap and epoch (incl. a `'Q'` in the same datagram), and snapshots;
  - ack timeout (at, and one ns past, the limit; 0 = never; re-enable), late fills and the late final
    response;
  - `on_word` flag mapping and per-order aux;
  - decision dedup per symbol (fired always logged; repeated reasons counted only);
  - position from every fill (unmatched fills, an older timed-out order's fill, a fill without a side),
    and a final response 1 ns past the deadline being late;
  - unmatched responses, bad params, and log options.
- `fuzz_strategy`: a separately written shadow trader predicts every decision (code, side, qty), every
  order (side, price, qty, user, token), the positions and the realised edge.
  - Exchange side: it answers with `'J'`, or with `'A'`, partial fills and `'C'`, after random delays.
    Some answers come after the timeout, some never come, and the ack timeout is written as 0, 50,
    200, 1000, 5000, 20000 or 100000 µs.
  - Invariants:
    - |pos| ≤ max_pos, plus any late-fill qty, which the spec accepts after a timeout and re-enable;
    - with `-shrink 1`, a buy never ends above +max_pos and a sell never below −max_pos;
    - one outstanding order per symbol;
    - nothing fires on an unknown top, under kill, or when disabled/timed out;
    - orders per window ≤ rate;
    - every evaluation counted, and a 0x10 record exactly when the order fires or the reason changed.
- Results (zlab, native g++ 13): 4 seeds × 10M events (2 without and 2 with `-shrink`) PASS, with about 2.7M orders,
  375k timeouts and 2.5M late/unmatched fill qty checked exactly. Kill and disabled are now about a quarter of the
  evaluations (the fuzz operator re-enables timed-out symbols soon).
- Mutation check: 21 strategy mutations (incl. the timeout boundary, the timeout latch, late fills,
  clip 0); every one is caught by the unit tests, and all but the timeout boundary by the fuzz.

## trsim

    build/trsim [--host IP] [--port 9000] [--bind IP] [--src-port 9200] [--md-bind IP:PORT]
                [--log FILE | --no-log] [--user N] [--rate N] [--ack-timeout US] [--kill]
                [--sym S:fv=F,edge=E,clip=C,max_pos=M,enable=0|1]... [--stats-ms 100] [-v] [--quiet]

- Defaults: exchange 127.0.0.1:9000, OE from 127.0.0.1:9200, MD on 127.0.0.1:9100, log
  `trsim-<date>.log` (appended).
- stdin commands:
  - `w OFFSET VALUE` is a BAR0 register write. It is logged as 0x20/0x0100 and then applied;
    LOG_CTRL takes effect before it is logged. RO and reserved offsets are ignored and not logged.
  - Shorthands for those writes: `fv S V`, `edge S V`, `clip S V`, `maxpos S V`, `enable S 0|1`,
    `kill 0|1`, `user N`, `rate N`, `acktimeout US`. The command-line params are register writes too.
  - Also `stats` and `quit`.
- It sends a `count = 0` OE heartbeat at start (to create the session), then one IOC per datagram.
- MD receive follows protocol.md: magic/version/count/length validation; an epoch change → tops
  unknown, expect seq 1; a seq gap → tops unknown plus a 0x30/0x0118 record; an epoch change also logs 0x20/0x0101; `SNAPSHOT` datagrams don't
  advance seq, and a snapshot whose seq is above the expected one is a gap.
- OE responses follow protocol.md "Received OE responses": the per-session response seq is tracked
  (and reset on an epoch change). A datagram behind it is a duplicate or replay: it is dropped and
  logged 0x30/0x0119, so a fill can't count twice. One ahead of it is a gap: logged 0x30/0x011A, then
  processed. More than 1024 behind, or back at seq 1 while behind with a new header ts48, is an exchange restart:
  logged 0x30/0x011F, resynced, processed. Seq 1 with the stored ts48 is a duplicate.
  `test_trsim.sh` checks every case.
- R3's shell keeps pos/edge registers at F80/F90/FB0 and a 32-bin t2t histogram at F00–F7C. Those are read
  only, and trsim's register writes don't touch them.
- Tick-to-trade is ns from MD datagram receive to order send (software has no cycles), in `aux` of the
  OE-out copy.
- On one host with `oec md`, give exsim two `--md-dest` (9100 for `oec md`, 9101 for `trsim --md-bind
  127.0.0.1:9101`).

End-to-end on localhost (2026-11-29), all four in one container on node 1:

- **Setup:** exsim, `oec flow --syms 0,1 --rate 500` (resting ladder around mid ≈ 12048), trsim with
  sym 0 fv 12060 / sym 1 fv 12035 (edge 2, clip 5, max_pos 30, rate 2/ms, ack timeout 1000 µs), and
  `oec md --check`, started before the others so that its L3 check sees seq 1.
- **Trading:** trsim bought sym 0's mispriced asks up to +30, then stopped (position limit), and sold
  sym 1's bids down to −30. After `maxpos 0 40` on stdin it bought 10 more. Under `kill 1` (1.5 s) it
  made about 6100 kill decisions and no orders. `clip 1 0` disabled sym 1. In total: 16-18 orders, all
  filled, with positive realised edge, and no timeouts.
- **Checks:** a log checker over trsim's ~100k records found no invariant violation (positions, one
  outstanding order, rate, kill). `oec md`: 0 gaps, 0 L3 mismatches. `oec log-dump` merged the
  exsim, flow, md and trsim logs (rc 0).
