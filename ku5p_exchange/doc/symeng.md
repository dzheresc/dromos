# Per-symbol match engines (design note, ku5p-symeng)

Goal: the second order of a back-to-back sym 0 + sym 1 pair is held up by order 1. Its exchange aux is 403 ns against
205 ns for a single order (breakdown_report.md §8, §11.3). The target is p99 ≤ 750 with p50 ≤ 600 kept.

User rule (07:20 UTC):
- OE responses for **different symbols** may leave a session out of engine order.
- Per-symbol order and per-token order must hold.
- The session OE seq stays gap-free, assigned at send (ex_tap / ex_tx, unchanged).

## Structure: N engines, N = 2 (a parameter, N in {1, 2, 4})

```
ex_merge -> ex_tap (logs inputs, unchanged) -> ex_disp -> FIFO_e -> match_engine e (e = 0..N-1)
match_engine e: oe_out / md_out / log_out -> ex_earb -> ex_tap (eo / em / el ports, unchanged) -> ex_tx
```

- **Symbol → engine:** `e = sym mod N`. With N = 2, symbols 0 and 2 go to E0 and 1 and 3 to E1, so the pair's symbols
  land on different engines.
- **One source:** match_engine is built twice from one source with `-D ENG=e -D NENG=N`, giving IPs
  `match_engine_e0` / `_e1`. A compile-time id lets the constants fold. With N = 1 the engine is today's engine, byte
  for byte; the regression benches run unchanged.
- **Why N = 2 now:** the trader only crosses sym 0 + 1. N = 4 is the same RTL with a wider arbiter. Memory stays
  neutral (below), and it costs one more engine's logic each.
- **ex_disp (dispatcher):** routes on the message's type byte and the symbol field at bytes 4..5, which is the same
  for `'O'` and `'X'`.
  - **To one engine:**
    - `'O'` / `'X'` with sym < 4 → engine sym mod N;
    - band / halt CTRL → engine sym mod N;
    - a bad symbol, an unknown type, or an unknown CTRL → E0 (rejects consume nothing).
  - **Broadcast:** CLEAR and the 1 ms snapshot CTRL go to every engine. They are accepted only when every FIFO has room.
  - **FIFOs:** one 32 × 288 FIFO per engine (LUTRAM), fall-through when empty, so 0..1 added cycle.
  - **Back-pressure:** the tap accepts an input only when its target FIFO(s) have room. A full E0 FIFO can block E1
    (head of line); with 32 entries this happens only under overload, as today's single input FIFO does.
- **ex_earb (output arbiter), one per stream:**
  - **OE and MD:** an engine is switched only at a `last` word (the end of one input's outputs), so each input's
    outputs and each MD event stay contiguous, with the `'Q'` last. Round-robin between engines.
  - **Log:** any order. One record per cycle.
  - **Into the tap:** the formats are unchanged, so the tap makes datagram boundaries, ids and log copies as today.

## Protocol changes (protocol.md rev, model and simcheck follow)

1. **Order ref = gen << 14 | slot with slot = local_slot × N + e.**
   - The engine id sits in the slot's low bits. With N = 1 that is today's ref.
   - Each engine allocates its own 16384 / N slots, with a LIFO free list, a high-water mark and gens as today. The
     allocation is deterministic given that engine's input order.
   - **`'F'`** is per engine: book capacity is 16384 / N per symbol group. It was shared before.
   - **`'X'`** routes by its own symbol. The engine rejects with `'R'` a ref whose `slot mod N ≠ e`, which keeps the
     validation order `S → R → W`. So cancels need no lookup.
2. **Match id = N × (k − 1) + 1 + e** for an engine's k-th fill in the epoch. That is E0: 1, 3, 5…; E1: 2, 4, 6…
   - It is unique exchange-wide and increasing per symbol. N = 1 gives today's ids.
   - simcheck only uses (epoch, match id) as a key for fill consistency.
3. **OE across symbols** may interleave, as the user allowed above. A `'J'` for a bad symbol or type (E0) may also pass
   or trail responses for sym-1 orders of the same session; per token, the order is unchanged.
4. **MD across symbols** interleaves at event granularity, in arrival order at the arbiter. MD seq is still assigned at
   send (gap-free per lane), and per-symbol event order is the engine's order, which is what the L3 replay needs.
   CLEAR and snapshot stay exactly as specified (below).

## CLEAR, snapshot, epoch (kept bit-exact on the wire)

- **Merge rule.** Engines tag CLEAR outputs (the OE `'C' 'K'`, the MD `'X'` / `'Q'`) and snapshot `'Q'`s. When one
  engine's head is a tagged word, the arbiter holds it until every engine's head is tagged. It then merges by the key
  below, emitting the smallest key among the heads.
  - **CLEAR key** = (X phase / Q phase, sym). Each engine emits its own symbols ascending, so a merge of sorted streams
    gives `X…X` in symbol order, then `Q Q` in symbol order, as protocol.md requires.
  - **Snapshot:** the N engines' `'Q'`s merge into **one** datagram of NSYM `'Q'`s in symbol order. The arbiter clears
    `last` on all but the final one.
- **Epoch barrier.** The epoch beats (oe and md) pass as **one** beat, only when every engine presents its own.
  - Each engine's CLEAR-done state record (0x20 code 1) is held until then.
  - Only one record goes on, with the summed cancel count, because simcheck checks that the L3 book is empty at that
    record.
- **Engine state.** Each engine resets its own match id, free list and high-water mark. The session table stays in
  ex_merge, as today.

## Cost (0x00100012 routed: 68,299 LUT, 97,383 FF, 83 BRAM tiles, 24 URAM)

The engine today is 12,470 LUT, 11,053 FF, 18 RAMB36 + 3 RAMB18 and 16 URAM. Changes for N = 2:
- **URAM ±0:** levels are 1 URAM per book side, so 4 + 4. The order table is 8K × 144 per engine, 4 URAM each.
- **BRAM:** next / prev / free list halve per engine; rounding adds ~+3. Other per-engine BRAM adds ~+4..8. So ~+8..12
  tiles, to ~93 (19 %).
- **LUT / FF:** a second engine's logic is +12.5k LUT and +11k FF. ex_disp + ex_earb are ~1.5k LUT (2 × 168 LUTRAM
  for the FIFOs, the 280 / 264 / 512-bit muxes).
