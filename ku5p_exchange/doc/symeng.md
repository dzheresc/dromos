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
  - **FIFOs:** one 32 × 288 FIFO per engine (LUTRAM). **0 added cycles (S3, a requirement):** when the target FIFO
    is empty and the engine is ready, the word goes straight to the engine combinationally, as ex_merge's BYPASS.
    The FIFO pointers have a synchronous reset from core rst, and nothing asynchronous reaches their next state.
  - **Back-pressure:** the tap accepts an input only when its target FIFO(s) have room. A full E0 FIFO can block E1
    (head of line); with 32 entries this happens only under overload, as today's single input FIFO does.
- **ex_earb (output arbiter), one per stream:**
  - **OE (review-am B1):** per word. When only one engine has a word, it goes. When both have one, they alternate
    word by word (round-robin). Each engine's own order is kept.
    - Why not hold until `last`: order 1's E0 output runs A1 (29, last = 0), the client 'E' (36), then the trader 'E'
      (51, last). Holding would keep A2 (E1, ready at 43..45) until ~52, after the trader's E1.
    - Why not "sticky while the head is valid" (the first RTL, 49a4fe9): under ex_tx back-pressure an engine's head
      stays valid for a whole run. In tb_p90 sweep6, order 1 sweeps 6 resting orders (a 13-word OE run), and A2 waited
      11 transfers (168 cycles), aux 213, the same as one engine. With round-robin A2 aux is 48; the measured hold is
      1 transfer (review-am's bound ≤ 4; asserted in tb_p90 and tb_earb). Mutant MUT_EARB_STICKY restores the hold.
    - What changes downstream: only the packing. The tap closes a datagram on a session change or an idle cycle, and
      the per-session seq stays gap-free in send order.
  - **MD:** switch only at `last`. An event stays contiguous with its `'Q'` last, and an event's datagram packing is
    unchanged.
  - **Log:** any order. One record per cycle.
  - **0 added cycles (S3):** when only one engine has output, its words reach the tap through an unregistered path.
  - **Into the tap:** the formats are unchanged, so the tap makes datagram boundaries, ids and log copies as today.
  - **Shared rules:** CLEAR and snapshot use the tagged merge below, in both streams.
- **PR gate (S3):** tb_p90 single 'A' must be 243.2 ns / aux 32 or better (main). Anything slower blocks the PR.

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
3. **OE across symbols** may interleave, as the user allowed above. **Tokens (S1, lead's decision):**
   - protocol.md requires order tokens to be unique per session, as OUCH-style protocols do.
   - The per-token guarantee holds for well-formed traffic: a token's messages carry one symbol, so they all go to one
     engine.
   - Routing facts for the rest:
     - a message with a bad symbol or an unknown type goes to E0, which sends a 'J' (`'S'` / `'T'`);
     - an `'X'` goes to the engine of the symbol it carries, so a mismatched `'X'` symbol gives `'R'` from that
       engine.
   - Such a 'J' / 'R' may cross another symbol's responses on the same session, including those for a reused token.
   - simcheck keys its order checks per (session, symbol, token) (verif-am).
4. **MD across symbols** interleaves at event granularity, in arrival order at the arbiter. MD seq is still assigned at
   send (gap-free per lane), and per-symbol event order is the engine's order, which is what the L3 replay needs.
   CLEAR and snapshot stay exactly as specified (below).

## CLEAR, snapshot, epoch (kept bit-exact on the wire)

- **OE: epoch barrier only.** The CLEAR's OE `'C' 'K'` words (tagged [278], informational) pass like any OE word,
  in each engine's own order: per symbol, bids then asks, best first. OE for different symbols may interleave (user
  rule), so they are identical to N = 1 per (session, symbol).
  - S2's OE key merge (by symbol) was built first and deadlocked with live traffic on the real engines (tb_clr):
    - E0's MD `'Q'` (key (Q, sym 0)) waited, correctly, for E1's remaining MD `'X'`s (key (X, sym 1));
    - E1 could not emit them: its HLS was blocked writing an OE `'C'`, which waited in the OE merge for a head
      from E0;
    - E0 had none: its OE epoch beat only comes after its MD `'Q'`s.
  - The engine writes OE and MD alternately, so two key merges on two streams can wait on each other. Mutant
    MUT_EARB_OEMERGE restores the OE merge; tb_clr then never completes the CLEAR.
- **MD merge rule.** Engines tag their CLEAR MD words (md [259]: `'X'`, `'Q'`); snapshot `'Q'`s are tagged by their
  snapshot bit.
  - Untagged heads pass as usual. A tagged head waits until every engine's head is tagged, or is its epoch beat
    (CLEAR), or until every engine has a snapshot head.
  - The merge then emits the smallest key among the heads. Each engine's tagged words are already in key order, so
    this is a merge of sorted streams.
  - An engine with no orders has only its epoch beat, which counts as the highest key.
- **MD keys (S2):**
  - **CLEAR:** (`'X'` before `'Q'`, sym). That gives `X…X` in symbol order, then `Q Q` in symbol order, never
    interleaved per symbol.
  - **Snapshot:** sym, so the N engines' `'Q'`s form **one** datagram of NSYM `'Q'`s in symbol order.
- **`last` (S2):** the arbiter clears `last` on every merged MD word except the final one, for CLEAR and for the
  snapshot. An engine's run ends at its epoch beat (CLEAR) or at its word with `last` (snapshot).
- **Epoch barrier (S2).** Exactly **one** OE epoch beat and **one** MD epoch beat go on, only when every engine
  presents its own; the other engines' beats are dropped.
  - Each engine's CLEAR-done state record (0x20 code 1) is held until both epoch beats have gone.
  - Exactly one CLEAR-done record goes on per CLEAR, with the summed cancel count. simcheck counts it as the epoch
    change and checks that the L3 book is empty at it.
- **Verified with live traffic on the real engines** (tb_clr + clr_compare.py; run_clr.sh): the same input
  stream through NENG = 1 and NENG = 2 gives
  - snapshot datagrams byte-identical;
  - the CLEAR's MD datagrams byte-identical (refs mapped by token, ts masked);
  - OE `'C' 'K'` identical per (session, symbol);
  - per-symbol MD equal up to a ref / match-id bijection;
  - one CLEAR-done record and one epoch beat per stream.

  Mutants FAIL: MUT_EARB_NOMERGE (2 / 2 / 2), MUT_EARB_NOLASTCLR (snapshot split 3 + 1), MUT_EARB_OEMERGE
  (deadlock), MUT_EARB_LOGNOEP / MUT_EARB_LSUM0 (the CLEAR-done record before the epoch beats / without the summed
  count).
  - Scenarios: CLEAR mid-traffic; engine 1's book empty at the CLEAR; CLEAR ~2 µs before a snapshot. All have IOCs
    in flight and engine log records (HALT writes) right before and after the CLEAR.
  - tb_clr also checks that the CLEAR-done aux equals the 'X' and 'C' 'K' counts. With NENG = 2 it also checks that
    every 'C' 'K' / 'X' copy is logged before the record. NENG = 1 does not guarantee that order: the engine writes
    the record before its epoch beats, and under ex_tx back-pressure the tap can log it before the last copies.
  - clr_compare checks two-way ref / match-id bijections and the OE per-session seq (gap-free, new epoch from 1,
    every 'C' 'K' in the old epoch).
  - The MD `last` clear of a CLEAR merge is exercised by tb_earb only: on the real engines a CLEAR's 'X' / 'Q' never
    carry `last` (MUT_EARB_NOLASTCLR fails tb_clr on the snapshot half).
- **tb_earb** (stub engines): one sequential writer per engine across OE / MD / log, in the HLS write order (the
  CLEAR tail: last 'C', last 'Q', CLEAR-done record, OE epoch, MD epoch), with OE runs up to 15 words and bursty
  back-pressure.
  - Output buffer DEPTH 2 (register_mode=both) and 1 PASS, with the round-robin hold ≤ 1 transfer.
  - **DEPTH 0 deadlocks on the CLEAR-done record**, as expected (EXPECT_DEADLOCK run): engine 1 is blocked writing
    it, and engine 0's MD 'X' / 'Q' waits for engine 1's MD. That is review-am's S1.
  - Mutants FAIL: STICKY (hold 12), LAST (B1 idle), NOLASTCLR, MDWORD, NOMERGE, OEMERGE.
- **Deadlock freedom relies on the engine's output register slices (review-am S1).** ex_earb holds an engine's
  CLEAR-done log record (written before its epoch beats) until both epoch beats have gone, and its OE epoch beat
  until every engine presents its own (the engine writes its MD epoch beat after it). Both only work because the
  AXI-Stream outputs have register_mode=both, now explicit on the pragmas (match_engine.cpp, comment in me_types.h;
  the repackaged IP HDL is byte-identical: it was the default). An engine without an output skid would deadlock
  here; tb_earb's 0-deep stub writer shows it.
- **Engine state.** Each engine resets its own match id, free list and high-water mark. The session table stays in
  ex_merge, as today.
- **Book full (nit).** EV_BOOK_FULL and its `full_logged` latch are per engine. Each engine logs its own first `'F'`
  since one of its slots was last free, with aux = its capacity 16384 / N. That is the engine code at 900c477.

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

## Expected A2 path (S4; all columns assume B1 is fixed)

Basis:
- **Cycles:** 6.4 ns core cycles from order 1's lane-1 MAC RX first beat, as in breakdown_report §8's tb_p90 +TWO
  +TRACE (sim): orders 14 cycles apart, A1 frame 32..46.
- **A2 aux:** frame start + 7 − 14 cycles, §8's definition.
- **RTT:** the bd scale of §11 (HW, GOAL run on 0x00100012). Pair-class RTT = 813 (p99 today) − 6.4 ns × (63 − A2 aux).
  63 is A2's aux on current main in tb_p90 (NENG = 1). §8's 70 was measured on older images; the first version of
  this table used it and was 45 ns too optimistic. All-orders p99 = max(pair class, single class ~608).
- **Measured (49a4fe9, tb_p90, NENG = 2, today's 1-beat ex_tx):** A2 aux **48**; A1 32, E1 78, E2 107 in send order;
  single 'A' unchanged at 243.2 ns / aux 32.
- The table rows below are the §8 cycle reasoning (A1 frame 32..46). The measured A2 frame starts at 55 on the 1-beat
  ex_tx, not 62: the client's 'E' frame went ahead of A2's on lane 2 earlier.

| step | base (main) | E0/E1 + today's 1-beat ex_tx | E0/E1 + rtl-trp's 2-beat ex_tx | E0/E1 + per-lane ex_tx (not chosen) |
|---|---|---|---|---|
| order 2 into its engine | 40 (E0, busy on order 1 until 52) | 40 (E1 idle, 0-cycle bypass) | 40 | 40 |
| A2 leaves its engine (ME_FAST +3) | 61 | 43 | 43 | 43 |
| A2 word passes the tap | 61 (after E1 at 51) | 43 (**before** the trader's E1 at 51, B1) | 43 | 43 |
| A2 frame start, lane 1 | 77 (behind E1's frame) | 62 (shared serializer: client 'E' 47..61) | **~50..51** (A1 32..40, client 'E' 41..49) | ~47 (lane 1 free after A1) |
| A2 aux (cycles) | 70 (§8) / **63 measured on main** | ~55 / **48 measured** | ~41..42 (≈ 1-beat − 7) | ~40 |
| pair-class RTT p99 (ns, bd; 813 − 6.4 × (63 − aux)) | 813 | **~717** (measured aux) | **~670..677** | ~662 |
| all-orders p99 (ns, bd) | 800 | ~717 | **~670..677** | ~662 |

- The trader's E1 (E0, 51) then follows A2 on lane 1, which the user rule allows.
- **p50:** unchanged, because ex_disp and ex_earb add 0 cycles on the single path (S3). It is gated in tb_p90:
  single 'A' 243.2 ns / aux 32.
- **The 2-beat ex_tx** also shortens a single frame (15 → 9 cycles) without moving its first beats (rtl-trp's
  section).
- **§8 had ~680** for a similar frame start. That figure was taken on the pre-v0.3 images; the RTT above is rebased to
  the GOAL run's 813 / 608.

## Boundary with rtl-trp (ex_tx)

- I own ex_disp, both engines and ex_earb, up to and including the tap's eo / em / el inputs. Those formats are
  unchanged: eo 278 bit = msg + session + last + epoch + dgram_id; em 259 bit = msg + last + snapshot + epoch.
- rtl-trp owns tap → ex_tx and ex_tx (per-lane or 2-beat).
- If a per-lane ex_tx wants per-lane streams out of the tap, the split goes after the tap, on rtl-trp's side. The
  arbiter needs nothing from ex_tx except bo_ready / bm_ready back-pressure.
- Agreed with rtl-trp (07:40): ex_tx keeps the tap's bo_* / bm_* input unchanged and becomes a 2-beat/cycle emitter
  (section below). The A2 frame then starts at ~50-51 instead of ~47 (per-lane), so p99 ≈ 670-677 (table above,
  basis corrected to main's measured A2 aux 63).
- Branches: rtl-trp's ex_tx RTL goes on ku5p-symtx, stacked on ku5p-symeng.

## Verification plan

1. **N = 1 build of the new source:** byte-identical to today on every existing bench (tb_ex, tb_model, tb_p90,
   HLS csim / cosim).
2. **N = 2, per engine:** the C++ model run per engine (allocation, match ids per the rules above) must be bit-exact
   to each engine's output stream in HLS csim and in RTL sim.
3. **N = 2 against N = 1, per symbol:** on one random stream, the OE stream per token and the MD stream per symbol
   must be equal up to a ref / match-id bijection (a side-by-side bench). Also: CLEAR / snapshot datagrams
   byte-identical, the MD seq gap-free, and session seqs contiguous.
4. **Pair case:** tb_p90 +TWO +TRACE.
   - A2 aux as in the table.
   - **A2's word passes the tap before the trader's 'E' from order 1 (B1).**
   - Single 'A' 243.2 ns / aux 32 or better (S3).
5. **Mutants:**
   - MUT_EARB_LAST: the OE arbiter switches only at `last`. It must FAIL the B1 check.
   - MUT_EARB_STICKY: the OE arbiter stays on an engine while its head is valid. It must FAIL the sweep6 A2 bound
     and the hold bound.
   - Dispatch by the wrong symbol bit.
   - No CLEAR / snapshot merge.
   - No epoch barrier, or two epoch beats.
   - `last` not cleared in a merge.
   - The MD arbiter switching mid-event.
   - The ref engine check off.
   - A registered ex_disp / ex_earb path: it must FAIL the single-'A' gate.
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
| datapath | the header/beat mux x2, `tx_data` x2, plus a per-lane source mux | The header/beat mux goes to 128 bits. The IPv4 checksum keeps today's 2-cycle pipeline (beats 0-1), and the word carrying it (beats 2-3) is written one cycle later: a 1-cycle hole after word 0 (see below). |
| lane path | unchanged | Each lane's TX FIFO (`axis_async_fifo`, core -> lane clock) goes from 64 to 128 bits (keep 16, depth 2048, about the same BRAM). On the lane side a combinational 2:1 half-select feeds ex_txgate: upper half when the lower half has been taken, a pop on the last half, tlast/tuser only on the last half. It is **not** `axis_async_fifo_adapter`, whose registered downsizer adds 1 lane cycle (+6.4 ns, measured). ex_txgate and link_port are unchanged. |
| A2 frame start (pair sim timeline, with per-symbol engines) | ~47 (lane 1 free after A1) | **~50-51**: A1 32-40, client 'E' 41-49, A2 50-51 |
| risk | ordering bugs, which the per-session seq and token order would expose | width conversion (the last-beat keep on the upper half), checksum timing |

### Frame timing (2-beat) and the single 'A' (hard constraint: not 1 cycle slower)
Per frame, a 1-message OE frame (12 beats) takes 9 cycles instead of 15:
- 1 cycle to select the job (S_IDLE, as today);
- the body: word 0 (beats 0-1), a 1-cycle hole, then words 1-5 (beats 2-11);
- 1 cycle for the record, with S_GAP folded into it.

Today the beats land at body cycles 0, 1, 2, 3, ... With the 2-beat emitter, beats 0-1 land at cycle 0 and beats 2-3
at cycle 2. Beat 2, the third beat, therefore reaches the lane FIFO at the same core cycle as today.

The hole keeps today's 2-cycle checksum pipeline, so there is no new timing path. ex_txgate starts a frame at 3 beats.

**Measured (CDC + ex_txgate micro-bench, xsim 2024.2).** A 12-beat frame was written by the current 64-bit FIFO at
1 beat/cycle, against the 128-bit FIFO with the half-select at the 2-beat schedule above. The core and lane clocks
were 156.25 MHz at 8 phases (0 .. 5.6 ns).

| path | gate first beat | last beat |
|---|---|---|
| current 64-bit FIFO | 51.9-57.6 ns from the first write | |
| 128-bit FIFO + half-select | **identical at every phase (delta 0.0)** | identical |
| 128-bit FIFO + `axis_async_fifo_adapter` | **+6.4 ns at every phase** | |

The adapter variant is therefore rejected. Hence the single 'A' is unchanged by construction. The gate on the RTL is
tb_p90 single 'A' **equal to main (243.2 ns, 'A' aux 32) or better**; anything slower blocks the PR.

### Session seq with frames in flight
There is still exactly one frame in the emitter at a time, so the session seq is assigned when that frame is chosen
(S_IDLE, `sseq[s] += count`), as today.

Datagrams are sent in the order their buffers closed (`o_first`). Per session, the seq is therefore gap-free and
increasing in send order. Cross-symbol reordering, which the user has approved, happens upstream in the arbiter, not
here.

ex_tap closes a datagram on a session change, `last`, 40 messages, or a cycle with no OE word. The OE arbiter (ex_earb,
after review-am's B1) switches engines per word, whenever the current engine has no word ready, so the two engines'
words can interleave. Nothing changes in the tap or in ex_tx for that: an interleave only changes the packing (more,
shorter datagrams wherever the session changes between consecutive words), and the per-session seq stays gap-free
in send order. With more datagram closes, ex_tx's two OE assembly buffers can fill sooner; tb_p90 +TWO reports
whether A2 then waits for a free buffer (`bo_ready` low), and tb_txorder gets a case with two engines' words of one
session interleaved per word.

### Overtake: decided upstream, sent in arrival order
- **ex_tap** passes OE words to ex_tx in the order the engine stream presents them (`eo_*` -> `bo_*`, one word per
  cycle, no reordering). It closes a datagram at a session change, at `last`, at 40 messages, or on an idle cycle.
  Nothing in it orders by session or by engine.
- **ex_tx** sends datagrams in the order their buffers closed (`o_first`). It never reorders.
- **Today's "E1 before A2"** is produced only inside the single HLS engine. It finishes order 1, which emits E1 at
  cycle 51, before it emits A2 at 61. That order is not enforced in ex_tap or ex_tx.
- **With per-symbol engines** the overtake is the arbiter's choice. Whichever engine's word reaches ex_tap first gets
  the lower session seq.
- **Two limits that remain:**
  - ex_tx has 2 OE datagram buffers. If both are full, A2 waits for a buffer to free (`bo_ready` low), but it is not
    reordered behind anything it overtook upstream.
  - An open datagram for the same session (E1 words still streaming) takes A2's word into the same datagram only if
    they are back to back. That is legal, and it puts A2 in E1's frame, not after it.

### Interface (agreed with rtl-hls, fe14915)
ex_tx keeps ex_tap's input unchanged: `bo_*`, one OE word per cycle, with `bo_dg[16]` marking the first word of a
datagram, plus `bo_close`. The arbiter feeds ex_tap; ex_tx does not see engines.

If the arbiter can deliver 2 OE words per cycle (both engines), ex_tap's tap rate becomes the next limit. Not
needed for the pair case: A2 and E1 come 10+ cycles apart.

### Verification
- tb_txorder (per-session seq order under random traffic and back-pressure): unchanged expectations.
- tb_ex and tb_model (bit-exact frames).
- tb_cttx0..5 with the 128-bit FIFO and the half-select in front of the gate.
- Lane-clock timing of the half-select path (FIFO read data -> half mux -> ex_txgate's skid memory / m_tdata):
  - axis_async_fifo always registers its RAM read in m_clk (`m_axis_pipe_reg`, axis_async_fifo.v:669), BRAM or LUTRAM,
    so the half-select is lane-clock register-to-register logic, not a crossing: no RXCDC-style gate is needed;
  - the OOC check reports its lane-clock WNS (ex_txw d9e5270 + ex_txgate, routed: FIFO in 9 RAMB36 per lane, lane
    WNS +3.070 ns, +3.184 ns from the BRAM through the half-select).
- tb_p90 +TWO for the A2 cycle.
- Mutants:
  - upper-half keep ignored on a frame with an odd beat count (tb_ex frame compare);
  - checksum taken a cycle late (tb_ex / tb_model);
  - REC/GAP fold releasing too late (tb_txorder).
