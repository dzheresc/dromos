# Trading sim protocol (version 2, spec rev 3)

Canonical spec for `ku5p_exchange`, `k7_trader` and `order_client`. The C++ definitions are in
`ku5p_exchange/include/trading_proto.h`. `k7_trader/include/` and `order_client/include/` hold
byte-identical copies (folders stay self-contained); each README records the sha256 of its copy,
and a PR that changes one copy must change all three.

## Conventions
- Transport: UDP/IPv4 over 10GBASE-R, no IP fragmentation, MTU 1500. Checksum 0 on transmit.
- **Little-endian** for all multi-byte fields.
- Every datagram is a **16-byte header** followed by `count` **32-byte messages** (max 40 per
  datagram). Fixed sizes keep the FPGA parsers to "4 beats of 64 bits per message".
- Prices are `u32` ticks (tick size is a display convention, default 0.01). Quantities are `u32`,
  valid range `1 .. 2^20-1` (1048575) per order; totals (level, top of book) are kept wider inside the
  exchange and **saturate** at `2^32-1` on the wire. Symbols are `u16` ids `0..NSYM-1` (v1: `NSYM = 4`).
- Reserved bytes are sent as 0 and ignored on receive.
- Timestamps are nanoseconds since the sending FPGA's last reset (from its own free-running
  cycle counter of **156.25 M counted edges per second**: `ns = cycles * 32 / 5`, truncated. On the
  K7 the core clock is a BUFGCE-gated 161.13 MHz (32 of 33 edges), so timing closes at 6.206 ns and
  HLS cores for the K7 target 6.2 ns; the counter counts the gated edges, so the formula holds; **not** reset by `CLEAR`; the two FPGAs
  are not synchronised). `order_client` and `exsim` use `CLOCK_REALTIME` ns. Message fields are
  `u64`; the datagram header carries the low 48 bits.
- HLS code must not use the packed structs or `union Msg` of `trading_proto.h` (host-only); it uses
  `ap_uint<256>` messages with the same byte offsets (byte `i` = bits `8i+7 .. 8i`).
- IPv4 addresses in log records and registers are the numeric value stored little-endian
  (10.30.0.1 = `0x0A1E0001`).

## Network map (lab, see ku5p_10g/README.md in dzheresc/HW)

| link | exchange side | peer | carries |
|---|---|---|---|
| KU5P lane 1 ↔ K7 SFP A | 10.20.0.2 | k7_trader 10.20.0.1 | market data → bot, bot orders ↔ exchange |
| KU5P lane 2 ↔ zlab `ens6` | 10.30.0.1 | order_client 10.30.0.2 | client orders ↔ exchange, market data copy |
| K7 SFP B ↔ zlab `ens6d1` | — | 10.10.0.1 (bot) / 10.10.0.2 (zlab) | bot monitoring copy (optional, v2) |

UDP ports: **9000** order entry (exchange listens; responses go back to the request's source IP and
port), **9100** market data (exchange sends to each configured destination, same sequence numbers on
every copy). ARP/ping/UDP-echo port 7 keep working on all ports as in ku5p_10g / k7_link.

## Datagram header (16 bytes)

| off | size | field | notes |
|---|---|---|---|
| 0 | 2 | magic | `0x454F` "OE" for order entry (both directions), `0x444D` "MD" for market data |
| 2 | 1 | count | number of 32-byte messages that follow, 0..40 |
| 3 | 1 | version | 2 (rev 1 drafts used 1; a peer with another version is dropped by validation) |
| 4 | 4 | seq | see below |
| 8 | 1 | epoch | exchange epoch: 1 after reset, +1 (wrapping 255 → 1) at every `CLEAR`; 0 in client→exchange datagrams |
| 9 | 1 | flags | bit 0 `SNAPSHOT` (MD: this datagram is a heartbeat/snapshot, its messages are not sequenced) |
| 10 | 6 | ts | low 48 bits of the sender timestamp (ns) when the datagram was built |

`seq`:
- **OE client → exchange:** the client's own counter (only logged).
- **OE exchange → client:** per-session message counter of the first message in the datagram
  (the first response message of a session in an epoch is 1; `'J'` counts like any message).
- **MD:** sequence number of the first message (messages are numbered consecutively, the first
  after reset or `CLEAR` is 1). In a `SNAPSHOT` datagram: the next sequence number to be used.

## Order entry: client → exchange

