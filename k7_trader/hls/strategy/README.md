# strategy (HLS): design note

Status (2026-11-30): v0.4 on tx-hls-timing (timing margin and latency, see "v0.4" at the end). This
header is the current state; the sections further down are history, and their numbers are those of
their own version.
- Bit-exact against `tr::Strategy` in C-sim, co-sim (`ap_ctrl_hs` variant) and the deployed
  `ap_ctrl_none` RTL (`./run.sh rtl`: isolated and stress, 20000 events each).
- Input read → order TVALID (`./run.sh rtl` isolated, `LAT` line): **6-10 cycles, mean 7.28**
  (v0.3: 10-14, mean 11.28, same harness). It depends on the symbol: each lower-numbered symbol
  costs one skip state.
- Shell sim (`sim/run_sim.sh hls`) t2t: **25/37/27.5** cycles min/max/mean (v0.3: 29/41/31.5).
- Resources (csynth): 20.7k LUT, 18.0k FF, 4 DSP, 0 BRAM; estimated slack +0.04 ns at 6.2 ns with
  22 % uncertainty.
- OOC post-route **WNS +0.512 ns, WHS +0.020 ns** (v0.3: +0.253). The worst paths are logic (the
  evaluation compares, the log record mux behind the stream regslices), not FSM fanout.
  - This does not include the combinational paths at the shell boundary (see v0.3 below); the full
    shell build is the timing gate.

The design note below predates the interface decisions; the "v0 as built" and later sections are
authoritative for their versions, this header for the current one.

This is the k7_trader fair-value strategy core, in Vitis HLS 2024.2 C++ and free-running
(`ap_ctrl_none`).
- Part: **xc7k325t-ffg676-2**, the part k7_link's build.tcl uses.
- Clock: **6.2 ns**, the K7 core clock, a gated 161.13 MHz.
- Rules: `../../../ku5p_exchange/doc/architecture.md` "Strategy core: interface and exact rules".
- Golden model: `../../model` (`tr::Strategy`, verif), compared bit for bit.

## Interface

