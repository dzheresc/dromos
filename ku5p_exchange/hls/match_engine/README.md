# match_engine (HLS): design note

Status (2026-11-29): v0 implemented to spec rev 3. It is functional, and fill throughput is
bounded by the back end (see "Expected cycles").
- C-sim: 300k randomized messages per seed, bit-exact against two references (`tb/ref_lite.h`
  and verif's golden model `ku5p_exchange/model`), plus a generation-wrap run.
- Co-sim: 3k messages, PASS.
- csynth meets 6.4 ns (est.).

The design note below was written before spec rev 2 and has been corrected for rev 3. Where it
still differs, the "v0 as built" section and
protocol.md are authoritative.

This is the ku5p_exchange matching engine. It is a Vitis HLS 2024.2 C++ core, free-running
(`ap_ctrl_none`), and targets xcku5p-ffvb676-1-e (the part ku5p_10g builds for) at
156.25 MHz (6.4 ns). That is ku5p_10g's real MAC/user clock: GTY 64B66B_ASYNC with 64-bit data
gives TXUSRCLK2 = RXUSRCLK2 = 156.25 MHz, ungated, measured at 156.250001 MHz. The K7's clock is
different: it is a gated 161.13 MHz. Protocol: `../../doc/protocol.md`. Golden model:
`../../model` (verif, branch tx-model).

## Interface

All ports are `hls::stream` (AXI-Stream in the exported IP) plus one scalar.

| port | dir | width | content |
|---|---|---|---|
| `in` | in | 256 + 32 | 32-byte message + tag `{src[1:0], session[3:0], lane[3:0], dgram_id[15:0], first}`. `src` = OE (0) or CTRL (1, from the PCIe register block). The session table lives in the RTL front end |
| `oe_out` | out | 256 + 24 | response message + destination session + `last` + `epoch` + the input's `dgram_id` |
| `md_out` | out | 256 + 1 | MD message + `last` (end of event, so the back end can flush the datagram) |
| `log_out` | out | 512 | 64-byte log record, with `log_seq` left 0 (the logger numbers records, because it merges several sources) |
| `now_ns` | in (ap_none) | 64 | the exchange ns clock, used to stamp `ts` fields |

CTRL messages use the same 32-byte container, with type bytes that are not protocol message types:
- `'K'` CLEAR
- `'B'` set band base (symbol, base)
- `'H'` halt/unhalt (symbol, flag)

Because CTRL messages share the input stream, they are ordered against orders. A band base change
is applied only while both of that symbol's books are empty. Otherwise it is refused, and a
state-change log record says so. Changing the base under resting orders would re-index the level
array.

## Data structures

Books: 4 symbols × 2 sides = 8 book sides of 4096 levels each. A level is addressed by
`price - base` (12 bits).

| structure | contents | size | memory |
|---|---|---|---|
| level table | per level: `head[13:0]`, `tail[13:0]`, `total_qty[43:0]` = 72 bits | 8 × 4096 × 72 | **8 URAM** (one 4K×72 per book side, an exact fit) |
| level bitmap | 1 bit per level, "non-empty" | 8 × 64 words × 64 b, plus a 64-bit summary word per book side | 8 × 64×64 LUTRAM (or 1 BRAM36); summaries in FFs (512) |
| best | per book side: best level index, valid, qty at best | 8 × ~60 b | FFs |
| order table | per slot: `leaves[19:0]`, `user[15:0]`, `token[31:0]`, `gen[17:0]`, `poff[11:0]`, `side`, `sym[1:0]`, `valid`, `session[3:0]` = 106 b | 16384 × 144 (2 URAM columns) | **8 URAM** |
| `next[]`, `prev[]` | per-slot FIFO links within a level (doubly linked, so a cancel unlinks in O(1)) | 2 × 16384 × 14 | 2 × 7 BRAM36 (kept apart from the order table, so neighbor updates are write-only) |
| free list | LIFO stack of free slots + high-water mark (slots are first handed out 0, 1, 2, ... after power-up/CLEAR, so no init sweep is needed) | 16384 × 14 | 7 BRAM36 |

`total_qty` is 44 bits so it cannot overflow: 16384 orders × u32 fits. The MD `'Q'` reports it
saturated to u32 (**open point for the model**).

### Order ref (needs a protocol.md change)

`ref = {gen[17:0], slot[13:0]}`, where `gen` is a per-slot reuse counter. It starts at 1 after
reset/CLEAR, so the first refs are 0x4000, 0x4001, ...

A cancel then needs no lookup table: `slot = ref[13:0]`, and the ref is valid only if
`order[slot].valid && order[slot].gen == ref[31:14]`; otherwise the reject is `'R'`.

The ref stays unique until one slot has been reused 2^18 times.

The spec's "counter starting at 1" (sequential refs) would need a ref→slot map. A 64K-entry
direct-mapped table breaks when a long-lived order collides with a new one, and a CAM is too
big. Proposal: protocol.md says "order ref: unique, opaque" and the model copies the slot
allocation (LIFO free list + high-water mark + gen). Match id stays a plain counter from 1.

### Finding the next best level

When the best level empties:
1. Clear its bitmap bit, and clear the summary bit if the 64-bit word became 0.
2. Bid: priority-encode the highest set bit of the summary, then the highest set bit of that
   word. Ask: the same with the lowest set bit.

That takes 3 cycles, independent of the distance to the next level. When a level becomes
non-empty, `best = max/min(best, new)`, 0 cycles. An empty book side has an all-zero summary,
which gives `valid = 0`.

## Processing

One input message at a time, run to completion (the FSM does not overlap messages in v1).

Validation order, which **the model must match**:
- `'O'`: type `T` → symbol `S` → side/tif `D` → qty `Q` → halted `H` → band `P` → full `F`.
- `'X'`: symbol `S` → ref `R` (not live, wrong generation, or the order's symbol ≠ the `'X'`'s
  symbol) → owner `W`.

A `'F'` reject is decided at arrival: every `'O'` takes a slot, including IOC orders. The slot
goes back to the free list at the end if nothing rests.

Output order within one input message (the TB compares each stream in order):
- OE: `A`, then per fill `E` (resting owner) then `E` (aggressor), then `C` (IOC remainder).
- MD: per fill `E`, then `A` if a remainder rests, then `Q` if the top changed. "Top changed"
  means that flags, price or qty at the best bid or ask differ from before the message.

CLEAR goes symbol 0..3, bids best→worst, then asks best→worst, oldest first within a level. Per
order it sends OE `C 'K'` and MD `X`, then one `Q` per symbol that had orders. Then it resets the
match id, the free list and the high-water mark. Slot generations are not reset (spec rev 3), so
there is no sweep. The MD sequence lives in the back end; epoch beats tell it to restart.

`ts` fields come from `now_ns`, latched once when the engine starts an input message. Against
verif's model, the TB masks them and checks separately that all outputs of one input share one
value.

### Expected cycles per message (latency ≈ issue interval in v1, URAM read latency 2)

| message | cycles | notes |
|---|---|---|
| reject (any) | ~4 | decode, check, emit `J` |
| passive add (no cross) | ~8 | slot alloc ‖ level read; write order, `next[tail]`, level, bitmap; emit `A`, MD `A`, MD `Q` |
| cancel | ~10, +3 if it empties the best level | order read, check, `prev`/`next` read, unlink, level update; emit `C`, MD `X`, MD `Q` |
| aggressive, k fills over L levels | ~8 + 4·k + 4·L | per fill: read the head order (prefetch via `next[]`), 2 OE + 1 MD outputs; per emptied level: level write + next-best search |

Examples: one full fill ≈ 16 cycles; 10 fills over 3 levels ≈ 60 cycles. A passive add rate of
~20 M msg/s means the engine is not line rate for a full 10G port of 32-byte messages
(~37 M msg/s). For this sim that is fine; the front end's input FIFO absorbs bursts.

Faster fills are **not on the roadmap**. Each fill produces 3 output messages (2 OE + 1 MD).
The RTL back end serializes 32-byte messages at 4 beats each per lane, about 12 beats per fill on
lane 2, so the output side limits the fill rate. An engine II below that buys nothing unless the
outputs get wider. v0's II of 8 per fill is already faster than the back end.

### Log stream (proposal)

If the engine wrote a 64-byte record for every message copy (OE in, every OE out, every MD out),
a passive add would need 4 log beats and a fill 3. That would make the log stream the
bottleneck. Proposal: the RTL logger makes the message copies (kinds 0x01/0x02/0x03/0x05) by
tapping `in`, `oe_out` and `md_out`; the engine's `log_out` carries only the decisions and
state events (rejects with reason, band/halt/CLEAR, book full). Coverage stays as in
protocol.md. If the engine must emit everything itself, multiply the cycles above by about 1.5.

## Resource estimate (xcku5p: 64 URAM, 480 BRAM36, 217k LUT)

| | estimate |
|---|---|
| URAM | 20 (8 levels + 12 orders), 31 % |
| BRAM36 | ~25 (next/prev 14, free list 7, bitmaps + I/O FIFOs ~4), 5 % |
| LUT | 10-15k (FSM, 64-bit priority encoders, 256/512-bit output muxes), ~6 % |
| FF | ~10k |
| DSP | 0 |

The timing risk at 6.4 ns is the 44-bit qty compare/subtract chained with the priority encoders
and URAM read paths. I'll register between stages, and the HLS schedule absorbs that.

## Verification plan

- C-sim TB: randomized streams (configurable symbol, price and size distributions; a mix of
  passive, aggressive, IOC, cancel by live and stale refs, rejects, CLEAR, halt, band changes,
  and book-full pressure). Each input goes to the DUT and to the model, and the OE, MD and log
  outputs are compared message by message (ts masked). The TB fails on the first mismatch and
  dumps context.
- Until verif's model lands, the model call is a stub, and the TB checks only invariants (one
  `A`/`J` per `O`, fill qty conservation, book never crossed).
