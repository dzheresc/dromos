# Trading sim: architecture and plan

Three new projects, each a self-contained folder in HW (protocol: `doc/protocol.md`):

| folder | runs on | what |
|---|---|---|
| `ku5p_exchange` | KU5P card in oldgamer | order ingestion, order books, matching engine, market data publisher, event log over PCIe |
| `k7_trader` | K7 card in oldgamer | fair-value arbitrage market taker, event log over PCIe |
| `order_client` | zlab (Linux C++) | `oec` CLI: single orders, CSV batches, flow mode (liquidity), log decode and merge |

```
 zlab (order_client)            KU5P (ku5p_exchange)                 K7 (k7_trader)
 ens6 10.30.0.2  <-- lane 2 -->  10.30.0.1   OE :9000 / MD :9100
                                10.20.0.2   <-- lane 1 / SFP A -->  10.20.0.1
                                  MD :9100 ----------------------->  feed handler -> strategy
                                  OE :9000 <-----------------------  order gen (IOC)
 oldgamer PCIe: exlog / exctl (KU5P BAR0)          trlog / trctl (K7 BAR0)
```

## Common FPGA structure (both cards)

- **RTL (Verilog, from ku5p_10g / k7_link):** GT + 10GBASE-R PCS + verilog-ethernet 10G MAC,
  64-bit AXIS at 156.25 MHz; ARP / ping / UDP echo kept; a small **UDP/IP front end** that checks
  magic, version and length, splits datagrams into 32-byte messages (4 beats) and tags each with
  `{port, peer ip, peer udp port, rx ts}`; a **UDP/IP back end** that packs outgoing messages into
  datagrams (header + up to 40 messages, flushed at the end of each input event or after a short
  timeout) and builds Ethernet/IP/UDP headers; PCIe BAR0 registers (ku5p_pcie / k7_cap base,
  flash programmer and REBOOT **unchanged**); the event logger (FIFO v1, DMA v2).
- **HLS (Vitis HLS 2024.2, C++):** the message-level cores, with `hls::stream` of 256-bit messages
  plus a tag sideband in and out, `ap_ctrl_none` free-running, 156.25 MHz target (6.4 ns).
- **C++ reference model** (`ku5p_exchange/model/`): the matching engine as plain C++, used as the
  HLS testbench golden model, inside `exsim` (a UDP software exchange for testing `oec` and the
  trader logic without hardware), and to check FPGA logs offline.

## ku5p_exchange

- HLS `match_engine`: per-symbol books with price levels as an array over the 4096-tick band
  (head/tail of a FIFO list per level, total qty per level, best bid/ask indices) and an order
  table (≥ 16384 entries, URAM) linked per level; a free list for order slots. Processes one input
  message at a time to completion (walks levels for aggressive orders), emits OE responses to the
  originating session and MD messages, and a log record for each.
- Market data is replicated by RTL to every enabled destination (lane 1 → K7, lane 2 → zlab).
- The session table (16 entries, key lane/ip/port, plus MAC) is in the RTL front end; the engine
  sees a 4-bit session index in the input tag and returns it on OE outputs.
- PCIe registers: per-symbol band base / halt, `CLEAR`, MD destinations (ip/mac/port per lane),
  counters, log FIFO / DMA, VERSION, FEAT.
- Must keep ku5p_pcie's PCIe endpoint, flash SPI and REBOOT working. (Update 2026-12-01: the KU5P has had a JTAG
  cable since 2026-11-30, so a bad image is recovered over JTAG. MultiBoot was shelved, and the exchange is in flash
  as a single image at 0. The gates below are the original plan.) Originally the KU5P had **no JTAG**, so a
  bad image could only be recovered with a cable on J4. Gates before any exchange image is flashed:
  1. **Bitstream compression + MultiBoot layout** (golden ku5p_10g/ku5p_pcie image at 0, the exchange
     in the upper half, fallback to golden on a configuration error): the 16 MB flash cannot hold two
     uncompressed images. This is its own task, done and tested with known images first.
  2. ku5p_pcie's `tb` / `tb_reboot` simulations rerun against the exchange's BAR0 decode.
  3. A current flash backup (2026-11-29: oldgamer `~/ku5p_flash_backup_ku5p10g_v3_2026-11-29.bin`).
- Logging: the RTL logger taps the engine's input and output streams at the engine boundary (so
  log order = processing order); the HLS core emits only decision / state records itself.

## k7_trader (fair-value arbitrage)

- Inputs: MD `'Q'` top of book per symbol (the other MD messages are logged and otherwise
  ignored in v1), OE responses to its own orders, and parameters from PCIe.