| port | dir | type | content |
|---|---|---|---|
| `in` | in | `hls::stream<ap_uint<409>>` | `[255:0]` msg, `[383:256]` tag `{rx_ts_cycles[63:0], peer_ip, peer_port, dgram_id}`, `[399:384]` flags (`[0]` MD, `[1]` first, `[2]` last, `[3]` gap, `[4]` epoch change, `[5]` snapshot, `[15:8]` epoch), `[408:400]` dep (FCS speculation, k7_trader/README.md; copied into the orders, not in the model) |
| `prm` | in | `hls::stream<ap_uint<64>>` | parameter write `{value[31:0], sym[15:0], id[7:0]}`, one beat per BAR0 write (**see the proposal below**) |
| `orders` | out | `hls::stream<ap_uint<288>>` | `[255:0]` IOC `'O'` message, `[287:256]` aux = t2t start (low 32 bits of the triggering input's `rx_ts_cycles`, 0 for a parameter write) |
| `log` | out | `hls::stream<ap_uint<512>>` | 64-byte record with kind, code, byte 11 and words set. `ts`, `component`, `log_seq` and `dgram_id` are 0, for the shell to fill |
| `now_ns` | in (ap_none) | 64 | trader clock in ns, sampled once per event |

**Proposal: parameter writes as a stream, not a pulse.** The core is not II=1 for every event (a
global write evaluates 4 symbols). A one-cycle `param_wr` pulse sampled by `ap_none` could
therefore be missed while the core is busy. A 1-deep stream (`prm`) is the same 6 wires plus a
valid/ready pair, and the shell turns each BAR0 write into one beat. The read-only register file
stays in the shell for BAR0 reads.
- The core keeps its own, clamped copy of each value. That copy is what the model uses: `clip`
  clamped to 2^20-1, `max_pos` to 2^31-1, the timed-out latch.
- If `prm` and `in` both have data, the parameter goes first. The two sources have no defined
  order in hardware anyway.

## State (all registers / LUTRAM; the K7 has no URAM and the state is tiny)

| per symbol (×4) | bits |
|---|---|
| params: fv 32, edge 32, clip 20, max_pos 31, enable 1 | 116 |
| last top: flags 2, bid px/qty, ask px/qty (4 × 32), known 1 | 131 |
| position (int64), timed-out latch | 65 |
| outstanding: active, token 32, side 1, fv 32, filled 32, sent_ns 64 | 162 |
| late (last timed-out order): active, token, side, fv, filled | 98 |

Global state:
- `kill`, `user` 16, `rate` 32, and `ack_ns` = ack_timeout_us × 1000 (computed at the write, so
  the per-event check is a subtract and compare);
- the rate window index, the count within the window, and `next_token` 32.

That is about 2.3k FF in total. The realised edge per side is not in the core interface, so v0
leaves it out; it can come back as ap_none outputs if R3's shell wants the registers.

## Processing (one event per call)

1. **Timeouts:** 4 parallel `now - sent > ack_ns` checks (skipped if ack_ns = 0). In symbol order,
   each hit logs 0x30/3, moves the order to `late`, and sets the latch.
2. **Event:**
   - parameter: clamp, store, log 0x20/1, then evaluate (one symbol, or 0..3);
   - MD: gap/epoch → all tops unknown + 0x20/2; a `'Q'` for a symbol below NSYM → store the top and
     evaluate;
   - OE: match by (symbol, token) against `late`, then the outstanding order. `'E'` moves the
     position (0x20/3) and a final response ends the order (0x20/4); otherwise 0x30/1 or 0x30/4.
3. **Evaluate:** the checks run in parallel, and a priority encoder picks the first failing one:
   top unknown, kill, disabled, outstanding, edge, position (`q ≤ 0`), rate, fired.
   - Edge uses 34-bit signed `fv ± edge`, buy first.
   - `q = min(touch, clip, max_pos ∓ pos)` in 65-bit signed.
   - Rate: `w = floor(now / 1e6)`, computed from `now_ns` at event start by an exact reciprocal
     multiply (`(now >> 6) × ceil(2^72 / 15625) >> 72`, 58×59 bits, about 12 DSP48, 3-4 pipeline
     stages). It runs in parallel with decode, so it adds no latency to the `'Q'` path. A
     **simpler option** for the shell: pass `now_ms` = floor(now_ns / 1e6) next to `now_ns`. An RTL
     counter makes that trivially and bit-exactly, and saves the DSPs.
   - Fired: one 0x10/1 record and the order beat. Every other outcome writes one 0x10 record.

## Expected latency and throughput

- **`'Q'` in → order out: about 6-8 cycles** (≈ 37-50 ns at 6.2 ns). That covers the stream read,
  decode, the timeout compares, the edge/min/room logic over 2 stages, rate, and the order write.
  It is single digit.
- **Throughput: about 6-8 cycles per message in v0** (one event at a time). Inputs arrive at most
  one 32-byte message per **4 beats** (64-bit AXIS), so 4 cycles per message is the line-rate
  bound. Strict II = 1 is not needed.
  - Most MD messages are L3 `'A'`/`'E'`/`'X'`, which the core just ignores. That path is about 3
    cycles, so the shell's input FIFO keeps up, and v0 is fine for a 1-`'Q'` datagram.
  - If cosim shows the Q path above 4 cycles per message, v1 pipelines the event path to II = 4.
    Only the per-symbol state feeds back across events.
- A global parameter write takes about 4 × 2 cycles more (4 evaluations, each with a log record).

## Resources (estimate, xc7k325t: 203k LUT, 407k FF, 445 BRAM36, 840 DSP)

- LUT 3-5k, FF 3k, BRAM 0, DSP about 12 (the rate divider; 0 with `now_ms`).
- The timing risk at 6.2 ns is the edge/min/room chain (34-bit compares, 65-bit adds). It gets
  split over 2 stages.

## Verification plan (same pattern as match_engine)

- The TB drives a random stream:
  - `'Q'`s, both sequenced and snapshot, and L3 noise;
  - gaps and epochs;
  - parameter writes, including bad ids/symbols and the clamp edges;
  - exchange responses to the core's own orders: A/E/C/J with random delays, timeouts, late
    responses and unmatched responses.
- Each event goes to the DUT and to `tr::Strategy` (copies off), with ts/component zeroed in the
  model's records. Orders + aux and log words are compared bit for bit.
- Mutation checks and a `run.sh regress` (seeds + co-sim), and the TB reports the cycles from `'Q'`
  to order in co-sim.

## v0 as built

Files:
- `st_types.h`: stream words and codes.
- `strategy.cpp`: the core.
- `tb/tb_strategy.cpp`: random events, comparison, the TB exchange.
- `tb/model_adapter.h`: `tr::Strategy` producing the core's exact words.
- `tb/golden_model.cpp`: compiles the model's `strategy.cpp` under another name.
- `hls_config.cfg`, `hls_config_cosim.cfg`, `run.sh` (`./run.sh regress`).

Interface, as R3's shell expects it (`k7_trader/README.md` "Strategy core interface"):

| port | HLS | content |
|---|---|---|
| `in` | **ap_fifo** 400 (v0.2) | msg `[255:0]`, tag `[383:256]` = `{rx_ts_cycles, peer_ip, peer_port, dgram_id}` MSB first (rx_ts at `[383:320]`), flags `[399:384]`. Wiring to the shell: `in_r_dout` = TDATA, `in_r_empty_n` = TVALID, `in_r_read` = TREADY (asserted only while empty_n). No register slice: the shell's FIFO output flop drives the core directly |
| `prm` | axis 48 | `[7:0]` id, `[15:8]` sym, `[47:16]` raw value (the core clamps). The shell's FIFO is 8 deep. A parameter write goes before a waiting input |
| `orders` | axis 298 | `'O'` message, `[287:256]` aux, `[288]` auxv (1 when a market input fired it), `[297:289]` dep of the last MD input taken (2026-12-01, FCS speculation) |
| `log` | axis 512 | record with ts, component and log_seq left 0 |
| `ev` | **axis** 8 (registered) | one beat per evaluation. The shell's `ev_v` is `ev_TVALID` and `ev_code` is `ev_TDATA[3:0]`; tie `ev_TREADY` high (changed from ap_fifo in v0.1: its full_n → din path was combinational) |
| `now_ns`, `now_ms` | ap_none 64, **registered in the core** (v0.1) | levels, latched once per event. `now_ms` is the shell's exact counter, so no divider is needed. The core samples them through an input register, one cycle late; C-sim and the model see the same value |
| `pos_o` / `eb_o` / `es_o` | ap_none 128 / 256 / 256 | position (s32 per symbol) and realised edge of buys / sells (s64 per symbol) |
| `n_timeouts` / `n_late` / `n_unmatched` | ap_none 32 | the model's `Stats::timeouts` / `late` / `unmatched` (an unmatched `'E'`, 0x30/5, is not counted in `n_unmatched`) |

Rules follow the model on main:
- now_ns and now_ms are latched per event.
- The strict timeout is checked before the input is applied.
- Every `'E'` moves the position. An unmatched `'E'` uses its own side and the current fv; a side
  other than B/S moves nothing.
- 0x10 records are deduplicated: written when the order fires or the reason changes for that
  symbol. Every evaluation gives an `ev` beat.
- Log fields: side in `peer_port` bits 15:8, byte 11 reserved.

Assumptions:
- `now_ns` never goes backwards, which is true for a free-running counter.
- The shell drops duplicate or replayed OE response datagrams (per-session seq not ahead of the
  last one seen) before the core sees them. So a duplicate cannot double-count fills, and the core
  does not check this.

Co-sim:
- It needs `ap_ctrl_hs` (Vitis rejects co-sim of `ap_ctrl_none` with scalar ports).
- It also needs a different event selection. The real core waits until `prm` or `in` has data
  and takes `prm` first. The co-sim stream feeder never presents data to a core that polls
  `empty()` before reading: it hung at transaction 0. So the co-sim build (`-DST_CTRL_HS`) gets a
  `cosim_prm` argument that says which stream holds the call's event, and reads it blocking.
- Everything after that choice is the same code. C-sim runs the real polling version.

### Results (2026-11-29, agentic VM node 1, xc7k325t-ffg676-2, 6.2 ns)

| step | result |
|---|---|
| `./run.sh regress` (429 s) | PASS |
| C-sim, ST_N=300000, seeds 1, 2, 3 | bit-exact on orders + aux/auxv and the log words, plus ev counts per code, pos/edge outputs and the 3 counters after every event; now_ms checked equal to floor(now_ns/1e6) |
| C-sim, seed 7, now starting at 2^60 | PASS |
| Co-sim, ST_N=3000 (mixed) | PASS |
| Co-sim, ST_QLAT=1 (every `'Q'` fires, each order canceled right away) | PASS. Per-transaction latency: **11 cycles per firing `'Q'` event**, 5 per `'C'` response, about 9-12 per parameter write (24 for a global write, which evaluates 4 symbols) |
| Vivado 2024.2 OOC synth + place + route (`./run.sh ooc`, `ooc_impl.tcl`), 6.2 ns | **post-route WNS +0.135 ns, WHS +0.081 ns**, all constraints met; 17.4k LUT, 19.9k FF, 0 BRAM. The worst paths are fanout, not logic: the FSM state register drives the clock enable of the 256-bit stored-top register (0 logic levels, 5.5 ns of routing) |
| C-synth | slack +0.03 ns (est., clock uncertainty 12 %), Fmax est. 184 MHz; 16.4k LUT (8 %), 19.1k FF (4 %), 4 DSP (the realised-edge multiply), 0 BRAM |

Coverage, seed 1:
- every decision code, deduplicated and counted;
- every log code (0x20/1-4, 0x30/1-5);
- about 4.5k orders, with responses: `'A'`, partial `'E'`s, `'C'`, `'J'`;
- 5 % of orders never answered, so the timeout fires, and late answers arrive after it;
- stray responses, including unmatched fills with B / S / other sides;
- bad parameters and the clamp edges;
- timeouts landing exactly on the `now - sent = ack` boundary and 1 ns after it.

Mutation checks (each must fail; all six do):
- rate `>=` → `>`;
- timeout `>` → `>=`;
- edge `<=` → `<`;
- dedup off for one code;
- unmatched-fill side check removed;
- late fill using the current fv instead of the order's;
- (added after verif's PR #43 review) a late `'J'` that does not end the late state: caught now that
  a second final response can follow a `'J'`;
- the edge product truncated to 48 bits: caught by stray `'E'`s with qty near 2^32 and price 0 or
  2^32-1.

Position and edge sums are 64-bit two's complement and wrap, as in the model (architecture.md
"Position and edge"). The `d · q` product is 34 × 34 bits truncated to 64.

**Latency.** The order beat is written about **7 cycles after the input is read** (≈ 43 ns). That
comes from the HLS schedule of the `'Q'` path: input read → timeout compares → decode → 3 rule
stages → order write. The rest of the 11-cycle event is the deduplicated 0x10 record and the
status outputs, written after the order. The rule takes 3 stages, as R3 found it needs.

**Throughput.** One event at a time:
- 11 cycles per firing `'Q'`;
- about 5 for ignored L3 messages and responses.

A `'Q'`-only datagram therefore runs below one message per 4 beats while it fires. The shell's
input FIFO absorbs this; pipelining across events is a v1 item if needed.

**Resources** are higher than the note's estimate (3-5k LUT). The causes are the 4 unrolled
evaluations of a global write and the 512-bit log record muxes. It is still 8 % of the K7.

## v0.1 (tx-hls-ooc): timing under realistic boundary constraints

Changes, all bit-exact against the model (`./run.sh regress` PASS: 3 × 300k, now at 2^60, co-sim 3k,
latency co-sim):
- The stored top is 200 bits instead of the whole 256-bit `'Q'`: flags, 4 fields, ts. The 0x10
  record's msg is rebuilt from it. This assumes a `'Q'`'s reserved bytes are 0, as protocol.md
  says they are sent.
- `fv − edge`, `fv + edge` and the position room `max_pos ∓ pos` are kept as registers. They are
  updated at the parameter write or the fill, so the `'Q'` path has no 35/64-bit add in front of
  its compares.
- The ap_none levels are registered at the core boundary (`register`). Co-sim uses plain ap_none,
  because it hangs at transaction 0 with registered levels.
- `ev` is axis with a regslice.
- The realised edges are kept only in the packed output registers. A separate `eb`/`es` array
  next to them lost its accumulated value in co-sim (RTL ≠ C, cause not isolated); this form is
  verified.
- HLS clock uncertainty is 22 % (was 12 %), so the scheduler leaves more margin for routing.

OOC (`./run.sh ooc`, `ooc_impl.tcl`, `ooc_wrap.v`):
- Every core port gets a flop in `ooc_wrap.v`, as in R3's shell: AXIS FIFOs and skid buffers, and
  ap_none level registers at the boundary. The wrapper's own ports are false paths, so the boundary
  budget is just clk-to-Q + route + setup.
- Clock: 6.2 ns with 0.15 ns uncertainty.
- Flow: Explore directives, forced replication of nets with more than 150 loads, and post-route
  phys_opt.

| | result |
|---|---|
| post-route WNS / WHS | **+0.337 ns / +0.005 ns**, all constraints met |
| worst path | the buy-room register update `max_pos − pos` (64-bit, 12 CARRY4, at a fill / max_pos write), not the `'Q'` path |
| utilization (with the wrapper's ~2.7k boundary flops) | 21.0k LUT, 24.2k FF, 4 DSP, 0 BRAM; csynth for the core alone: 16.1k LUT, 21.4k FF |
| latency (co-sim) | firing `'Q'` event 12 cycles; order write issued 6 FSM states after the input read; `'C'` response 5. (The cycle count to order TVALID was not measured at this version; see the status header for the measured numbers) |

The run-to-run spread of OOC WNS is about ±0.1 ns. Earlier variants of these changes reached
+0.12 to +0.28 ns. They were limited by the input AXIS regslice's load enable (about 300 loads)
and by the fv ± edge and room adds. `register_mode=reverse` on `in` is ignored by HLS 2024.2 here:
the RTL still has a `regslice_both`.

## v0.2 (tx-hls-ooc)

- **Bug fix (R3's integration sim):** `rx_ts` now comes from `tag[127:64]` = `in[383:320]`. Core,
  types, adapter and TB had the low half; they agreed with each other, so the bit-exact TB passed.
  - The TB now checks every order's aux against the rx_ts it packed into the input (model-free).
  - The adapter calls the model's `on_word_tag` with the raw 128-bit tag.
- **Directed cases** after the setup in every run: gap / epoch / both, each with a `'Q'` for another
  symbol, followed by per-symbol and global parameter writes. They expect 0x10/8 "top unknown", as
  in R3's case. They pass in C-sim and co-sim, also with main's v0 core, so the core handles
  unknown tops correctly here.
- **Timing:**
  - `in` is ap_fifo: HLS 2024.2 ignores `register_mode` on axis, and the input regslice's
    ~300-bit load mux was the limiting path.
  - The position rooms move by `q` from their own registers.
  - The status outputs are unregistered ap_none; they are driven from the core's packed registers
    and land in the shell's snapshot flops.
- OOC (`ooc_wrap.v` boundary flops, 6.2 ns, 0.15 ns uncertainty): **post-route WNS +0.313 ns, WHS
  +0.020 ns**. 20.1k LUT and 23.0k FF including the wrapper.
  - The worst path is the room update at a `max_pos` write: clamp, then a 64-bit subtract.
  - Run-to-run spread is about ±0.1 ns; the same netlist before the last two changes gave
    +0.117 to +0.26.
- `./run.sh regress` PASS. A firing `'Q'` event takes 12 cycles.

## v0.3 (tx-hls-ooc): stale state in the ap_ctrl_none RTL

R3's integration found two bugs that only the deployed `ap_ctrl_none` RTL had. Co-sim builds the
`ap_ctrl_hs` variant, so it never saw them:
- FIRED on a pre-gap top after a parameter write;
- FIRED past `max_pos` after a MAX_POS write.

**New check: `./run.sh rtl`, part of regress.**
- The C TB writes every event's input and the model's expected outputs (`ST_VEC`).
- `rtl/tb_rtl.sv` drives the csynth `ap_ctrl_none` RTL (`work/hls/syn/verilog`) event by event,
  in xsim under Docker. It compares orders, log words, evaluation counts per code and status
  outputs.

**Causes it showed:**
- `INTERFACE ... register` on `now_ns`/`now_ms` made HLS 2024.2 emit registered `*_load_load`
  copies of state (position, o_sell, kill, rate, ...). Each event then read values one event stale.
- Loads of the global parameters were hoisted above the same event's parameter store.

**Fix:**
- No `register` on the level ports, so `now_*` reach the logic straight from the shell's flops.
- The globals (kill, user, rate, ack) are read once into a local per event. A parameter write
  updates that local, and the timeout check and `evaluate()` use it.
- A single `evaluate()` call site with constant symbol indices, plus constant-index parameter stores.
- The position and edges are read-modify-written as one 64-bit slice of the packed registers.
- `syn.rtl.reset=state`, and no busy-wait loop.

**Results:**
- `./run.sh regress` PASS: 3 × 300k, now at 2^60, co-sim, latency co-sim, RTL check 4000 events at
  37f45ac/6f64db1 (now 20000 isolated + 20000 stress, see below).
- Firing `'Q'` event: 16 cycles (12 before). The order write is still 6 FSM states after the input
  read.
- csynth: 20.2k LUT, slack +0.09 ns (est.).
- OOC with the tightened setup: **WNS +0.208 ns** (+0.233 on 37f45ac). It is met, but below the
  +0.3 target. The worst paths are fanout from FSM state and offset registers into wide muxes.

### v0.3 interface for the shell (R3)

| port | HLS | shell wiring |
|---|---|---|
| `in` | ap_fifo 400 | `in_r_dout` = TDATA, `in_r_empty_n` = TVALID, `in_r_read` = TREADY |
| `prm` | **ap_fifo** 48 (was axis) | `prm_dout` = `{value, sym, id}`, `prm_empty_n` = valid, `prm_read` = ready |
| `orders`, `log` | axis 296 / 512 | as before, backpressure allowed |
| `ev` | axis 8 | `ev_TVALID` = ev_v, `ev_TDATA[3:0]` = ev_code, `ev_TREADY` tied high |
| `now_ns`, `now_ms` | ap_none 64 | from the shell's flops; the core latches them when it starts an event |
| `pos_o`, `eb_o`, `es_o`, `n_timeouts`, `n_late`, `n_unmatched` | ap_none | into the shell's snapshot flops |

`prm` moved to ap_fifo for the arbitration. As axis, its register slice made a parameter beat visible
one cycle after its handshake. A parameter and an input word offered in the same cycle were then
taken input first, against the intended "parameter first". The RTL stress mode found this. With
both ports as ap_fifo, the core sees both in the same cycle and takes the parameter first.

**Combinational boundary paths (not timed by the OOC run):**
- `in_r_empty_n` → `in_r_read` and `prm_empty_n` → `prm_read` are combinational inside the core.
  The read is the FSM state ANDed with the empty flag and the log stall.
- The AXIS ready inputs (`orders_TREADY`, `log_TREADY`) also reach logic in the same cycle.
- In R3's `tr_shell.v`, `c_valid` (→ `empty_n`) is combinational from the FIFO state and
  `lp_room`, and `c_acc` (← read) drives `e_pop` and `lp_push`. That is a shell → core → shell path
  in one cycle.
- `ooc_wrap.v` flops every port, so the OOC number does not include these paths. The full shell
  build times them. If they fail there, the fix is a register slice on the shell side of the two
  FIFO interfaces.

### v0.3 RTL check: two modes, both in regress

- **Isolated:** 20000 events. Each event is fed alone, then WIN idle cycles, and the outputs are
  compared per event.
- **Stress:** 20000 events from `ST_BURST=1` vectors, where runs of events share one now.
  - Events are fed back to back, with random backpressure on `orders` and `log` (about 30 % low).
  - A parameter beat and the next input word are offered in the same cycle.
  - Output streams are compared as a whole.
  - now_* change only while the core is idle, because the model gives each event the now it was
    offered with.
- **Directed blocks** in every vector set (#46 review):
  - MAXPOS small → D_POS, then the write's own evaluate fires clipped, and a large MAXPOS fires
    again;
  - an FV write and an EDGE write that make a resting top cross;
  - RATE 3, then KILL 0 with 4 crossing symbols: 3 orders with consecutive tokens, plus one D_RATE;
  - fill → MAXPOS → `'Q'` (room after a fill).

## v0.4 (tx-hls-timing): timing margin and latency

The full K7 build of 2da708f (tx-logdma) met timing with the core's worst txclk2 path at +0.058 ns.
All of the core's worst paths had the same shape: an FSM state bit, ANDed with the log regslice
ready, drives the D mux or the CE of HLS **branch copies** of state registers. These were
`eb_pk_loc_3` / `es_pk_loc_3` (256 bits each), `es_pk_load` / `eb_pk_load` (256-bit CE from state
1), and `room_b/s_*_loc` (64 bits each). The fill ran at 3 call sites in the OE branches, on packed
256-bit registers. For every branch HLS kept SSA copies of each register the branch writes, and
merged them at the join.

A second finding: HLS 2024.2 gives every arm of an if/else the length of the longest arm before
the join, and every per-symbol `if (k == s)` branch its own FSM state. The `'Q'` path therefore
waited for the OE arm (3 log writes plus the fill multiply) and for the 4 per-symbol top-store
states.

Changes (behaviour unchanged, bit-exact):
- pos / eb / es are per-symbol `ap_int<64>` registers (`pos64`, `eb`, `es`). The status ports are
  their concatenation.
- An OE response only decides inside its branches (`oe_resp` returns `OeAct`). The records
  (pre / position / S_DONE, in the model's order) and the single fill are written once,
  straight-line, with select updates per symbol.
- The OE handling runs after the evaluations. An OE event requests none, and `if (evmask != 0)`
  skips the evaluation block in one state.
- MD: no per-symbol branch. `known[]` is a select. The new top is stored by `evaluate()` itself
  (`tp = auxv ? tq : top[s]`), so there are no `top_load` / `tp` copies (4 × 200 bits each).
- `evaluate()` builds the order message unconditionally, and the record's msg is a select, so the
  `rec_msg` copies (4 × 256 bits) are gone.
- Registers ≥ 64 bits in the generated RTL: 17.9k bits → 12.6k bits.

Results, v0.3 → v0.4:

| | v0.3 (52997ae) | v0.4 |
|---|---|---|
| OOC post-route WNS / WHS | +0.253 / +0.024 ns | **+0.512 / +0.020 ns** |
| csynth LUT / FF | 20.2k / 19.9k | 20.7k / 18.0k |
| read → order TVALID (RTL isolated) | 10-14, mean 11.28 | **6-10, mean 7.28** |
| shell sim t2t (`run_sim.sh hls`) | 29 / 41 / 31.5 | **25 / 37 / 27.5** |
| occupancy, firing `'Q'` | 15 | 12 |
| occupancy, non-firing `'Q'` (mean) | 14.98 | 11.04 |
| occupancy, MD `'A'`/`'X'`/`'E'` | 10 | 5 |
| occupancy, OE response (mean) | 9.16 | 10.03 |
| occupancy, parameter write (mean) | 14.18 | 13.23 |

The occupancy is measured from the read edge to the FSM's return to state 1. The next read can
come one cycle later. `tb_rtl.sv` prints these numbers in isolated mode as `LAT` / `OCC` lines; they
are reported, not checked.

Checks: `./run.sh regress` PASS (3 × 300k C-sim, now at 2^60, co-sim 3k, latency co-sim, RTL
isolated and stress at 20k each). `sim/run_sim.sh` PASS with the HLS core. `model/` `make test`
PASS.

The full shell build is the real gate. OOC does not see the shell's placement: v0.3 was +0.253 in
OOC and +0.058 in the full build.