### `'O'` Enter order
| off | size | field |
|---|---|---|
| 0 | 1 | type `'O'` (0x4F) |
| 1 | 1 | side `'B'` / `'S'` |
| 2 | 1 | tif: 0 = DAY (rest the remainder), 1 = IOC (cancel the remainder) |
| 3 | 1 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | user id (convention: 1..99 people / client tools, 100..109 bots; not checked) |
| 8 | 4 | token (client's id for this order, echoed in every response) |
| 12 | 4 | limit price |
| 16 | 4 | qty |
| 20 | 12 | reserved |

### `'X'` Cancel order
| off | size | field |
|---|---|---|
| 0 | 1 | type `'X'` (0x58) |
| 1 | 3 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | user id (must own the order) |
| 8 | 4 | token (echoed) |
| 12 | 4 | reserved |
| 16 | 4 | order ref (from the `'A'` response) |
| 20 | 12 | reserved |

## Order entry: exchange → client

- Every `'O'` gets exactly one `'A'` or `'J'`, then zero or more `'E'`. An IOC gets a final `'C'`
  (reason `'I'`) **only if leaves > 0** after matching; a fully filled order gets no `'C'`.
- Every `'X'` gets a `'C'` (reason `'U'`, `qty` = leaves at that moment) or a `'J'`. An order that is
  already fully filled (or canceled) no longer exists: `'J'` `'R'`.
- Order of OE responses produced by one input message: `'A'`/`'J'` of the input order first; then for
  each fill, in matching order, the `'E'` to the resting order's session (liquidity `'A'`), then the
  `'E'` to the aggressor (`'R'`); then the aggressor's `'C'` `'I'` if any. `'A'`, `'E'` and `'C'` `'I'`/`'K'`
  go to the session that entered that order; a `'C'` `'U'` and every `'J'` go to the session that
  sent the message being answered (for a cancel from another session of the same user, the original
  session gets nothing). Order is guaranteed **per symbol and per token** on a session: responses
  for one symbol leave in the order the exchange processed that symbol's inputs, and a token's own
  responses keep the order above (`'A'`/`'J'` first, then its `'E'`s, then its final `'C'`). Responses
  for **different symbols may interleave in any order** on one session (user decision 2026-12-05:
  per-symbol match engines may answer them independently). The session's datagram `seq`
  is still contiguous: it is assigned at send. There is no ordering between different sessions, or
  between OE and MD. MD stays in MD `seq` order per lane, with each symbol's book updates in order.
  simcheck checks this per (session, symbol, token) ("OE token order", "OE symbol order"); tb_model
  compares per port and symbol.
- **Tokens must be unique per session** (OUCH style): every `'O'` and `'X'` a session sends carries a
  token it has not used before (`oec` and the K7 count up; the K7 restarts at 1 after a shell reset,
  so a reused token only follows that token's final response). The per-token guarantee holds for
  well-formed traffic. Every response is in its **own symbol field's** order: a `'J'` `'S'` (bad
  symbol, answered by engine 0, which owns no invalid symbol) and a `'J'` `'R'` (from the engine of the
  `'X'`'s own symbol, also when the ref belongs to another engine's order) stay in order for the
  symbol they carry; a `'J'` `'R'` can only be out of order relative to the ORDER's symbol / engine,
  when the `'X'` carried a different symbol. **Exception:** a `'J'` `'T'` (unknown message type: its
  symbol field means nothing) may cross any symbol's responses on the session, including those of a
  reused token.

### `'A'` Accepted
| off | size | field |
|---|---|---|
| 0 | 1 | `'A'` |
| 1 | 1 | side |
| 2 | 1 | tif |
| 3 | 1 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | user |
| 8 | 4 | token |
| 12 | 4 | price |
| 16 | 4 | qty (as entered) |
| 20 | 4 | order ref (exchange-wide unique, also used in market data) |
| 24 | 8 | ts: exchange timestamp when the order was accepted |

### `'E'` Executed (one per fill of this user's order)
| off | size | field |
|---|---|---|
| 0 | 1 | `'E'` |
| 1 | 1 | side of this user's order |
| 2 | 1 | liquidity: `'A'` added (was resting), `'R'` removed (was aggressor) |
| 3 | 1 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | user |
| 8 | 4 | token |
| 12 | 4 | exec price (always the resting order's price) |
| 16 | 4 | exec qty |
| 20 | 4 | order ref |
| 24 | 4 | match id (exchange-wide, same in the MD `'E'`) |
| 28 | 4 | leaves qty (still open after this fill) |

### `'C'` Canceled (token: the `'X'`'s token for reason `'U'`, the order's own token for `'I'`/`'K'`)
| off | size | field |
|---|---|---|
| 0 | 1 | `'C'` |
| 1 | 1 | reason: `'U'` user cancel, `'I'` IOC remainder, `'K'` killed by operator (CLEAR); `'V'` is never on the wire: the K7 trader's shell makes it for its own core when an order was dropped or killed by FCS speculation (k7_trader/README.md), logged as OE in under a header record of kind 0x05 code 3 |
| 2 | 2 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | user |
| 8 | 4 | token |
| 12 | 4 | reserved |
| 16 | 4 | canceled qty |
| 20 | 4 | order ref |
| 24 | 8 | ts |

### `'J'` Rejected
| off | size | field |
|---|---|---|
| 0 | 1 | `'J'` |
| 1 | 1 | reason: `'S'` bad symbol, `'P'` price outside the symbol's band, `'Q'` qty 0 or > 2^20-1, `'D'` bad side/tif, `'F'` book full, `'R'` unknown order ref, `'W'` not the owner, `'H'` symbol halted, `'T'` unknown message type |
| 2 | 1 | type of the rejected message (`'O'` / `'X'` / other) |
| 3 | 1 | reserved |
| 4 | 2 | symbol (as received) |
| 6 | 2 | user (as received) |
| 8 | 4 | token (as received) |
| 12 | 12 | reserved |
| 24 | 8 | ts |

## Market data: exchange → feed (port 9100)

- Per input message, MD is: one `'E'` per fill (matching order), then `'A'` if a remainder rests,
  or `'X'` for a cancel; then **one `'Q'` last**, if any of `flags`, `bid_px`, `bid_qty`, `ask_px`,
  `ask_qty` of that symbol differs from before the message (a qty change at the best level counts).
  An empty side has price and qty 0 and its valid bit clear.
- An event's MD is packed into as few datagrams as possible (≤ 40 messages each); if it needs more,
  the `'Q'` is in the last one. A datagram never mixes two epochs.
- **Heartbeat / snapshot:** every 1 ms, **whether or not other MD is flowing**, the exchange sends
  to every destination a `SNAPSHOT` datagram holding one `'Q'` per symbol (`count = NSYM`), with
  `seq` = next sequence number (not consumed). Its `'Q'`s are the current top of book.
- Consumers that only need the top of book (k7_trader v1) can ignore everything except `'Q'`.
  A consumer must treat its top of book as **unknown** after a sequence gap or an epoch change,
  until the next `'Q'` for that symbol (sequenced or snapshot).

### `'A'` Add order (an order now rests in the book)
| off | size | field |
|---|---|---|
| 0 | 1 | `'A'` |
| 1 | 1 | side |
| 2 | 2 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | reserved (the user id is not published) |
| 8 | 4 | order ref |
| 12 | 4 | price |
| 16 | 4 | qty resting |
| 20 | 4 | reserved |
| 24 | 8 | ts |

### `'E'` Order executed (a resting order was hit)
| off | size | field |
|---|---|---|
| 0 | 1 | `'E'` |
| 1 | 1 | side of the resting order |
| 2 | 2 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | reserved |
| 8 | 4 | order ref (resting) |
| 12 | 4 | exec price |
| 16 | 4 | exec qty |
| 20 | 4 | match id |
| 24 | 8 | ts |

### `'X'` Order reduced or deleted
| off | size | field |
|---|---|---|
| 0 | 1 | `'X'` |
| 1 | 1 | side |
| 2 | 2 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | reserved |
| 8 | 4 | order ref |
| 12 | 4 | canceled qty |
| 16 | 4 | remaining qty (0 = order removed from the book) |
| 20 | 4 | reserved |
| 24 | 8 | ts |

(A fill that empties a resting order is only an `'E'`; consumers remove the order when the
cumulative executed qty reaches its qty. `'X'` is for cancels; in v1 there is no modify, so
`remaining` is always 0.)

### `'Q'` Top of book
| off | size | field |
|---|---|---|
| 0 | 1 | `'Q'` |
| 1 | 1 | flags: bit 0 bid valid, bit 1 ask valid |
| 2 | 2 | reserved |
| 4 | 2 | symbol |
| 6 | 2 | reserved |
| 8 | 4 | best bid price |
| 12 | 4 | total qty at best bid |
| 16 | 4 | best ask price |
| 20 | 4 | total qty at best ask |
| 24 | 8 | ts |

### Message layout constraints (KU5P ex_tx relies on them)

The exchange's TX path (`ex_tx`, since 0x00100015) stores a message's first 8 bytes with some bits forced to 0, so
synthesis can prune them. Every message type must keep them 0, or its frames are silently corrupted on the wire (a
simulation check in `ex_tx` reports a violation):
- OE responses (`'A' 'E' 'C' 'J'`): type code bits 4-5 = 0 (type codes `0x40`-`0x4F`; a new OE type `>= 0x50` would
  break this), and byte 3 (reserved) = 0;
- MD messages (`'A' 'E' 'X' 'Q'`): type code bits 1 and 5 = 0, and bytes 2-3 and 6-7 (reserved) = 0.

## Matching rules (exchange)
- One book per symbol, **price-time priority**. A buy matches asks priced ≤ its limit, best price
  first, oldest first within a price; a sell matches bids ≥ its limit. Every fill is at the resting
  order's price. Self-matching is allowed (it's a sim). No market orders (send IOC at an extreme price).
- Each symbol has a price band `[base, base + 4095]` ticks (PCIe; default base 10000). Price 0 is
  allowed if it is in the band. Changing `base` is only applied while both books of the symbol are
  empty and `base + 4095 ≤ 2^32-1`; otherwise it is ignored and logged (kind 0x30).
- A halted symbol rejects new orders with `'H'`, still accepts cancels, and still sends `'Q'`.
- Band, halt, `CLEAR` and the 1 ms snapshot reach the engine as CTRL messages in its input stream,
  ordered with the orders (encoding: `ku5p_exchange/hls/match_engine/README.md`). In a halt CTRL,
  any nonzero halt byte means halted, 0 means running. A band base with `base + 4095 > 2^32-1` is
  ignored and logged like a write on a non-empty book.

### Validation order (bit-exact: the first failing check wins)
- `'O'`: `T` (unknown type) → `S` (symbol ≥ NSYM) → `D` (side not B/S or tif not 0/1) →
  `Q` (qty 0 or > 2^20-1) → `H` (halted) → `P` (price outside band) → `F` (no free order slot).
- `'X'`: `S` → `R` (ref not live, or its symbol ≠ the `'X'` symbol) → `W` (user ≠ owner).
- User ids are not checked. A `'J'` consumes no order ref, match id or slot.

### Order refs, slots and match ids (bit-exact)
- Book capacity is **16384 order slots** shared by all symbols. Every `'O'` that passes the checks
  above takes a slot at arrival, IOC included, so `'F'` is decided before matching; the slot is
  freed when the order is fully filled, canceled or the IOC remainder is canceled.
- Release order within one input message: each resting order's slot is released when a fill empties
  it, in matching order; the aggressor's slot is released after matching (its IOC remainder
  canceled, or fully filled). So when one fill empties both orders, the aggressor's slot is on top of
  the LIFO and is the next one allocated.