- Per symbol parameters: `fv` (ticks), `edge` (ticks), `clip` (max qty per order), `max_pos`
  (|position| limit), `enable`. Global: `kill`, `user` id (default 100), max orders per ms.
- The last `'Q'` per symbol is marked **unknown** on an MD sequence gap or an epoch change, and
  nothing fires for that symbol until a fresh `'Q'` (sequenced or from the 1 ms snapshot).
- Rule, evaluated on every `'Q'` and on every `fv`/parameter write (against the last known `'Q'`):
  - ask valid and `ask_px <= fv - edge` and `pos + q <= max_pos` → **IOC buy** `q = min(ask_qty, clip, max_pos - pos)` at `ask_px`;
  - bid valid and `bid_px >= fv + edge` and `pos - q >= -max_pos` → **IOC sell** `q = min(bid_qty, clip, max_pos + pos)` at `bid_px`;
  - at most **one outstanding order per symbol** (until its final `'C'`/`'J'` or a full fill), plus
    the rate limit and the kill switch.
- Position from `'E'` responses. Counters: orders, fills, filled qty, rejects, position, realised
  edge per side, MD seq gaps; **tick-to-trade** latency (MD datagram first beat
  in → order first beat out, in cycles) per order in the log and as a min/max/histogram register set.

### Strategy core: interface and exact rules (bit-exact against `k7_trader/model`)