- Co-sim: the same TB with a shorter stream (~10k messages). C-sim: millions.

## v0 as built (spec rev 2)

Files:
- `me_types.h`: stream word formats, CTRL types, log event codes.
- `match_engine.cpp`: the core.
- `tb/tb_match_engine.cpp`: random stimulus and comparison.
- `tb/ref_lite.h`: a small reference I wrote straight from protocol.md. Its book mechanics
  (std::map/list) are independent of the engine, but its control flow and output packing follow
  the engine's reading of the spec. That's why it is not the only reference.
- `tb/model_adapter.h`: verif's adapter to the golden model `tx::MatchEngine`
  (`ku5p_exchange/model`), active with `-DME_GOLDEN`, the default in both configs.
  - OE goes to `process()`, CTRL to `process_ctrl()`.
  - `log_opts = {false, false}` makes the model emit exactly the engine's log_out.
- `tb/golden_model.cpp`: compiles the model's `match_engine.cpp` under another name, since two
  sources called match_engine.cpp collide in the C-sim build.
- `hls_config.cfg`, `hls_config_cosim.cfg`, `run.sh`.

Changes from the note above, following spec rev 2:
- The validation order is T,S,D,Q,H,P,F; H comes before P.
- Qty is limited to 1..2^20-1, so `leaves` is 20 bits and the level total is 34 bits.
- Each order stores a 4-bit session index instead of the full peer address, so the order table
  is 106 b and fits 2 URAM columns (8 URAM).