- Slot allocation: a LIFO free list of released slots; when it is empty, the next never-used slot
  (0, 1, 2, …). Each slot has a generation counter (18 bits) that is incremented on **every**
  allocation of that slot (first allocation after power-up / configuration = 1, wrapping 2^18-1 → 1;
  a logic reset without reconfiguration may continue the generations) and is **not** reset by
  `CLEAR`, so refs stay unique across epochs. Bit-exact model comparisons start from the power-up state. **order ref = generation << 14 | slot**
  (never 0). Refs are opaque to clients.
- Match id: +1 per fill, starting at 1 in each epoch.
- **Per-symbol match engines (from the symeng image, ku5p-symeng; N = 1 is exactly the rules above).**
  With N engines, symbol s goes to engine e = s mod N; anything without a valid symbol goes to engine 0
  (which answers the `'J'`). Each engine keeps its own 16384 / N slots, LIFO free list, high-water mark
  and 18-bit generations, under the rules above. Engine-local slot l is global slot l × N + e, and
  **order ref = generation << 14 | (l × N + e)**: the engine is the slot's low bits.
  - `'F'` (book full) is per engine: capacity **16384 / N per symbol group** (s mod N), no longer
    shared by all symbols.
  - `'X'` goes to the engine of its own symbol; `'R'` also covers a ref whose slot mod N ≠ e (another
    engine's order, so its symbol differs).
  - **Match id:** the k-th fill of engine e in the epoch gets **N × (k − 1) + 1 + e** (engine 0: 1, 3,
    5, …; engine 1: 2, 4, 6, … for N = 2): unique exchange-wide per epoch and increasing per symbol,
    but not consecutive and not in time order across engines.
  - **MD:** events of different symbols interleave at event granularity (each event contiguous, its
    `'Q'` last). MD seq stays gap-free per lane and each symbol's updates stay in order. The CLEAR's MD and
    the snapshot are unchanged on the wire (below); the CLEAR's OE `'C'` `'K'` keep their order per
    (session, symbol) only (below).

### Sessions
- A session is keyed by **(lane, source IPv4, source UDP port)**. Clients must use a **fixed source
  port** (`order_client`: 9000 + user id for users 1..99, `--src-port` required for users ≥ 100;
  `k7_trader`: 9200),
  so repeated CLI runs reuse one session; 9100 is never used as a source port (it is the MD port),
  and two `oec` processes for the same user need different `--src-port`s; the exchange keeps that plus the
  source MAC. The table has **16 entries**; an entry is created by the first valid OE datagram
  (including `count = 0`) from a new key. Entries are only removed by `CLEAR`. If the table is full,
  datagrams from a new key are dropped and logged (kind 0x30). Every resting order stores its
  session index, which is where its `'E'`s and `'C'`s go. A session that stops sending keeps its
  orders until they fill or `CLEAR`.
- An OE datagram with `count = 0` is a client heartbeat: no response, but it creates the session.

### `CLEAR` (PCIe)
In order: every resting order is canceled (symbol ascending, bids then asks, best price first,
oldest first): OE `'C'` reason `'K'` to its session and MD `'X'`, numbered in the **old** epoch;
then, after **all** the cancels of **every** symbol, one `'Q'` per symbol that had orders, in symbol
order (old epoch), so the MD of a CLEAR is `X X … X Q Q …`, never interleaved per symbol. With per-symbol
engines the MD is exactly this; the OE `'C'` `'K'` come in this order per (session, symbol), and those of
different engines may interleave (each engine cancels its own books in the order above). Then: epoch +1, MD seq, match id, the free
list and high-water mark, the session table (it lives in the RTL front end, which `CLEAR` resets too)
and per-session OE seq all restart. Slot generations, timestamps and log sequence numbers do **not**
restart, and the band bases and halt states are left unchanged.

### Datagram validation and overload
- Accepted only if: IPv4 with IHL = 5, IP total length = 20 + UDP length, not fragmented, UDP to 9000 (OE), `magic` = OE,
  `version` = 2, `count` ≤ 40 and UDP payload = `16 + 32 × count` bytes (UDP length field
  = `8 + 16 + 32 × count`; the frame may be longer because of Ethernet padding to 60 bytes, which is
  ignored). The same rule applies to every received datagram (exchange, trader, `oec`). Otherwise the datagram is dropped
  with a log record (kind 0x30) and a counter; no `'J'`. Received UDP checksums are ignored. A valid
  datagram with an unknown message type gets `'J'` `'T'` for that message only.
- The UDP payload starts at frame byte 42 (2 mod 8): the front end realigns it so that each 32-byte
  message is exactly 4 beats of 64 bits.
- Several lanes feed one engine input FIFO; they are merged at **datagram** granularity.
- The engine's input is a FIFO of at least 512 messages. If a datagram does not fit completely,
  the **whole datagram is dropped** and logged (kind 0x30); there is no backpressure to the MAC
  (10G has no flow control here). Inside the FPGA, the engine's outputs may stall the engine, never
  drop.

### Timestamps and latency points
- Input timestamp: the cycle of the **first beat of the datagram** from the MAC (RX). Output: the
  cycle the first beat of the datagram is handed to the MAC (TX). All messages produced by one
  input message carry the same `ts`: the engine's clock latched when it **starts** processing that
  input message (the C++ model takes it as a call argument; HLS-vs-model comparisons mask `ts` and
  check instead that all outputs of one input share one value). With per-symbol engines, a CLEAR or a
  snapshot reaches every engine, and each engine's messages carry its own start `ts`: inside one CLEAR
  MD datagram or snapshot datagram (merged in symbol order) `ts` can differ between symbols and need not
  increase.
- Log `aux` latency (counted cycles of the component's core clock; `order_client` and the software
  tools `exsim` / `trsim`, which have no cycle clock, use **ns**): from the RX first beat of the
  datagram that carried the input message to the TX first beat of the datagram that carries the
  first output it caused (exchange: first OE response; trader: the order). 0 when not applicable.
- **FCS hold (exchange and trader):** a received datagram's messages are released to the core only
  after its frame FCS is checked, since a core cannot undo a message from a bad frame (the receive
  buffer holds at least two maximum datagrams).
- **Trader specifics:** a 1-message `'Q'` datagram costs ~2 beats of FCS hold. Tick-to-trade
  = from the cycle the first beat of the MD frame leaves the RX MAC (after the clock-domain crossing)
  to the cycle the first beat of the OE frame enters the TX MAC; MAC and PCS are excluded.

### Received market data (trader, `oec md`)
On the MD port 9100, accept only `magic` = MD and `version` = 2; drop anything else arriving on 9100
with a log record. (OE responses arrive on the receiver's own OE source port: 9200 on the trader,
9000 + user (or `--src-port`) on `oec`, and are validated as OE.)
Track `epoch` (a change: all tops unknown, expect `seq` 1) and `seq` (gap: tops unknown, log 0x30
code 0x0118). `SNAPSHOT` datagrams don't advance `seq`; their `'Q'`s refresh the tops.

### Received OE responses (trader, `oec`)
A receiver of OE responses tracks the per-session response `seq` (the header carries the number of
the datagram's first message; it counts messages, starting at 1 in each epoch). On an epoch change it
expects `seq` 1 again. With `d` = `seq` − expected (signed 32-bit difference, so the counter can
wrap):
- `d` = 0: in order, processed.
- −1024 ≤ `d` ≤ −1 (**behind** by 1..1024), except a `seq` = 1 restart as below: a duplicate or a
  replay. A duplicate is byte-identical, so a `seq` = 1 datagram whose `ts48` equals the stored one is
  a duplicate too. It is **dropped** and logged
  (kind 0x30 code 0x0119, `peer_ip` = seq received, `peer_port` = expected seq (low 16 bits), `aux` =
  count), because every `'E'` moves the trader's position and a duplicate would count twice.
- `d` < −1024 (further behind), **or** `seq` = 1 with `d` < 0 and a header `ts48` different from the
  one stored from this session's last processed `seq` = 1 datagram (a restart early in the session,
  before 1024 messages, builds a new datagram with a new timestamp): the exchange restarted (and landed
  on the same epoch value). It is
  logged (kind 0x30 code 0x011F "OE seq restart", same words), the expected value is resynced to
  this datagram, and it is **processed**, so no fills are lost. The receiver keeps the `ts48` of the session's last
  processed `seq` = 1 datagram (48 bits of state) for this test; the stored value resets with the epoch.
- `d` > 0 (**ahead**): a gap. It is logged (kind 0x30 code 0x011A, `aux` = messages missing) and the
  datagram is processed.

After any processed datagram the expected value is `seq + count`.

## PCIe register space (both FPGAs)
The existing BAR0 map of ku5p_pcie / ku5p_10g (KU5P) and k7_link (K7) stays **unchanged**: VERSION,
FEAT, SPI flash, REBOOT, TX/RX buffers, per-port registers (KU5P 0xC00–0xDFC). The exchange does
**not** include ku5p_10g's latency generator (its 0xE00–0xE7C registers), and the trader does not
include k7_echo's latency registers. New trading registers go in **0xE00–0xFFC**; each component's README has the map. The log DMA
block (v2) is at **0x100–0x17F** on both cards ([logdma.md](logdma.md)). The BAR0 decode must not
depend on the HLS cores (a hung core must never stall a BAR0 read, so `fpgaflash` always works);
reads that reach into a core time out and return `0xDEADBEEF`.

## Logging (every component, everything)

Every component logs **every message it sends or receives and every internal decision**, in one
common record format, so a whole run can be merged by timestamp and replayed. On the FPGAs the log
goes to the host over PCIe; `order_client` writes the same records to a file.

### Log record (64 bytes)

| off | size | field |
|---|---|---|
| 0 | 8 | ts (ns, the component's protocol clock) |
| 8 | 1 | component: 1 exchange (ku5p_exchange), 2 trader (k7_trader), 3 client (order_client) |
| 9 | 1 | kind: 0x01 OE in, 0x02 OE out, 0x03 MD out, 0x04 MD in, 0x05 datagram header (code 1 = in, 2 = out; the 16-byte header is in `msg[0..15]`, bytes 16..31 zero), 0x10 decision, 0x20 state change, 0x30 error / drop, 0x40 stats snapshot |
| 10 | 1 | port: KU5P lane 0..3, K7 SFP A = 0 / B = 1, client 0 |
| 11 | 1 | reserved |
| 12 | 2 | event code (kind-specific, table in each component's README; 0 for message copies) |
| 14 | 2 | datagram id (per component, +1 per datagram in or out; links message records to their header record; 0 for events) |
| 16 | 4 | log sequence number (per component, starts at 1 at reset, never reset by `CLEAR`; gaps = dropped records) |
| 20 | 4 | peer IPv4 address (message copies), else event word |
| 24 | 2 | peer UDP port (message copies), else event word |
| 26 | 2 | reserved |
| 28 | 4 | aux: latency in clock cycles where meaningful (e.g. OE in → first response out, MD in → order out), else event word |
| 32 | 32 | the **full** 32-byte protocol message (message copies), or event-specific words |

Ordering: message-copy records are taken **at the engine boundary**: input messages when the engine
accepts them, outputs when it emits them, so `log_seq` order is the processing order. An **input**
datagram's header record (0x05) precedes its message records; other records (outputs of an earlier
message of the same datagram) may come in between, and all of them are linked by `dgram_id`. **Output** message
records are logged once (when the engine emits them) and linked to their datagram(s) by `dgram_id`;
the output header record is written when the datagram is flushed, so it may follow its message
records, and MD gets one header record per destination copy (all with the same `dgram_id`). Every PCIe write that changes
behaviour (band, halt, `CLEAR`, MD destinations, trader parameters, log control) is logged by the
PCIe/register block as kind 0x20 **code 0x0100 "register write"** with `peer_ip` = BAR0 offset and
`aux` = value written. This is separate from the engine's own state records (kind 0x20 codes
1..0xFF, e.g. "band base set" when the engine applies it), so one band write produces a 0x0100
record when it is written and a code-2 record when the engine applies it. Register-write records are
**always** logged, independent of `LOG_CTRL`. Records of a kind disabled in `LOG_CTRL` are not
generated at all and consume no `log_seq`, so disabling a kind never shows up as a gap; register-write
records (0x0100) are always generated. Records dropped because an internal source queue is full count in `LOG_DROPS` but
consume no `log_seq` (no gap). So a tool must treat **any** increase of `LOG_DROPS` as loss ("replay not
exact"), not only a `log_seq` gap; exlog / trlog compare `LOG_DROPS` before and after a drain. The logged writes are exactly the trading registers in
0xE00–0xFFC (log control included); SPI-flash, REBOOT and the other pre-existing registers are
**not** logged, so `fpgaflash` cannot flood the log. A `LOG_CTRL` / `LOG_CLEAR` write is logged
**after** it takes effect, so the record of a `LOG_CLEAR` follows the gap it explains.

Event code ranges **on the FPGAs** (ku5p_exchange, k7_trader): **1..0xFF** come from the HLS core
(engine or strategy; tables in each component's README); **0x0100..0xFFFF** come from the RTL shell
(front end, back end, registers, logger). Shell codes: kind 0x20 code 0x0100 register write (above);
kind 0x20 code 0x0101 MD epoch change seen by a receiver (`peer_ip` = old epoch, `aux` = new epoch);
kind 0x30 codes 0x0110..0x0117 transport drops (ku5p_exchange/README.md table); receivers (trader,
and `oec`'s own table) also use kind 0x30 code 0x0118 MD seq gap, 0x0119 duplicate OE response
datagram dropped, 0x011A OE response seq gap and 0x011F OE response seq restart ("Received OE
responses"); the trader's shell also uses kind 0x30 codes 0x011B bad FCS, 0x011C IP fragment, 0x011D
RX buffer full and 0x011E kill-gate drop. Kind 0x30 code 0x0130 "test fault injected" is **exsim test only** (its
test scenarios: `peer_ip`/`peer_port` = the destination, `aux` = 1 OE response dropped, 2 delayed, 3 MD
dropped); no FPGA emits it. The software
components keep their own tables but mirror the FPGA they stand in for: `exsim` uses the exchange's
codes (core and shell), `trsim` the trader's; `order_client` has its own table in its README. Replay is only exact when there is
no log sequence gap; replay tools must refuse or warn on gaps.

Required coverage, all enabled by default:
- **exchange**: every OE message in and out, every MD message out, every datagram header in/out
  (kind 0x05), every reject reason, book-full / band / halt state changes, `CLEAR`, link up/down,
  MAC/UDP drops (bad magic, bad length, unknown port), and a stats snapshot (kind 0x40) every 100 ms
  (orders, fills, cancels, rejects, resting count, MD seq, per-port rx/tx frames).
- **trader**: every MD message in (including heartbeats and seq gaps as kind 0x30), every OE message
  out and in, every strategy evaluation that fires or is suppressed and why (kind 0x10: fired,
  edge not met, position limit, rate limit, order outstanding, kill switch, disabled), position /
  fair-value / parameter changes (0x20), tick-to-trade latency per order in `aux`, and a 100 ms stats
  snapshot.
- **client**: every OE message sent and received, every MD message received (when listening),
  flow-mode schedule events, timeouts and socket errors.

### Transport to the host (FPGAs)

- **v1 (PIO)**: records go into an on-chip FIFO (≥ 4096 records = 256 KB, URAM/BRAM) that the host
  reads through BAR0 (`LOG_COUNT`, then `LOG_DATA` 16 × 32-bit reads per record; the record is
  popped when its 16th word is read; a single reader is assumed; reading `LOG_COUNT` restarts a
  partial record at word 0). Full FIFO: the
  record is dropped and `LOG_DROPS` counts it; the log sequence gap shows where.
- **v2 (DMA)**: the card writes the records into a ring of host memory blocks (2 MB hugepages)
  with posted writes and writes its byte head back to host memory; the host polls that memory and
  returns space through `LDMA_TAIL` in BAR0. No interrupts. Registers at BAR0 0x100..0x17F, the
  same on both cards; with DMA off (reset) the card is v1. The contract (registers, ring layout,
  framing, `LOG_*` semantics, polling) is **[logdma.md](logdma.md)**. v2 is needed before the flow
  mode runs at full rate with full logging (v1 tops out at about 35k records/s).
- Log registers (BAR0, same offsets on both FPGAs):

  | offset | name | access | meaning |
  |---|---|---|---|
  | 0xE00 | `LOG_COUNT` | RO | complete records waiting, including the head record while it is partly read; reading it restarts the head at word 0 |
  | 0xE04 | `LOG_DATA` | RO | (32-bit reads only) next 32-bit word of the head record (little-endian word order); the record pops on its 16th word; 0 and no advance when empty |
  | 0xE08 | `LOG_DROPS` | RO | records dropped because the FIFO was full, cumulative since reset or `LOG_CLEAR` |
  | 0xE0C | `LOG_CTRL` | RW | bits 0..8 enable kinds 0x01, 0x02, 0x03, 0x04, 0x05, 0x10, 0x20, 0x30, 0x40 (reset 0x1FF); bit 31 `LOG_CLEAR` (write 1, self-clearing: drops the records queued at that moment and zeroes `LOG_DROPS`; `log_seq` is not reset) |
  | 0xE28 | `MAGIC` | RO | 0x45584348 "EXCH" (exchange), 0x54524452 "TRDR" (trader) |
  | 0xE34 | `LOG_SEQ` | RO | last log sequence number assigned |

  The rest of each component's 0xE00–0xFFC map is in its README.
- VERSION (BAR0 0x004) major (upper 16 bits): **0x0010 ku5p_exchange**, **0x0011 k7_trader**. Host tools
  refuse a card whose ID / MAGIC / VERSION major don't match.

### Host side

- `exlog` (ku5p_exchange/host) and `trlog` (k7_trader/host) drain the FPGA log on oldgamer to a
  binary file (raw 64-byte records) and/or stdout (decoded, one line per record).
- `order_client` writes its own records to `--log <file>` (default `oec-<date>.log` in the current
  dir) and has `oec log-dump <files...>` to decode and **merge several logs by timestamp** (per
  component clock; merging across components is approximate since the clocks are not synchronised,
  with an optional per-file offset).

## Change rules
Any change bumps `version` in the header and the design VERSION register, and updates all three
copies of `trading_proto.h` and this file in the same PR.