- **Core interface** (the RTL shell is R3's):
  - in: `msg[255:0]`, `tag[127:0]` = `{rx_ts_cycles[63:0], peer_ip[31:0], peer_port[15:0], dgram_id[15:0]}`,
    `flags[15:0]` = `[0]` MD (else OE), `[1]` first in datagram, `[2]` last, `[3]` seq gap before this
    datagram, `[4]` epoch change, `[5]` snapshot, `[15:8]` epoch. The shell tracks MD seq/epoch and
    validates datagrams; the gap/epoch flags come with the first message of a datagram.
  - out: order `msg[255:0]` + `aux[31:0]` = the tick-to-trade start (low 32 bits of the triggering
    input's `rx_ts_cycles`; 0 when a parameter write fired it).
  - out: 512-bit log records; the core sets kind/code/words, the shell fills `ts`, `log_seq`,
    `component` and the message copies.
  - time: `now_ns` (u64), the shell's free-running counter in ns (`cycles · 32 / 5`, truncated, as in
    protocol.md), and `now_ms = floor(now_ns / 10^6)`. Both are latched **once per input message and
    once per parameter write**; every time rule (rate windows, ack timeout) uses that latched value.
    The C++ model takes it as its `now` argument, so a TB passes the model the same value.
  - params: a stream of writes `{id, sym, value}` (id: 1 fv, 2 edge, 3 clip, 4 max_pos, 5 enable with
    sym 0..3; 16 kill, 17 user, 18 rate, 19 ack_timeout_us, global), one per BAR0 write (register map:
    `k7_trader/README.md`; the same ids in R3's shell); the core keeps its own copy of the values.
  - exports: `pos[s]` (s32) and `edge_buy[s]` / `edge_sell[s]` (s64), read by the shell's counters.
- **Triggers:** every `'Q'` (sequenced or snapshot) evaluates its symbol; a per-symbol parameter write
  evaluates that symbol, a global write every symbol in ascending order. An order completing does not
  trigger an evaluation (the next snapshot does, within 1 ms).
- **Tops:** unknown at reset; a gap or epoch flag makes every top unknown before that datagram's
  messages apply; a `'Q'` makes its symbol's top known. Position and the outstanding order survive gaps
  and epochs.
- **Evaluation**, one decision record per evaluation, first failing check wins:
  1. top unknown, 2. kill, 3. disabled (`enable` = 0, `clip` = 0, or the symbol timed out),
  4. order outstanding, 5. edge not met, 6. position limit (`q ≤ 0`), 7. rate limit, 8. fired.
  Edge: buy if ask valid and `ask_px ≤ fv − edge`, else sell if bid valid and `bid_px ≥ fv + edge`
  (signed 64-bit arithmetic, buy first). `q = min(touch qty, clip, max_pos − pos)` for a buy,
  `min(touch qty, clip, max_pos + pos)` for a sell; the order is an IOC at the touch price.
- **Rate:** fixed 1 ms windows of `now_ms`, at most `rate` orders per window; `rate` = 0 blocks
  everything; reset value 1. The window counter advances only when an order fires.
- **Outstanding order:** at most one per symbol, from the order until its `'C'`, its `'J'` or an `'E'`
  with leaves 0. Responses are matched by (symbol, token); the token is a counter from 1 (wrapping
  past 0). Anything else is logged (0x30 "unmatched") and ignored.
- **Ack timeout:** at the start of every input (message or parameter write), **before** it is applied,
  each outstanding order with `now_ns − sent_ns > ack_timeout_us · 1000` (strict; `ack_timeout_us`
  reset 1000, 0 = no timeout) is timed out: the outstanding state is cleared, 0x30 "order timeout" is
  logged, and the symbol counts as **disabled** until the operator's next `enable` write for it (the core
  can't write the register; it keeps a timed-out latch that the write of `enable` clears, whatever its
  value). So a response that arrives after the deadline is late, and a write of `ack_timeout_us` is
  checked against the **old** value before it applies. The 1 ms snapshots bound the delay. The latest
  timed-out order per symbol is remembered: its later responses are logged 0x30 "late response" and
  its final response ends it.
- **Position and edge come from fills:** every `'E'` the trader receives (on its session, symbol <
  NSYM) moves the position (+ buy, − sell) and the realised edge, whatever the outstanding/timeout
  state; token matching only drives the outstanding-order state machine. The side and `fv` are those
  of the order the `'E'` belongs to (outstanding, or the latest timed-out one); an `'E'` that matches
  neither uses its own side field and the current `fv`, and also logs 0x30 "unmatched fill" (an
  `'E'` whose side is not B/S logs that and moves nothing). `edge_buy` / `edge_sell` are s64 accumulators
  that wrap (two's complement); they are diagnostics, not limits. Realised edge is kept per side, positive =
  good: buy `(fv − px)·q`, sell `(px − fv)·q`. The user id in a response is not checked (the shell only
  delivers the trader's own session).
- **Defaults after reset:** every symbol disabled, `fv`/`edge`/`clip`/`max_pos` 0, `kill` 0, `user`
  100, `rate` 1, `ack_timeout_us` 1000. `clip` is clamped to 2^20−1, `max_pos` to 2^31−1.
- **Decision record layout:** `peer_ip` = fv, `peer_port` = side << 8 | symbol (side `'B'`/`'S'`, 0
  when no side was considered), `aux` = order qty (fired, rate limit) or 0, `msg` = the order (fired)
  or the top used; byte 11 stays reserved.
- **Decision records (dedup):** every evaluation updates a per-reason counter; a 0x10 record is
  written only when the order **fires**, or when the reason differs from the last reason logged for
  that symbol (a steady "edge not met" on every snapshot logs once). The per-reason counters go in the
  100 ms stats snapshot (kind 0x40). Kind 0x10 also has its own `LOG_CTRL` enable bit (bit 5).
- Log codes (core range 1..0xFF): `k7_trader/model/README.md`.
- HLS `strategy` core; RTL as for the exchange (from k7_link, PCIe Gen2 x4 from k7_cap).
- The K7 card is shared with the R3 session (work-3-e5): warn it before any JTAG load / reflash.

## order_client (`oec`, C++17, runs on zlab)

- `oec buy|sell SYM QTY@PRICE [--ioc] [--user N] [--token T]`, `oec cancel SYM REF`,
  `oec batch file.csv` (side,symbol,qty,price,tif[,user,token] per line), printing every response.
- `oec flow`: liquidity for the bot. Rests DAY orders on both sides around a drifting mid
  (random walk, configurable spread, depth, size, rate, seed) and cancels / replaces them; or
  `--replay file.csv` with timestamps. This is what the bot trades against.
- `oec md`: listen to the market data copy on zlab, print decoded messages / a live top of book,
  detect sequence gaps.
- `oec log-dump`: decode and merge 64-byte log records (its own, `exlog`'s, `trlog`'s).
- Logs everything it sends and receives (`--log`).
- Target: talks to `exsim` on localhost first, then to the KU5P over `ens6`.

## Phases

1. **Spec** (this PR): protocol, header, architecture, folder skeletons.
2. **Software first**: `model/` + `exsim` (exchange in software), `oec` against `exsim`, a software
   model of the strategy; end-to-end on localhost with full logs.
3. **HLS cores**: `match_engine` and `strategy` in csim/cosim against the model (randomised order
   streams, millions of messages in csim), then synthesised at 156.25 MHz.
4. **RTL integration and simulation**: UDP front/back ends + HLS IP + logger in each design;
   xsim of whole designs with the existing MAC testbenches; builds with timing met.
5. **Bench**: K7 JTAG load (volatile), KU5P flash with backup; `oec` ↔ exchange, then bot live;
   latency measurements from the logs.