- `'C'` `'I'` is sent only when leaves > 0.
- Spec rev 3: the generation is +1 on every allocation of a slot. It wraps 2^18-1 → 1, and CLEAR
  does not reset it.
  - It is never reset: the order table is zero after configuration (URAM powers up as 0), so a
    slot's first allocation gets gen 1.
  - `ap_rst` does not clear the URAM, so after a reset without reconfiguration, generations simply
    continue. Refs stay unique, which is the purpose of the generation.
  - CLEAR resets only the free list, the high-water mark and the match id.
- Rev 3 routing: `A`, `E` and `C 'I'` go to the order's session, `C 'K'` to the resting order's
  session, and `C 'U'` and `J` to the sender's session (from the input tag).

Stream words (`me_types.h`):
- `in`: `[255:0]` msg, `[257:256]` src (0 OE, 1 CTRL), `[261:258]` session, `[265:262]` lane,
  `[281:266]` dgram_id, `[282]` first message of its datagram. dgram_id and first are for the
  logger tap; the engine only copies dgram_id to oe_out.
- `oe_out`: msg, `[259:256]` session, `[260]` last, `[261]` epoch, `[277:262]` dgram_id of the
  input that caused it.
- `md_out`: msg, `[256]` last, `[257]` snapshot, `[258]` epoch.
- `log_out`: the 64-byte record, with `log_seq`/`dgram_id` 0.
- `now_ns`: ap_none, sampled once per input message. All outputs of that message carry it.