- **Total:** ~82k LUT (38 %) and ~109k FF (25 %).
- rtl-trp's ex_tx change comes on top of this; ex_tx is 17k LUT today. An OOC synth of engine + ex_disp + ex_earb runs
  against base before any full build.

## Expected A2 path (cycles from order 1's lane-1 MAC RX first beat; base from §8's tb_p90 +TWO +TRACE)

| step | base | E0/E1 + today's 1-beat/cycle ex_tx | E0/E1 + per-lane ex_tx (2-beat ex_tx: ~49-50, see below) |
|---|---|---|---|
| order 2 into the engine | 40 (E0, busy on order 1 until 52) | 40..41 (E1 idle) | 40..41 |
| A2 leaves its engine (ME_FAST +3) | 61 | 43..45 | 43..45 |
| A2 frame start, lane 1 | 77 (behind E1's frame) | 62 (serializer: client E 47..61) | **~48** (lane 1 free after A1 at 46) |
| A2 aux (frame + 7 − 14) | 70 | ~55 | **~41** |
| pair-class RTT p99 / all-orders p99 | 813 / 800 | ~720 / ~720 | **~630 / ~630** |

- The E1 that goes to the trader (E0, ~51) then follows A2 on lane 1 at ~63, which the user rule allows.
- p50 is unchanged: the single class takes the same path plus 0..2 cycles of dispatcher / arbiter, which I aim to keep
  at 0 (fall-through FIFO, unregistered arbiter mux where timing allows).

## Boundary with rtl-trp (ex_tx)

- I own ex_disp, both engines and ex_earb, up to and including the tap's eo / em / el inputs. Those formats are
  unchanged: eo 278 bit = msg + session + last + epoch + dgram_id; em 259 bit = msg + last + snapshot + epoch.
- rtl-trp owns tap → ex_tx and ex_tx (per-lane or 2-beat).
- If a per-lane ex_tx wants per-lane streams out of the tap, the split goes after the tap, on rtl-trp's side. The
  arbiter needs nothing from ex_tx except bo_ready / bm_ready back-pressure.
- Agreed with rtl-trp (07:40): ex_tx keeps the tap's bo_* / bm_* input unchanged and becomes a 2-beat/cycle emitter
  (section below). The A2 frame then starts at ~49-50 instead of ~48 (per-lane), so p99 ≈ 630-640.
- Branches: rtl-trp's ex_tx RTL goes on ku5p-symtx, stacked on ku5p-symeng.

## Verification plan

1. **N = 1 build of the new source:** byte-identical to today on every existing bench (tb_ex, tb_model, tb_p90,
   HLS csim / cosim).
2. **N = 2, per engine:** the C++ model run per engine (allocation, match ids per the rules above) must be bit-exact
   to each engine's output stream in HLS csim and in RTL sim.
3. **N = 2 against N = 1, per symbol:** on one random stream, the OE stream per token and the MD stream per symbol
   must be equal up to a ref / match-id bijection (a side-by-side bench). Also: CLEAR / snapshot datagrams
   byte-identical, the MD seq gap-free, and session seqs contiguous.
4. **Pair case:** tb_p90 +TWO +TRACE, A2 aux as in the table.
5. **Mutants:** dispatch by the wrong symbol bit, no CLEAR / snapshot merge, no epoch barrier, arbiter switching
   mid-event, ref engine check off.
6. **Builds:** OOC util against base, then the full build with cdc_gate / RXCDC DATA.

Model / simcheck / protocol.md updates (items 1-4 above) are needed before HW.

Open for review: who updates `ku5p_exchange/model` and simcheck (verif?). And is the per-engine `'F'` capacity
acceptable, or should the slots stay one shared pool? A shared pool would need a cross-engine allocator, and
allocation would depend on timing, so it could not be bit-exact.

## ex_tx: 2 beats per core cycle (rtl-trp)

### Problem
ex_tx has one frame emitter. It writes 1 beat per core cycle into the per-lane TX FIFOs, for every lane in turn.

A 1-message OE frame is 90 B, which is 12 beats. With S_IDLE, S_REC and S_GAP added, each frame occupies the
emitter for 15 cycles.

In the pair case (breakdown_report §8) the trader's A2 waits behind A1 (32-46) and the client's 'E' (47-61). The
client's 'E' goes to a different lane, but it still holds the shared emitter.

### Options costed
| | per-lane (or 2 OE) emitters | **2-beat/cycle emitter (chosen)** |
|---|---|---|
| ordering | Concurrent frames need new rules: same session, same lane, and older-buffer-first across 2 emitters. MD copies interact with them. | **Unchanged.** It is one serial emitter, so the job order, `sseq` and the epoch beats stay exactly as on main. |
| assembly | 2 ping-pong OE buffers are not enough to keep 2 emitters busy: needs 3-4, plus ex_tap/ex_tx boundary changes. | Unchanged: 2 OE + 2 MD buffers. |
| read ports | `ob` / `mb` banks need a second read port per emitter (LUTRAM x2). | Two consecutive beats read 3 consecutive 64-bit message words. That is 3 distinct banks of the 4, one read each, so the read-port count is unchanged. |
| datapath | the header/beat mux x2, `tx_data` x2, plus a per-lane source mux | The header/beat mux goes to 128 bits. The IPv4 checksum moves into a 1-cycle prep stage, because beat 2 (the checksum) now leaves in cycle 1. |
| lane path | unchanged | Each lane's TX FIFO (`axis_async_fifo`, core -> lane clock) goes from 64 to 128 bits (keep 16), with an `axis_async_fifo_adapter` that narrows to 64 bits on the lane side. ex_txgate and link_port are unchanged. BRAM: 4 x 4096 x 147 b. Depth could drop to 2048 to keep the BRAM count, since a 40-message frame is 168 beats. |
| A2 frame start (pair sim timeline, with per-symbol engines) | ~47 (lane 1 free after A1) | **~49-50**: A1 32-39, client 'E' 40-47, A2 48-49 |
| risk | ordering bugs, which the per-session seq and token order would expose | width conversion (the last-beat keep on the upper half), checksum timing |

### Frame timing (2-beat)
Per frame: 1 cycle to select the job (S_IDLE), 1 prep cycle (checksum and header registers), ceil(nb/2) body cycles
(6 for a 1-message frame), and 1 cycle for the record. S_GAP is folded into the record cycle, because the full-flag
release must still precede the next job selection, and it does.

So a 1-message OE frame takes 9 cycles instead of 15. A 40-message frame takes 87 instead of 171.

The first beat reaches the lane FIFO at the same cycle as today. ex_txgate's 3-beat prefill (0x0010000E) is
reached 1 core cycle earlier.

However, the downsizer in `axis_async_fifo_adapter` (input wider: the FIFO is placed first, then `axis_adapter`)
registers its output. That can add 1 lane cycle. The net effect on a single 'A' is about -1..+1 cycle, to be
measured in tb_p90 before anything else.

The downsizer ends a beat early when the remaining keep is 0 and copies tlast. So a frame with an odd beat count
must carry keep = 0 in the upper half of its last 128-bit word. A mutant checks this.

### Session seq with frames in flight
There is still exactly one frame in the emitter at a time, so the session seq is assigned when that frame is chosen
(S_IDLE, `sseq[s] += count`), as today.

Datagrams are sent in the order their buffers closed (`o_first`). Per session, the seq is therefore gap-free and
increasing in send order. Cross-symbol reordering, which the user has approved, happens upstream in the arbiter, not
here.

If per-symbol engines interleave words of the same session, ex_tap closes the datagram at each change of source
engine or session. That gives more and shorter datagrams, which is legal.

### Interface (to agree with rtl-hls)
ex_tx keeps ex_tap's input unchanged: `bo_*`, one OE word per cycle, with `bo_dg[16]` marking the first word of a
datagram, plus `bo_close`. The arbiter feeds ex_tap; ex_tx does not see engines.

If the arbiter can deliver 2 OE words per cycle (both engines), ex_tap's tap rate becomes the next limit. Not
needed for the pair case: A2 and E1 come 10+ cycles apart.

### Verification
- tb_txorder (per-session seq order under random traffic and back-pressure): unchanged expectations.
- tb_ex and tb_model (bit-exact frames).
- tb_cttx0..5 with the 128 -> 64 adapter in front of the gate.
- tb_p90 +TWO for the A2 cycle.
- Mutants:
  - upper-half keep ignored on a frame with an odd beat count (tb_ex frame compare);
  - checksum taken a cycle late (tb_ex / tb_model);
  - REC/GAP fold releasing too late (tb_txorder).