An **epoch** beat (msg = 0, last = 1) closes CLEAR on both oe_out and md_out. The back end bumps
the epoch and restarts MD seq, sessions and OE seqs at that point.

CTRL messages (byte 0; the register block writes them into the input stream):

| type | fields | effect |
|---|---|---|
| `'K'` | - | CLEAR: `C 'K'` + MD `X` per resting order (sym asc, bids then asks, best first, oldest first), one `Q` per symbol that had orders, epoch beats, log 0x20/1 |
| `'B'` | sym @4 (u16), base @12 (u32) | band base. Applied (log 0x20/2) only if both books are empty and base + 4095 ≤ 2^32-1, otherwise ignored (log 0x30/1) |
| `'H'` | sym @4, byte 1 nonzero = halt / 0 = resume | log 0x20/3 (symbol ≥ NSYM: 0x30/2) |
| `'S'` | - | snapshot: one `Q` per symbol on md_out with the snapshot bit set (for the 1 ms heartbeat) |
| other | | log 0x30/2 |

Engine log records (kind/code; the RTL logger makes every message copy):

| kind | code | meaning | peer_ip | peer_port | aux |
|---|---|---|---|---|---|
| 0x20 | 1 | CLEAR done | 1 (next match id) | 0 | orders canceled |
| 0x20 | 2 | band base set | base | symbol | 0 |
| 0x20 | 3 | halt changed | 1 halted / 0 resumed | symbol | 0 |
| 0x20 | 4 | book full (first `'F'` since a slot was last free) | 0 | symbol | 16384 |
| 0x30 | 1 | band change ignored (orders resting, symbol ≥ NSYM, or band past 2^32-1) | base | symbol | 0 |
| 0x30 | 2 | unknown CTRL type, or halt for symbol ≥ NSYM | type | symbol (u16 @4) | 0 |

Every record has component 1, port = the input's lane, and the input message in bytes 32..63.
The authoritative table, including the transport codes from 16 up, is in
`../../README.md` ("Log event codes").

Slot release order inside one input (protocol.md) works as follows. A resting order emptied by a
fill releases its slot right away, in matching order. The aggressor's slot is released after
matching, on a full fill or after its `C 'I'`. So the aggressor's slot ends up on top of the LIFO
free list. The engine has done this since v0.

### Results (2026-11-29, agentic VM node 1)

| step | result | time |
|---|---|---|
| `./run.sh regress` (all rows below, 447 s) | PASS | |
| C-sim, ME_N=300000, seeds 1, 2, 3 | PASS, bit-exact vs ref_lite **and** the golden model, ts included, plus the one-ts-per-input check | ~1.5 min each |
| C-sim, ME_GENWRAP=1 ME_N=100000 seed 7 (2^18+50 IOC on one slot first) | PASS: the generation wraps 2^18-1 → 1, confirmed by the model's own unit test of the wrap value | ~1.5 min |
| Co-sim, ME_N=3000 (ap_ctrl_hs variant, both references) | PASS. Latency min/avg/max 6/21/102 cycles, total 68707 cycles | ~2.5 min |
| C-synth, xcku5p-ffvb676-1-e, 6.4 ns | slack +0.13 ns (est.) | 70 s |

The C-sim run covered:
- 200k `A`, 228k `E`, 10k `C 'I'`, 24k `C 'U'`, 48k `C 'K'`;
- every reject reason, including 40 `'F'` with the book at 16384 resting;
- 7 CLEARs, band changes (applied, ignored, the 0xFFFFF000 top edge, and past 2^32-1), halts with
  any nonzero byte, halts for symbol ≥ NSYM, unknown CTRL types with a symbol, snapshots;
- all 16 sessions on random fixed lanes, CTRL from random lanes, and cancels from another session
  of the same user (`C 'U'` goes to the sender).

Mutation checks: each one is a deliberately broken engine, and the TB must fail.
- Level qty not written back on a partial fill: fails at input 35.
- CLEAR emits each symbol's `Q` right after that symbol's cancels, instead of after every
  symbol's cancels: fails at input 25000, the first CLEAR (seed 1, against ref_lite and the
  model, origin/main e9dfee0+).

csynth estimate:
- 16 URAM (25 %), 42 BRAM36 (4 %), 14.8k LUT (6 %), 20.1k FF (4 %), 0 DSP.
- The estimated slack of +0.13 ns is thin. The real number comes from Vivado place-and-route in the
  integrated design.
- The match loop runs at II = 8 per fill; the note estimated 4. That is fine: the back end needs
  about 12 beats per fill.

Co-sim needs `ap_ctrl_hs`: Vitis rejects co-sim of an `ap_ctrl_none` design that has a scalar
port. `hls_config_cosim.cfg` sets `-DME_CTRL_HS` and builds into `work_cosim/`. The IP itself
(`hls_config.cfg`) is `ap_ctrl_none`.

Run: `./run.sh csim|csynth|cosim|package|all|regress`, with `ME_N`, `ME_SEED` and `ME_GENWRAP` for
the TB and
`NODE=0|1` for pinning.

## ME_FAST (2026-12-04, VERSION 0x0010000C)

`ME_FAST` (default 1; `-DME_FAST=0` restores the v0 schedule) changes the engine's schedule only, not its output
streams (word for word identical, C-sim against both references and co-sim). The OE datagram packing on the wire
does change: ex_tap closes the open OE datagram on any cycle without an OE word (`bo_close`), and the early `'A'`
now always leaves well before the next OE word. So the `'A'` of an IOC that does not cross (`'A'` + `'C'` reason I,
the trader's IOC no-fill response) and of a self-cross against the same session (`'A'` + the passive `'E'`) goes in
its own OE datagram: one extra frame and one extra header log record per such input (tb_model frame counts, v0 ->
ME_FAST: 999 -> 1008, 968 -> 970, 849 -> 852). Message seqs are unchanged (the OE header seq counts messages).
Holding the datagram open for the rest would give the latency back. The consumers were audited for an `'A'` /
`'C'` (or `'A'` / `'E'`) same-datagram assumption (PR #15): the K7 trader (tr_rx seq per message, the HLS and RTL
strategy cores close the order on the `'C'` / last `'E'` per message; a tb_t2t run with `'A'` and `'C'` I in separate
datagrams ends the order on the `'C'`, no timeout / unmatched / late), order_client and simcheck (per-message seq and
per-token matching) are unaffected. What shifts: first-datagram latencies (simcheck ex_lat, trader RTT, oec `lat`:
the first response is now the lone `'A'`), printed tx datagram counts, and exlat2's per-class rows (use exlat3,
which tags a datagram that follows its order's lone `'A'` with `+A`).
- every helper is inlined (each was a sub-FSM with call / return states; FF 20.1k -> 10.8k);
- an `'O'`'s `'A'` is written at once with `last` computed up front (`!cross && tif != IOC`), instead of waiting
  in the one-deep output buffer for the next OE word (the first fill, or the end of the message);
- the slot the next allocation takes and its generation are kept in registers (`pf_s` / `pf_g`), refreshed at the
  end of every accepted `'O'` / `'X'` and CLEAR, so the `'A'` needs no free-list or order-table read.

In handshake -> first OE word (engine-only bench, hls-profile `lat/`, cycles):

| input | v0 | ME_FAST |
|---|---|---|
| passive `'O'` (`'A'`) | 24 | 4 |
| IOC `'O'` (`'A'`, the trader's first response) | 16 | 4 |
| IOC, aggressor `'E'` | 29 | 26 |
| `'X'` (`'C'`) | 23 | 13 |
| reject (`'J'`) | 10 | 5 |
| issue interval passive / 1 fill | 24 / 29 | 23 / 28 |

Mutants that FAIL the C-sim TB: `ME_MUT_LAST` (`last` ignores IOC), `ME_MUT_DG` (`'A'` without the dgram_id),
`ME_MUT_PF` (no prefetch refresh after a cancel); review-am's source edits: no prefetch refresh after a CLEAR
(`pf_refresh()` removed from the CLEAR path) and none after an accepted `'O'` (refresh on `'X'` only).
