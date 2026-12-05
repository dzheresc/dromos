# k7_trader

Fair-value arbitrage market taker on the K7 card, event log over PCIe. Part of the trading sim; see `ku5p_exchange/doc/architecture.md` and `ku5p_exchange/doc/protocol.md`.

Status: phase 4, the RTL shell with the HLS `strategy` core (`rtl/tr_strat_hls.v`, `HLS_CORE=1`, the
default); `rtl/tr_strat_stub.v` stays as the `HLS_CORE=0` alternative. Simulation PASS in both modes
(`sim/run_sim.sh`). Accepted on hardware 2026-12-01 with ku5p_exchange 8fe46a0 (TRADER_PORT=A, the K7 on
KU5P lane 1): tick-to-trade 230 / 243 / 346 / 352 ns min / p50 / p99 / max in the 10-minute 20k msg/s soak. **In
the K7 flash since 2026-12-02: 80a56fc, VERSION 0x00110002, with FCS speculation** (before: 8b68e01, 0x00110001,
2026-12-01), so `fpgaflash -b k7 reboot` brings back a freshly reset trader; hardware results in "FCS speculation". The previous flash (k7_link heartbeat, 0x00050001) is backed up on oldgamer in `~/flash_backups/`.
The build notes below are history from the bring-up.

Build 2026-11-30 of main 99323a3 + this branch, core 241e503 (Vivado 2024.2, agentic VM, node 0, 36 min):
WNS +0.063 ns, WHS +0.013 ns, 0 critical warnings, all bus-skew constraints met (worst 3.2 ns slack);
39.4k LUTs (19 %), 46.1k FFs (11 %), 89 BRAM tiles (20 %), 4 DSPs. Worst setup paths: the register read mux on
the PCIe user clock (+0.063 ns) and, inside the core, its log register slice's ack into the packed realised-edge
registers (+0.076 ns, 1 logic level, fanout). The core's combinational in_r_empty_n -> in_r_read loop through
the shell has +0.697 ns. top.bit sha256 d79fdac8a37da22d9f2b52a7cefdc2d1f225e5b21f82c2939a6f40ef94237cea,
top.bin 1fcda042213ca3ff5b1e5f2cc5ffe4c60b25597d2639e75ce99c8af79b60f4f0. Tick-to-trade in simulation (MD
first beat after the CDC to the order's first beat to the MAC): 29 / 41 / 31.5 cycles min / max / mean, the
stub 21 / 33 / 23.0. (Stub-only build 2026-11-29 of 5bc13b1: WNS +0.129 ns, 20.9k LUTs, 88 BRAM tiles.)

`model/` holds the C++ reference model of the strategy (tr::Strategy, unit tests, randomized
checker) and `trsim`, the trader as a UDP process; see `model/README.md`. `hls/strategy/` is the
HLS strategy core (bit-exact against the model); see its README.

`include/trading_proto.h` is a byte-identical copy of the canonical `ku5p_exchange/include/trading_proto.h` (sha256 prefix `17bc4acf34d6d9b4`); change all three copies together.

## Design

Built on `k7_link`, VERSION 0x0011000D (ID "K7PC"; 0x0011000D: 0x0011000C plus the low-latency RX crossing `rtl/tr_rxcdc.v` in trader_port ("RX crossing"); 0x0011000C: 0x0011000B plus the tr_log hold across a shell reset ("Log records across a shell reset") and tr_rx's 2-cycle-shorter release after the FCS verdict ("FCS release"); 0x0011000B: 0x0011000A plus #16's review fixes (host writes wait for the parameter replay); 0x0011000A: 0x00110009 with the strategy core in hand-written RTL (`rtl/tr_strat_core.v`, tr_shell HLS_CORE = 2, build.tcl STRAT=rtl; see "RTL strategy core"); 0x00110009: 0x00110006 plus the strategy parameter replay after a shell reset (see "Parameters after a shell reset"); 0x00110007 / 0x00110008: verif-only SFP A TX bypass experiments E1 / E2 on branch tx-k7-gtll-txexp, never flashed; 0x00110006: SFP A GTX RX buffer bypass on top of the PHY trim (see Design); 0x00110005: TX and RX bypass, bad TX on hardware, never flashed; 0x00110004: PHY pipeline trim, eth_phy_10g TX / RX_SERDES_PIPELINE 0 and no rx_word register in front of gearbox_rx (XGMII to XGMII, rtl-k7ll's tb_gtlat on origin/tx-k7-gtll: 136.3 / 136.8 ns mean per direction against 155.3 / 156.2, -18.6 ns = 3 PCS cycles at the minimum) (vio_bitrev, the debug GT word bit-reverse, removed; its VIO output has no load); 0x00110003 reserved for the GTX buffer bypass; 0x00110002 before the trim; 0x00110001 before FCS speculation, 0x00110000 before the log DMA): PCIe Gen2 x4 (10ee:7022), BAR0 flash
programmer and REBOOT, JTAG-to-AXI, both 10GBASE-R cages, and the k7_link BAR0 map, all
unchanged. Port B is the k7_link responder (10.10.0.1). Port A (10.20.0.1, KU5P lane 1) carries the trader
and keeps k7_link's SFP A MAC, 02:4B:37:00:00:6E: the exchange's reset MD destination for
lane 1 depends on it.

The top parameter `TRADER_PORT` ("A", the default above, or "B") picks the cage that carries the trader. "B"
swaps the cages: the trader on SFP B (10.10.0.1, MAC 02:4B:37:00:01:01, heartbeat ARP and EX_IP reset value
10.10.0.2, e.g. zlab ens6d1 for exsim + oec), the k7_link responder on SFP A. Each cage keeps its own MAC,
IP and k7_link status registers; the BAR0 map is the same. `TRADER_PORT=B ./timed_build.sh ...` builds it.

```
SFP A RX -> MAC (no frame FIFO) -> async FIFO (rx -> tx clock) -+-> tr_rx -> buffer -> core boundary -> strategy core
                                                                +-> frame FIFO -> k7_link responder + ARP heartbeat --+
SFP A TX <- MAC <- TX mux (orders first, whole frames) <- tr_tx <- kill gate <- orders <-----------------------------+
```

| file | |
|---|---|
| `rtl/trader_port.v` | SFP A: MAC, RX clock crossing, responder path, ARP heartbeat, TX mux, k7_link port counters |
| `rtl/tr_shell.v` | everything around the core: boundary, kill gate, parameters, counters, BAR0 0xE00..0xFFC |
| `rtl/tr_rx.v` | MD / OE-response front end: parse, validate, realign, split into messages, seq / epoch tracking |
| `rtl/tr_tx.v` | OE back end: one `'O'` per datagram, Ethernet / IPv4 / UDP / header built at once |
| `rtl/tr_log.v` | log: per-source FIFOs, arbiter, log seq, 4096-record async FIFO, PIO read side |
| `rtl/tr_regbus.v` | the register bus: PCIe target + JTAG-AXI bridge (PCIe first), registered once before it fans out; every access one cycle longer than k7_link's |
| `rtl/tr_logdma.v`, `rtl/afifo.v` | log DMA (v2 transport, BAR0 0x100..0x17F): record serializer, k7_cap's ring writer; afifo from k7_cap |
| `rtl/tr_t2t.v` | tick-to-trade min / max / count / sum and 32-bin histogram |
| `rtl/tr_strat_stub.v` | strategy core stub |
| `rtl/tr_lfifo.v`, `rtl/tr_defs.vh` | small FIFO; log record builder and event codes |

**Clock.** Everything protocol-side runs on the TX PCS clock: a BUFGCE-gated 161.13 MHz
(32 of 33 edges, 156.25 M edges per second). Timing closes at 6.206 ns, so the HLS core targets
6.2 ns. The protocol clock counts gated edges: `ns = cycles * 32 / 5`, truncated.

**SFP A low-latency GT path (0x00110006, branch tx-k7-gtll): RX buffer bypass.** SFP A's GTX RX runs with its
buffer bypassed; its TX and all of SFP B are buffered, exactly as the flash image (TXUSRCLK from the reference
clock). Sim (tb_gtcore): the RX bypass saves ~16 ns of the GT core's 73.6-75.8 ns, the TX bypass a further 6-8 ns.
- **Why not the TX too.** 0x00110005 (be14c46) also bypassed the TX buffer, with TXUSRCLK from SFP A's TXOUTCLK
  through the TX MMCM (the TX delay aligner needs that loop). On hardware its TX sent a steady ~60 bad 66b blocks per
  second (KU5P lane 1 badblk/s 55..70, idle included; 0 on every other image) and lost ~1e-4 of the orders; sims pass,
  the GTX model has no jitter. Suspect: TXUSRCLK jitter against XCLK with no TX FIFO to absorb it. Experiments on
  branch tx-k7-gtll-txexp (verif-only images).
- **IPs.** `ip/gtx10g` (SFP B) and `ip/gtx10g_ll` (SFP A: TX buffered, RX bypassed) are 1-lane wizard IPs
  (`ip/mk_gtx10g_ll.tcl`; `ip/gtx10g_llm` is sim-only, for tb_gtcore BYP=2 and the TX experiment branch, not in the build). The 1-lane wizard only offers auto phase
  alignment, which the GTXE2 never completes (tb_gtcore). So `rtl/gtx_ll_lane.v` builds SFP A from the gtx10g_ll
  wizard's own pieces (GT wrapper, TX/RX startup FSMs: data_valid, the 100 us RX restart and the DFE hold are the
  wizard's, as rx_lock_wd expects) with `rtl/gtx_rx_phalign.v`, the manual single-lane RX alignment: the wizard's
  RX_MANUAL_PHASE_ALIGN master sequence without its multi-lane tail, which hangs with one lane.
- **Clocks.** RXUSRCLK / RXUSRCLK2 from SFP A's RXOUTCLK through a BUFG and the RX MMCM (as before). The gtx10g_ll
  IP's XDC is scoped to the wizard's top level, which is not used: its RX clock (`sfp_a_rxoutclk`) and synchroniser
  false path are in top.xdc. `build_gate.py` checks the clock structure after opt_design, Max Skew after place and
  clock interactions after route.
- **Latency is not constant.** Within one lock it moves by one gated PCS cycle (as before) plus up to ~0.5 ns of
  delay-aligner wander (tb_gtll bound 7.0 ns); across locks by the new alignment. ETH_STAT (0x020) [13] = SFP A RX
  alignment done.

**GT RX lock recovery (`rtl/rx_lock_wd.v`, one per cage in `rtl/eth10g.v`).**
- **What the wizard already does.** The GT wizard's RX startup FSM gets block lock as `data_valid`. When
  `data_valid` stays low for 100 us, the FSM restarts that cage's RX on its own: GTRXRESET (PMA, CDR, DFE,
  PCS), RX MMCM reset and RXUSERRDY. It never resets the QPLL, which both cages and their TX share.
- **What it misses.**
  - A block lock that toggles faster than 100 us: each high clears the FSM's timer.
  - Lock held with saturated bad blocks.
  - An RX PCS clock that stopped with block lock frozen at 1: once done, the FSM watches only `data_valid`.
- **Background.** On the KU5P exchange a lane stayed wedged after a load, because nothing retried its RX
  (fixed in PR #65). eth_phy_10g's `serdes_rx_reset_req` was left unconnected there and here.
- **What `rx_lock_wd` adds.** It forces `data_valid` low for 150 us, so the wizard does its full RX restart
  of that cage only. Two triggers:
  - eth_phy_10g's RX reset request: no block lock or control header, or saturated bad blocks, in each of
    16 x 125 us, so a retry about every 2 ms, as in Corundum.
  - A backstop in the 100 MHz clock: no block-lock heartbeat for 100 ms. The heartbeat is a toggle every
    256 RX PCS clocks while locked, so a stopped clock counts as no lock.
- **Why this reset path.** `gtN_gtrxreset_in` is ignored by the wizard wrapper (EXAMPLE_USE_CHIPSCOPE = 0),
  and `soft_reset_rx_in` restarts both cages.
- **Escalation (`rx_wd_esc`, one for both cages).**
  - The wizard holds the DFE AGC and LF adaptation (RXDFEAGCHOLD, RXDFELFHOLD) 3.6 ms after each lock. It
    releases them only on `soft_reset_rx_in`, not on per-cage restarts, so a far end that changes can
    leave a cage with a frozen AGC.
  - After 0.75 s without a qualified lock (block lock with heartbeats for 10 ms), the cage asks for an
    escalation, however many watchdog firings came in between.
  - The first version counted 8 firings instead. On the card that escalated on a 0.2 s bounce of zlab
    ens6d1: an admin-down CX3 still gives block lock but sends no control blocks, so eth_phy_10g asks
    for a reset every ~2.1 ms, and 8 firings took 16 ms.
  - It asks only while its hold may be set. That means `data_valid` was high 3 ms or more after its last
    RX restart or soft reset; the wizard sets the hold at 3.6 ms, and the margin covers its earlier timer
    start. A cage that has not locked since its last escalation (empty, or the far end down) does not
    escalate again. Neither does one whose restarts come less than 3 ms apart (the 2.1 ms PHY
    requests), so it is once per outage.
  - The 0.75 s are counted only while the hold is armed. Before PR #77's review fix, the time saturated
    during a long outage (or before a late first lock), and the hold arming 3 ms into the relock
    escalated before the 10 ms qualified lock cleared it.
  - `rx_wd_esc` pulses `soft_reset_rx_in` for 1 us. Both RX FSMs restart from INIT and clear their holds.
    TX and the QPLL stay on POR / VIO only (`soft_reset_tx_in`).
  - The other cage's RX drops for about 40 us (simulated) and comes back on its own.
  - At most one escalation per 10 s; a request waits for the holdoff.
- **Counts.** Each count saturates at 255.
  - BAR0 0x044 ETH_RXWD:
    - [7:0] A and [15:8] B: watchdog firings.
    - [23:16] A and [31:24] B: every full RX restart by the wizard, including bring-up, escalations and the
      wizard's own 100 us retries (these run continuously while there is no signal).
  - BAR0 0x048 ETH_RXESC: [7:0] A and [15:8] B, escalations requested by that cage (one requested by both
    counts in both).
- **Simulation.** `sim/run_rxwd.sh` runs `tb_rxwd` (the modules alone) and `tb_rxwd_fsm`.
  - `tb_rxwd_fsm` runs the generated wizard RX FSM and eth_phy_10g's RX watchdog on a channel model, next
    to an FSM without the watchdog.
  - That plain FSM never recovers from a wedged RX (lock toggling every 20 us with bad blocks) or from a
    frozen PCS clock. With the watchdog, each recovers with exactly one restart and no escalation.
  - Signal loss recovers in both. No RX FSM ever asserts a PLL reset.
  - A second watched cage (B) shares the escalation, with the time constants scaled down: 1 ms backstop,
    escalation after 40 ms instead of 750, and a 20 ms holdoff. These stay real time: the PHY watchdog's
    2 ms, the 10 ms qualified lock (it must stay above the 2.1 ms PHY cadence) and the 3 ms / 3.6 ms hold
    timings.
  - B's far end appears only at 45 ms, past the escalation time (a late first lock): no escalation.
  - A's far end then behaves like the CX3 above: block lock, but no control blocks.
    - 25 ms of it (about 11 PHY-request firings; the 0.2 s bounce, scaled) do not escalate, and A's AGC
      hold stays set.
    - 100 ms of it (a long outage, running on well past the escalation time) escalate exactly once,
      40-45 ms after it started. That clears the hold, which stays clear (the restarts come every
      2.1 ms).
    - There are no further escalations, also not when A relocks.
    - B gets one RX restart, is down for at most 40 us, and its watchdog does not fire.
  - `tb_rxwd` covers the holdoff and the hold gate in detail, with the real 10 ms qualified lock (above
    the 3 ms gate). That includes a late first lock and a relock after an outage longer than the
    escalation time past an escalation.
- **Not covered.** A moderate error rate with lock held (fewer than 1023 bad blocks per 125 us) triggers
  nothing, as on the KU5P.

**RX.** Accepted: UDP/IPv4 to our MAC and 10.20.0.1, IHL 5, IP total length = 20 + UDP length, not fragmented, to port 9100 with
magic MD or to port 9200 with magic OE, version 2, count <= 40, UDP length field = 8 + 16 + 32 × count,
the frame at least that long (Ethernet padding ignored), good FCS. Anything else to 9100/9200
is dropped with one kind 0x30 record and counted; other frames only go to the responder. OE
responses are released to the core only after their FCS is checked; MD datagrams are released
before it (see "FCS speculation"). MD `seq`/`epoch`:
an epoch change (or the first datagram) expects seq 1 and is logged as kind 0x20 code 0x0101. A
`seq` other than the expected one is a gap (kind 0x30 code 0x0118). `SNAPSHOT` datagrams don't
advance seq. The datagram's first message carries the gap / epoch flags; the core then treats
all tops as unknown. OE responses: the header seq is the session's message count of its first
message, and an epoch change (or the first response) expects 1. A datagram 1..1024 behind the
expected seq is a duplicate or replay: dropped before the core sees it (0x30 code 0x0119), so a
fill is never counted twice. Seq 1 while behind is a duplicate if its header ts48 equals that of
the session's last seq-1 datagram. Otherwise it, or a datagram more than 1024 behind, means the exchange restarted on the same epoch value:
logged (0x011F), the expected seq resyncs to it, and it is delivered. Ahead is a gap (0x011A),
delivered.

**TX.** Each order is one datagram: 10.20.0.1:9200 to the exchange MAC / IP (registers,
default 02:4B:55:00:02:01 / 10.20.0.2) port 9000. IPv4 DF, TTL 64, header checksum set, UDP
checksum 0. Header: magic OE, count 1, version 2, seq = datagram counter from 1, epoch 0,
ts48 = ns when built. Frames are 90 bytes; an order waits at most for one responder frame in
progress.

**Tick-to-trade** is counted in cycles. It runs from the cycle the MD frame's first beat leaves
the RX clock crossing to the cycle the order frame's first beat is handed to the TX MAC. MAC and
PCS are not included (k7_echo measured those). In simulation, with the stub: 21 cycles (134 ns)
for a 1-message `'Q'` datagram, 33 for a 4-message snapshot (before FCS speculation; after it 19 and 19, see below).

## FCS speculation

MD messages reach the core before their frame's FCS (`rtl/tr_rx.v`, `rtl/tr_spec.v`, `rtl/tr_tx.v`); OE responses stay
held until the FCS (they carry fills; nothing to gain for t2t).
- **Release.** An MD datagram whose header passes every check the header alone decides (MAC, IP, IHL, no fragment,
  port, magic, version, count 1..40, UDP and IP lengths) is speculative: its header entry is released on beat 8
  (flags bit 7), each message the cycle its last word lands. It gets an 8-bit number sq; the core copies
  `dep = {1, sq}` of the last MD input it took into every order (`in` bits 408:400, `orders` bits 297:289; a
  parameter write fires with the dep of the last MD input, whose tops it uses).
- **Gate (tr_tx + tr_spec).** An order goes out at once if its dep is clean or its datagram is good. If the
  datagram is still arriving, it starts once that frame has <= 6 beats left (`EARLY`), so the verdict comes before
  the order's 12th beat; otherwise it waits. An order whose datagram failed is dropped; one started early whose
  datagram is not good on its last beat is **killed on the wire**: tuser on the last beat, the MAC ends the frame
  with an error character and the exchange drops it (no OE seq or ip_id used). An order with no verdict after
  4096 cycles is dropped, and so is an order still pending when KILL engages.
- **Rollback.** A speculative datagram that fails (bad FCS, cut short, buffer overflow) keeps its usual drop record
  (0x011B / 0x0112 / 0x011D) plus 0x30 code 0x0121 (aux = reason << 16 | messages released), and a **rollback
  marker** follows its released messages: a synthetic 1-message MD datagram (flags gap + bit 6 synthetic, an
  all-zero message), so the core marks every top unknown before anything later; no order fires until a fresh 'Q'.
  MD seq state is not advanced, so the next datagram shows a gap exactly as for a lost one.
- **Aborted orders.** Each dropped or killed order logs 0x30 code 0x0122 (aux [15:0] 1 dropped, 2 killed on the
  wire, 3 no verdict, 4 KILL while pending; [31:24] sq; msg = the order) and the shell gives the core a synthetic `'C'` (reason `'V'`,
  the order's symbol / token, a header record of kind 0x05 code 3), so the outstanding order ends cleanly: no
  timeout, position untouched (the exchange never saw it). The order's own 0x02 copy stays in the log (it was
  decided and counted against the rate limit; the core's rate window keeps it). A killed frame is not in the
  T2T stats or histogram (t2t is reported on the frame's last beat), but ORDERS counts it (frames started).
  Counters: 0xFD4 SPEC_ROLLBACKS, 0xFD8 SPEC_ABORTS. simcheck counts both (trader.spec_rollbacks / spec_aborts),
  keeps killed orders out of tick-to-trade and takes the 'V' cancel out of the RTT.
- **Dgram ids.** An injected 'C' takes its id only in a cycle where neither tr_rx nor tr_tx can take one (their
  `id_may`, from registers), so its id is the counter itself (no adder behind the OE seq compare: that was the
  txclk2 worst path at a56f182, +0.004 ns). A speculative datagram that failed before any message reached the core
  still gets its header record (logged when its marker pops), so every id taken has exactly one header record.
  tb_spec checks both on the whole log (ids 1..N once each, the 'C's in the order of their 0x0122 records), with
  the injection forced to wait, in a back-to-back bad / good stream, and with a 'C' at the head, core ready, in a
  marker's id cycle and in an order's first-beat id cycle (MAC ready low); those two kill id_may without the
  marker term and tr_tx's id_may tied low.
- **Known theoretical case (deferred).** A waiting 'C' has no hard bound: it goes in at the first cycle with the
  head between datagrams and no RX / TX id cycle. A stream that kept one of those busy in every such cycle would
  starve it (none seen in sim; id cycles are single cycles per frame / order). The review's option, not taken: do
  not pop a header while a 'C' waits at a datagram boundary.
- **On the wire.** A killed frame ends in an error block (/E/): the exchange's MAC drops it as a bad frame, and
  its PCS counts one bad block / sequence error per kill (`sim/tb_wire.sv`, run from run_spec.sh). Far below the
  RX watchdog's threshold (1023 bad blocks in 125 us).
- **KILL.** An order still pending is dropped (aux 4); an order frame already on the wire when KILL engages is
  completed, as on main (the kill gate sits before tr_tx).
- **RX buffer.** A datagram is speculative only if the buffer has room for its rollback marker at beat 8 (<= 126
  of 128 used); its messages stop 2 entries short of full. Otherwise it is held until the FCS as before.
- **Portability.** tr_spec is the whole bookkeeping (verdict per sq, early gate) behind a small port list;
  a KU5P trader needs the same three hooks: the RX release with sq, the dep field through the core, the TX gate.

**Hardware (2026-12-02, verif; logs in `~/work/e2e_results/verif_hw_ct_spec_1212/` on the VM).** 80a56fc on the K7
(port A) against ku5p_exchange, 20k msg/s flow, an A/B against 8b68e01 and a soak from flash; simcheck PASS in all
runs. Tick-to-trade min / p50 / p99: 230 / 243 / 346 ns before, 147 / 198-205 / 256 ns with speculation.
Bad-FCS injection (TX-polarity pulses on the KU5P's lane): 473 rollbacks (0x0121) and 27 aborted orders (0x0122),
all aux 1 (dropped before the wire); simcheck PASS with them. Aux 2 (killed on the wire) needs an order that
started early, i.e. taken by tr_tx while its datagram still had 1..6 beats to come. With the exchange's 2- and
4-message MD datagrams that is rare: the HLS core fires 6-10 cycles after it takes the 'Q', so only a 'Q' at
message 0 of a 4-message datagram (12 beats before the end) or of a 2-message one (4 beats) can give an order
before the frame ends, and with the 'Q' later the verdict is always in before the order is taken (aux 1). No aux 2
in this run; kills on the wire are covered in sim (`sim/tb_spec.sv`: 4-message 'Q' first, long and stalled
datagrams; `sim/tb_wire.sv` through the PCS).

Tick-to-trade in simulation (`sim/run_t2t.sh`, cycles, HLS core; stub in brackets), before -> after:

| MD datagram | before | after |
|---|---|---|
| 1 msg, the firing 'Q' | 26 (21) | 24 (19) |
| 4 msg, 'Q' first | 37.5 (33) | 23.5 (19) |
| 4 msg, 'Q' second | 50.5 (38) | 36.5 (24) |
| 4 msg, 'Q' last | 76.5 (48) | 62.5 (34) |
| 'A', 'Q' | 36.5 (27) | 30.5 (23) |
| 3 'A', 'Q' | 58.5 (39) | 44.5 (31) |
| 7 'A', 'Q' | 102.5 (63) | 72.5 (47) |
| 'Q', 15 'A' | 85.5 (81) | 67 (67) |

What is left in multi-message datagrams is the wire (4 cycles per message) and the core's time per earlier
message (HLS backlog), and for a long datagram the 6-beat early gate.

## RX crossing (0x0011000D, `rtl/tr_rxcdc.v`)

trader_port's crossing from the MAC RX clock (the recovered SFP A clock, gated 1 in 33) to the TX PCS clock (the
trader core, gated 1 in 33) was an axis_async_fifo 512 (RAM_PIPELINE 1). It is now `tr_rxcdc`, after the KU5P's
ex_rxcdc. The first beat of a frame reaches tr_shell **2 core cycles (12.4 ns) sooner**: in tb_macpath, MAC RX first
beat -> rb_valid went from 30.8 to 18.0 ns; in tb_rxcdc it went from 29.5 to 16.7..18.1 ns over +-150 ppm.

Design:
- A 32-entry LUTRAM FIFO of {first, user, last, keep, data}. Gray pointers cross through 2-flop synchronizers, the
  read is asynchronous (rb_* come straight from the LUTRAM read), and the pointers have no reset.
- Write side: first = the first beat after a last (or after the RX reset). A whole-frame gate decides once per frame
  at its first beat: a frame that starts while the RX reset is on or the FIFO is full is not written at all, and a
  frame that meets either midway is not written from there on.
- Read side: the output stays a clean frame stream, because tr_rx and the responder's frame FIFO find a frame's start
  as the first beat after a last.
  - A beat without its frame's first beat is dropped (headless).
  - A cut frame is closed with one extra beat, last = 1 and user = 1 (a bad frame), when:
    - a new first beat arrives while the output is in a frame (that cycle's read waits);
    - the RX reset is seen. Its level is synchronized into the core clock (2 flops), so this works with the RX clock
      stopped in a GT reset or a data_valid restart;
    - the FIFO stays empty for 8 core cycles inside a frame.
  - So a cut frame gets its bad verdict within a few cycles, which FCS speculation needs to kill an order fired on it.
  - During the trader reset and 2 cycles after it, nothing goes out and beats read are dropped. top.v releases
    tr_shell one cycle after trader_port, and a first beat in that cycle would leave tr_shell a headless frame.
- `RXCDC = 0` (trader_port parameter) restores the axis_async_fifo, for A/B sims.
- `RXCDC_RDREG = 1` (top / trader_port parameter) registers tr_rxcdc's output as a timing fallback. It costs 1 core
  cycle (tb_rxcdc: 23.1..24.5 ns).
- Constraints and checks:
  - `rxcdc_cdc.tcl` (sourced after eth_cdc.tcl): a bus skew on each Gray pointer.
  - build.tcl's RXCDC DATA gate, after route: every path from the LUTRAM cells must have a data path delay below one
    core period (a beat is first used two core edges after its write pointer is captured in rxq_wpg_s1). The build
    log prints the worst one; build/rxcdc_data.rpt has its path.
    - A set_max_delay would be ignored under the async clock groups.
    - A data-vs-pointer bus skew over the data's ~4200 endpoints risked stalling the route, as it stalled the KU5P's.

The empty timeout (8 core cycles). Inside a frame, eth_mac_10g writes a beat on every RX PCS clock edge, and that
clock loses one edge in 33 (gearbox_rx valid). The core clock also loses one edge in 33, but a missing core edge
reads nothing, so it counts no empty cycle. So consecutive beats are at most 2 RX periods apart, and +-200 ppm cannot
make that 3. tb_rxcdc's quiet phase (gated clocks on both sides, +-150 / 0 ppm, 9 runs) sees at most 1 empty core
cycle inside a frame. Two other events also interrupt a frame, and both end the frame before the timeout matters:
- A data_valid restart (rx_lock_wd) or a loss of block lock resets the GT RX. That is the RX reset, which closes the
  frame directly.
- A PHY error makes the MAC end the frame itself with user = 1.
The timeout is defensive. It closes a frame cut by a full FIFO when no frame follows. A full FIFO needs the core clock
to stop without a trader reset, which does not happen in the design.

Behaviour changes against the axis_async_fifo:
- Trader reset: the old FIFO was reset and emptied. tr_rxcdc keeps reading, but drops all output for the reset plus
  2 cycles. A frame whose first beat falls into that window is dropped whole.
- RX reset: the old FIFO discarded everything in it and ended the frame going out as bad. tr_rxcdc does the same in
  effect. While the synchronized RX reset is high, the frame going out is closed as bad, a frame that starts is
  closed after its first beat, and the rest of a cut frame is dropped as headless. A frame that was already whole in
  the FIFO can be lost (closed as bad), never passed as good.
- A full FIFO: the old FIFO (FRAME_FIFO 0, no MARK_WHEN_FULL) lost the beats that did not fit, so a frame could lose
  its middle or be glued to the next one. tr_rxcdc writes whole frames, or frames cut and then closed as bad.

Verification:
- `sim/run_rxcdc.sh` (tb_rxcdc.sv) runs 3 seeds x 3 ppm. Each run has a quiet phase (every frame delivered, latency
  against the old FIFO), then about 60 RX resets (some with the RX clock stopped), 55 trader resets and 50
  FIFO-filling core-clock stalls (half with the source then idle).
  - Consumer checks: no headless or glued frame; a good end only on a whole good frame, in order; a frame open at an RX
    reset is closed within 3 cycles; an open frame never waits more than 11 empty cycles.
  - The same runs pass with RDREG = 1.
  - Mutants, each FAILs: MUT_RXQ_NOFULL, NOGATE, NOTERM, NORSTTERM, NOTMO, NOHEADLESS, NOHOLD.
- `sim/run_sim.sh` (tb_trader through trader_port), run_t2t, run_rx, run_rxrand, run_rxsbs, run_spec and run_rxdif
  all pass. tb_macpath reports both crossings.

## FCS release (0x0011000C, `rtl/tr_rx.v`)

Not speculation: a held datagram (an OE response) is still released only after a good FCS on its last beat. Messages
are written into the buffer on their own beat (no write register; a speculative MD message is released on it), the
commit writes the header entry and releases in the same cycle, and the head entry is read straight from the LUTRAM
buffer (OUTREG = 0; OUTREG = 1 restores the output register). Sim (tb_t2t, RTL core): OE frame first beat -> core
takes the response 16.09 -> 14.09 cycles; tick-to-trade 1-message 'Q' 18 -> 16 cycles. Mutants MUT_REL_NOFCS /
MUT_REL_NOLAST fail tb_rx.

## RTL strategy core (0x0011000A, 0x0011000B)

`rtl/tr_strat_core.v` (wrapper `rtl/tr_strat_rtl.v`, tr_shell `HLS_CORE = 2`, build.tcl `STRAT=rtl`, the default) is
the strategy in hand-written RTL, bit-exact with the HLS core and `tr::Strategy`. Design:
`~/work/e2e_results/hls_profile_0948/K7_RTL_STRATEGY_DESIGN.md` on the VM. The HLS core stays as `STRAT=hls`
(HLS_CORE 1), the reference and A/B until the RTL core has a hardware soak.
- One event at a time. A firing 'Q': order valid 2 cycles after the take, idle again after 3; other MD 2; OE
  response 4-5; parameter write 4 (a global one 10). The wire delivers one message per 4 cycles, so no backlog.
- now_ns / now_ms are sampled one cycle before the take, as the HLS core does. Log records go through a 16-entry
  FIFO in the core (each carries its event's dgram id); no event is taken while the order register is full or with
  fewer than 9 log entries free.
- Tick-to-trade (`sim/run_t2t.sh`, cycles, rtl / hls / stub): 1 msg 18 / 24 / 19; 4 msg 'Q' first 19 / 23.5 / 19,
  second 22 / 36.5 / 24, last 30 / 62.5 / 34; 'A', 'Q' 22 / 30.5 / 23; 3 'A', 'Q' 30 / 44.5 / 31; 7 'A', 'Q' 46 / 72.5
  / 47.
- OOC (`hls/strategy/ooc_impl_rtl.tcl`, 6.2 ns): WNS +0.377 ns, 5.2k LUT, 7.8k FF, 4 DSP (HLS core: 20.7k LUT, 18k FF).
- Verification (`hls/strategy/rtl/`): `regress_hand.sh` (tb_rtl.sv on the model's vectors: seeds 1-5, now ~2^60,
  every 'Q' fires; isolated, stress, stress with `+longbp`), `run_sbs.sh` (tb_sbs.sv: the HLS core's RTL and the RTL
  core side by side on one stream; random, a parameter between back-to-back 'Q's, rate across ms boundaries, token
  wrap, long backpressure), `mutants_hand.sh` (the `MUT_*` defines in tr_strat_core.v); shell sims run_sim /
  run_spec / run_t2t in mode `rtl` (tb_t2t's reset section catches `MUT_RST_EN`).
- FCS speculation load: the RTL core fires sooner after a speculative 'Q', so more orders start before their datagram's
  verdict. In tb_spec, 32 orders were killed on the wire against 17 with the HLS core (same stimulus), so expect about
  twice as many FCS-killed frames at the exchange under the same bad-FCS rate (tb_spec now drains its log mid-run and
  asserts LOG_DROPS = 0 at the end).
- The token-wrap phase found an HLS core bug, fixed here: after 0xFFFFFFFF it sent token 0 (`next_token + 1 == 0`
  is a 33-bit sum in ap_int); the model goes to 1.

## Strategy core interface

All signals are on the core clock (TX PCS, gated 161.13 MHz), with valid/ready handshakes. An
HLS core with `ap_ctrl_none` and `hls::stream`s fits this directly.

| stream | width | content |
|---|---|---|
| in | 256 + 128 + 16 | `msg` (byte i = bits 8i+7..8i); `tag = {rx_ts_cycles[63:0], peer_ip[31:0], peer_port[15:0], dgram_id[15:0]}`; `flags`: [0] MD (else OE response), [1] first message of its datagram, [2] last, [3] seq gap before this datagram, [4] epoch change, [5] snapshot, [15:8] epoch. [3]/[4] are only set on the first message. |
| orders out | 256 + 32 + 1 | `'O'` message (the core sets side, tif, symbol, user, token, price, qty); `aux` = `rx_ts_cycles[31:0]` of the `'Q'` that caused it; `auxv` = aux is meaningful (0 for an order fired by a parameter write) |
| log out | 512 | log record without ts, component and log seq (the shell fills those in when it queues the record) |
| eval | 1 + 4 | `ev_v` pulse per evaluation with `ev_code` = its decision code; the shell counts them for the stats record |
| param writes in | 8 + 8 + 32 | `{id, sym, value}`, valid/ready, one per register write, from a FIFO 8 deep: id 1 fv, 2 edge, 3 clip, 4 max_pos, 5 enable (sym 0..3), 16 kill, 17 user, 18 rate, 19 ack_timeout_us (sym 0). The core keeps its own copy, starting from the reset values in the map below. |
| params | levels | the shell's register copies of the same values (the stub reads these; the HLS core need not) |
| time | 64 + 64 | `now_ns` = cycles × 32 / 5 and `now_ms` = floor(now_ns / 10^6) (an exact counter), levels; the core latches them per input |
| status out | levels | `n_timeouts`, `n_late`, `n_unmatched` (u32 counters for the stats records); `pos_o[32s +: 32]` (s32) and `eb_o` / `es_o[64s +: 64]` (s64): position and realised edge per symbol, Σ (fv − px) × qty of buy fills / Σ (px − fv) × qty of sell fills. Read at 0xF80.. |

The shell's kill switch is a hard gate after the core: with `KILL` = 1, orders are dropped,
counted and logged (kind 0x30 code 0x011E). The core also sees `kill`, so it can log "suppressed:
kill switch" itself.

The stub implements the rule in `architecture.md` with `clip` and `max_pos`, keeps the position
and realised edge from `'E'` responses, and treats tops as unknown after a gap or epoch change. It does not
implement the rate limit, the one-outstanding-order limit or the ack timeout; the HLS core does,
and follows the model there (e.g. a rate-limit decision carries the side, like fired and
position limit). The stub
handles one message at a time, with at least 5 cycles per message (3 of them pipeline for timing).

## Logging

Transport: v1 PIO (LOG_COUNT / LOG_DATA, about 35k records/s at most), or the v2 log DMA into a ring of
host hugepages, BAR0 0x100..0x17F, the contract in `ku5p_exchange/doc/logdma.md` (same on the KU5P).
`rtl/tr_logdma.v` takes whole records from tr_log's FIFO while LDMA_CTRL.EN is set; the writer is
k7_cap's cap_dma writer (posted MWr through a TX arbiter that gives MMIO completions priority).
While the DMA is on or still busy, LOG_DATA reads return 0 and pop nothing. Reset: DMA off, PIO.
ABORT (LDMA_CTRL[2]) and the keep-alive (LDMA_KA_MS, default 200 ms) stop the engine without a live
ring host (logdma.md "Abort and keep-alive").

Records follow `protocol.md` "Logging", with component 2 and port 0. tr_rx's seq / epoch event records (0x30/0x0118, 0x0119, 0x011A, 0x011F; 0x20/0x0101) are stamped 2 cycles after their datagram's commit, still ahead of the datagram's own records (port 0, commit + 4 at the earliest). Input message copies
(0x04 MD in, 0x01 OE in) are taken when the core accepts the message. A datagram's header
record (0x05 code 1) immediately precedes the record of its first message. Records of a kind
disabled in LOG_CTRL are not generated and take no log seq (register writes always are). A shell
record that finds its source queue full is counted in LOG_DROPS but takes no log seq, so it
leaves no gap (the exception to "drops leave a gap"); a nonzero LOG_DROPS marks the drain as
inexact. Order copies
(0x02, `aux` = tick-to-trade cycles) are taken at the first TX beat, followed by the output
header record (0x05 code 2).

| kind | code | from | event | words |
|---|---|---|---|---|
| 0x10 | 1 fired, 2 edge not met, 3 position limit, 4 rate limit, 5 order outstanding, 6 kill switch, 7 disabled, 8 top unknown | core | evaluation of one symbol (every `'Q'`, every parameter write); logged only when it fires or the reason differs from the last one logged for that symbol | as architecture.md and the model: `peer_ip` = fv, `peer_port` = side << 8 \| symbol (fired, position limit, rate limit) or symbol, `aux` = qty, `msg` = the order (fired), 0 (top unknown) or the top used |
| 0x20 | 1 | core | parameter applied | `peer_ip` = parameter id (1-5 per symbol, 16-19 global), `peer_port` = symbol (per-symbol) or 0, `aux` = applied value |
| 0x20 | 2 | core | tops unknown (MD gap or epoch change; no order fires until a fresh `'Q'`) | `aux` bit 0 = seq gap, bit 1 = epoch change |
| 0x20 | 0x0100 | shell | register write to 0xE00..0xFFC (always logged, whatever LOG_CTRL says; logged after it takes effect) | `peer_ip` = BAR0 offset, `aux` = value |
| 0x20 | 0x0101 | shell | MD epoch change | `peer_ip` = old epoch, `aux` = new, `msg[0..15]` = header |
| 0x20 | 3 | core | position change (OE `'E'`) | `peer_ip` = new position (s32), `peer_port` = symbol, `aux` = fill qty, `msg` = the `'E'` |
| 0x20 | 4 | core | order done (final response: fill with no leaves, `'C'` or `'J'`) | `peer_ip` = token, `peer_port` = symbol, `aux` = qty filled in total, `msg` = the final response |
| 0x30 | 1 | core | OE response matching no order (unknown token or symbol, or not a response type) | `peer_ip` = token, `peer_port` = symbol, `msg` = the response |
| 0x30 | 2 | core | bad parameter write (unknown id, or symbol >= 4), ignored | `peer_ip` = parameter id, `peer_port` = symbol, `aux` = value |
| 0x30 | 3 | core | order timed out (no final response within `ack_timeout_us`); its symbol is disabled | `peer_ip` = token, `peer_port` = symbol, `aux` = qty filled so far |
| 0x30 | 4 | core | late response to a timed-out order (a fill still moves the position) | `peer_ip` = token, `peer_port` = symbol, `aux` = fill qty (`'E'`) or 0, `msg` = the response |
| 0x30 | 5 | core | fill for no known order (the position still moves) | `peer_ip` = token, `peer_port` = symbol, `aux` = fill qty, `msg` = the `'E'` |
| 0x30 | 0x0110 bad magic, 0x0111 bad version, 0x0112 bad length, 0x0113 count > 40 (as the exchange); 0x011B bad FCS, 0x011C IP fragment, 0x011D buffer full | shell | datagram to 9100 / 9200 dropped | `peer_ip` / `peer_port` = source, `aux` = UDP length field, `msg[0..15]` = header (as far as received) |
| 0x30 | 0x0118 | shell | MD seq gap | `peer_ip` = seq received, `peer_port` = expected (low 16), `aux` = messages lost |
| 0x30 | 0x0119 | shell | OE response duplicate / replay (seq behind), dropped | `peer_ip` = seq received, `peer_port` = expected (low 16), `aux` = expected |
| 0x30 | 0x011A | shell | OE response seq gap (ahead), delivered | `peer_ip` = seq received, `peer_port` = expected (low 16), `aux` = messages missing |
| 0x30 | 0x011F | shell | OE response seq restart (more than 1024 behind), resynced and delivered | `peer_ip` = seq received, `peer_port` = expected (low 16), `aux` = expected |
| 0x30 | 0x0120 | shell | register write lost (write queue full) | `peer_ip` / `aux` = offset / value of a recent lost write (several losses in quick succession give one record), `msg` word 0 = a recent WR_LOST total (the register is exact) |
| 0x30 | 0x011E | shell | order dropped by the kill gate | `aux` = `aux` of the order, `msg` = the order |
| 0x30 | 0x0121 | shell | speculative MD datagram failed after release (FCS speculation), rollback marker follows | `peer_ip` / `peer_port` = source, `aux` = reason code << 16 \| messages released, `msg[0..15]` = header |
| 0x30 | 0x0122 | shell | order aborted: its speculative datagram failed (or KILL while it waited) | `aux` [15:0] 1 dropped, 2 killed on the wire, 3 no verdict in time, 4 KILL; [31:24] sq; `dgram_id` = its TX id if killed; `msg` = the order |
| 0x40 | 1 | shell | stats every 100 ms (layout as trsim) | `peer_ip` = OE datagrams in, `peer_port` = RX drops, `aux` = order datagrams out; `msg` u32 0..7 = orders, fills, filled qty, rejects, MD gaps, epoch changes, timeouts (from the core), MD datagrams |
| 0x40 | 2 | shell | right after code 1 | `peer_ip` = late responses, `aux` = unmatched (both from the core); `msg` u32 0..7 = evaluations per decision code 1..8 (all of them, logged or not) |

## BAR0 registers (authoritative map, 0xE00..0xFFC)

The rest of BAR0 is k7_link's map (0x000..0x0FC spi_regs, 0x400/0x800 buffers, port A 0x200,
port B 0x240). Reads are answered by the shell's own registers, so a hung core never stalls a
PIO read. Counters are snapshots taken every 26 µs; LOG_COUNT, LOG_DATA, LOG_SEQ and
LOG_DROPS are live. RW registers read back the value the protocol side has **applied**, at most
about 0.2 µs after it was applied, so a lost write never reads back as written. Values read back
raw: the core clamps clip to 2^20 − 1 and max_pos to 2^31 − 1 in its own copy. Until a posted
write has crossed the write queue and been applied, a read returns the previous value (about
0.2 µs, more with a backlog): to verify a write, poll until it matches, or check WR_LOST.
KILL engages at once and is never lost: KILL = 1 takes effect from the register's level within
2 cycles, ahead of queued writes and even when the write queue is full. A release (KILL = 0)
takes effect in order, only after every write queued before it has been applied, and its param
beat reaches the core after theirs. If a KILL = 0 write is lost, the kill stays engaged. Every write in this range is logged as
kind 0x20 code 0x0100, but only for RW / W registers: writes to RO or reserved offsets are
ignored and not logged, nor are writes to the k7_link registers below 0xE00 (flash, REBOOT).
LOG_DATA takes 32-bit reads only.

| offset | name | access | |
|---|---|---|---|
| 0xE00 | LOG_COUNT | R | records queued (0..4096); reading it restarts a partial record at word 0 |
| 0xE04 | LOG_DATA | R | next word of the head record; the record is popped when its 16th word is read; 0 if empty |
| 0xE08 | LOG_DROPS | R | records dropped, cumulative since reset or LOG_CLEAR, live: FIFO full (their log seq is skipped), or a shell record that found its source queue full (no seq used) |
| 0xE0C | LOG_CTRL | RW | [8:0] kind enables, reset 0x1FF: bit 0 = 0x01, 1 = 0x02, 2 = 0x03, 3 = 0x04, 4 = 0x05, 5 = 0x10, 6 = 0x20, 7 = 0x30, 8 = 0x40. Writing [31] = 1 (LOG_CLEAR, self-clearing) empties the FIFO and zeroes LOG_DROPS; log seq is not reset, and the LOG_CLEAR write record is the first record after the gap. |
| 0xE10 | KILL | RW | [0] kill switch (reset 0) |
| 0xE14 | USER | RW | [15:0] user id in orders (reset 100) |
| 0xE18 | RATE | RW | max orders per fixed 1 ms window, for the core (reset 1; 0 blocks all) |
| 0xE1C / 0xE20 | EX_MAC_LO / HI | RW | exchange MAC, low 32 bits / high 16 bits (reset 02:4B:55:00:02:01) |
| 0xE24 | T2T_CTRL | W | [0] = 1 clears the tick-to-trade stats and histogram |
| 0xE28 | MAGIC | R | 0x54524452 "TRDR" |
| 0xE2C | STATUS | R | [0] SFP A link; [1] sticky: a register write was lost (see WR_LOST) |
| 0xE30 | T2T_SUM_HI | R | high word of the 64-bit sum |
| 0xE34 | LOG_SEQ | R | last log seq assigned (live, not a snapshot) |
| 0xE38 | EX_IP | RW | exchange IPv4 (reset 0x0A140002) |
| 0xE3C | ACK_TIMEOUT | RW | `ack_timeout_us` for the core (reset 1000): an outstanding order without a final response is cleared, logged 0x30 and its symbol disabled |
| 0xE40 + 0x20 s | FV | RW | symbol s = 0..3: fair value (ticks) |
| +0x04 | EDGE | RW | ticks |
| +0x08 | CLIP | RW | max qty per order; 0 = symbol disabled |
| +0x0C | MAX_POS | RW | position limit |
| +0x10 | ENABLE | RW | [0] (reset 0) |
| 0xEC0 | MD_DGRAMS | R | MD datagrams accepted |
| 0xEC4 | MD_MSGS | R | |
| 0xEC8 | OE_DGRAMS | R | OE response datagrams accepted |
| 0xECC | OE_MSGS | R | |
| 0xED0 | ORDERS | R | order datagrams sent |
| 0xED4 | KILL_DROPS | R | orders dropped by the kill gate |
| 0xED8 | RX_DROPS | R | datagrams to 9100/9200 dropped |
| 0xEDC | SEQ_GAPS | R | |
| 0xEE0 | EPOCH_CHANGES | R | |
| 0xEE4 | FILLS | R | OE `'E'` received |
| 0xEE8 | REJECTS | R | OE `'J'` received |
| 0xEEC | FILLED_QTY | R | |
| 0xFD0 | WR_LOST | R | register writes lost because the write queue (64 deep) was full; each loss also logs 0x30 code 0x0120 |
| 0xFD4 | SPEC_ROLLBACKS | R | speculative MD datagrams that failed after release (0x30 code 0x0121 each) |
| 0xFD8 | SPEC_ABORTS | R | orders dropped or killed on the wire because their speculative datagram failed (0x30 code 0x0122 each) |
| 0xEF0 / 0xEF4 / 0xEF8 / 0xEFC | T2T_MIN / MAX / COUNT / SUM_LO | R | cycles (min 0xFFFFFFFF while COUNT = 0) |
| 0xF00 + 4 b | T2T_HIST | R | b = 0..31: orders with tick-to-trade in 4b..4b+3 cycles (31: >= 124) |
| 0xF80 + 4 s | POS | R | symbol s: position (s32), from the core |
| 0xF90 + 8 s | EDGE_BUY | R | lo, hi: realised edge of buys (s64) |
| 0xFB0 + 8 s | EDGE_SELL | R | lo, hi: realised edge of sells (s64) |

## Simulate, build

    numactl --cpunodebind=1 --membind=1 sh sim/run_sim.sh          # PASS
    sh sim/run_logdma.sh                                           # PASS (log DMA, in Docker: see the script)
    sh sim/run_regbus.sh                                           # PASS (register bus, in Docker)
    sh sim/run_rx.sh                                               # PASS (tr_rx alone, in Docker)
    sh sim/run_rxdif.sh                                            # PASS (tr_rx differential: cut frames vs idle)
    numactl --cpunodebind=1 --membind=1 sh sim/run_spec.sh         # PASS (FCS speculation, directed; stub and HLS)
    numactl --cpunodebind=1 --membind=1 sh sim/run_t2t.sh          # PASS + the t2t table above
    numactl --cpunodebind=1 --membind=1 sh sim/run_rxrand.sh       # PASS (tr_rx random, slow reader)
    ./timed_build.sh k7_trader 2024.2 1 upgrade_ip build           # from the repo root: build/top.bit, top.bin
    TRADER_PORT=B ./timed_build.sh k7_trader 2024.2 1 build        # the trader on SFP B (zlab ens6d1)
    numactl --cpunodebind=1 --membind=1 sh sim/run_rxwd.sh         # PASS (GT RX lock recovery, see Design)
    vivado -mode batch -nojournal -nolog -source sim/gen_gtx10g.tcl  # GT IP output products for the GT sims below
    MODE=0 numactl --cpunodebind=1 --membind=1 sh sim/run_gtll.sh  # SFP A low-latency GT path; MODE 1 soft reset,
                                                                   # MODE 2 fibre pull, PPM=+-200 (~1.5 h each)
    numactl --cpunodebind=1 --membind=1 sh sim/run_gtlat.sh        # PASS (XGMII-XGMII latency; STAGES=1 per stage)
    BYP=2 GTDIR=... numactl --cpunodebind=1 --membind=1 sh sim/run_gtcore.sh  # GTX core latency, buffered / bypass
    python3 build_gate.py && numactl --cpunodebind=1 --membind=1 vivado -mode batch -nojournal -log build_build.log \
      -source build_gate.tcl                                       # the build with the GT clocking gates

The build stops before `write_bitstream` (and has already deleted the previous build's top.bit/bin/ltx)
when bus skew or any timing constraint fails: setup, hold, recovery/removal or pulse width. `ALLOW_TIMING_FAIL=1`
(exactly `1`, bring-up only) writes the bitstream anyway; the log says so on a WARNING line and on
`BUILD DONE ... TIMING FAILED (overridden)`.

`sim/tb_rx.sv` (run_rx.sh) runs tr_rx alone, self-checking: every committed entry and every log record
against an expected list, field by field (seq, epoch, flags, dgram id, peer, count, tokens; kind, code, id,
w, port, aux, header). MD in order / gap / epoch / snapshot; OE in order / gap / duplicate / restart /
epoch change; frames cut to 1, 5, 6 and 7 beats (with a bad and a good FCS, also a 1-beat frame right
after a datagram that logs a record), a bad magic, another port.
`sim/tb_rxdif.sv` (run_rxdif.sh [seeds] [datagrams]) runs two tr_rx copies on one random datagram stream:
one gets random 1-5 beat cut frames between the datagrams, the other idle cycles; entries and events must
match every cycle, and the only extra output allowed is one drop and one zero-header record per 5-beat cut
frame addressed to us.

`sim/tb_spec.sv` (run_spec.sh) runs tr_shell with a beat-level RX driver: bad FCS on 1- and 4-message datagrams
with the firing 'Q' first and second (dropped / killed on the wire), a cut after every beat 1..23 with a good and
a bad FCS, back-to-back failed / good frames, a late verdict (killed although the frame then ends good), a stalled
frame (dropped after 4096 cycles), a parameter write after a rollback (must not fire on the dead top); after each
a fresh 'Q' fires (the core's order ended), no MD gap, no timeout; record and counter totals. Also (verif's B1-B9)
a sweep over message count 1, 2, 3, 4, 8, 16, 40 x the firing 'Q' first / second / middle / last with a bad and a
good FCS (a bad one never lets an intact order out, a good one is never killed), two symbols firing from one
datagram, every frame's OE seq / ip_id contiguous (a killed frame uses neither), an OE fill with a bad FCS (held:
nothing moves), KILL engaged while an order is pending, T2T_COUNT without killed frames. 14 mutants of the
speculation logic (no kill, no bad verdict, gate open, EARLY 12, no synthetic 'C', marker without gap, no dep in
stub / core, pending = good, every close good, no marker, seq advanced on failure, no pend timeout) all fail it or
run_t2t.sh (which fails on any killed good order).
**Log records across a shell reset (`rtl/tr_log.v`, since 0x0011000C).** The log FIFO (xpm, 4096
records) is reset with the shell, and its write side stays busy (wr_rst_busy) for a while after it. tr_log used
to write records into it anyway, so they were dropped: every vio_rst / GT soft reset lost the first records after it,
which are the parameter replay's (verif-am on hardware: 2-3 per reset with the HLS core, 5 with the RTL core, a
LOG_DROPS step and a log_seq gap each time; the parameters themselves were applied). Now the arbiter takes nothing
from the source queues while the write side is busy; they hold their records and their writers wait on room. tb_t2t
checks the log across its reset (no log_seq gap, LOG_DROPS unchanged, all 19 S_PARAM records) and LOG_DROPS = 0 at
the end of the run (every reset race included); MUT_LOG_NOHOLD (the old behaviour) fails both. Note (review-am): the hold waits for the FIFO's write side, which leaves reset only
with both clocks running; if uclk (PCIe user clock) is stopped during a shell reset, the log sources stay held and MD
stays blocked behind them (the core takes no message whose log record has no room) until uclk returns.

**Parameters after a shell reset (`rtl/tr_shell.v`, since 0x00110009).** The strategy core keeps its own
parameter copy, fed by one beat per host write, and is reset with the shell (tr_rst = the TX PCS reset: power-up, or
a GT soft reset such as the debug VIO's vio_rst). The shell's copies (what BAR0 0xE40.. reads back) survive it.
Before, a reset left the core with fv / clip / max_pos 0 while the readback showed the old values, so a plain
`trctl enable SYM on` logged decision 7 "disabled" and never fired (seen on hardware after vio_rst). Now the shell
replays every item the host has written since configuration (fv / edge / clip / max_pos per symbol, USER, RATE,
ACK_TO; never-written items keep the core's defaults, so power-up sends nothing) after each reset, at the lowest
priority of the parameter FIFO; the core logs each as a normal S_PARAM record. ENABLE stays cleared by the reset
(and reads back 0): trading is off until the host re-enables a symbol. Host writes wait while the replay runs (about
20 cycles), so it always completes before any host beat: an ENABLE written right after the reset reaches the core
after USER / RATE / ACK_TO, and the first order carries the host's USER. LOG_CTRL's kind enables (0xE0C [8:0], p_kind_en)
also go back to 0x1FF (all kinds) on the reset and are not replayed: re-write them after a reset if they were narrowed. A host write that
is still in the PCIe-write CDC when the reset hits is applied before it and then cleared by it, or refused and
counted as WR_LOST; either way the readback agrees with the core. tb_t2t covers it: power-up sends no beat; every
replayable item gets a distinct value (USER, RATE, ACK_TO, fv / edge / clip / max_pos per symbol), and after a reset
mid-run all 19 reach the core's parameter input once with the host's value; no order while disabled; readback ENABLE
0, FV / CLIP kept; re-enabling each symbol alone: a top one tick inside the edge does nothing, one at the edge buys at
fv - edge with qty min(clip, max_pos) (clip binds on 0 / 2, max_pos on 1 / 3) and the host's USER; four orders in one
ms (RATE); symbol 3's unanswered order times out after ACK_TO (HLS core). Then 16 resets with an ENABLE written from
6 cycles before the reset (still in the CDC) to 24 cycles after its release, a firing top on its heels: the ENABLE beat follows all 19
replay beats and every order carries the host's USER. Mutants (MUT_NO_REPLAY, MUT_NO_RP_HOLD, MUT_SKIP_LO..HI: skip
replay items LO..HI) all fail it, see PR #16. RX resets (data_valid restart, rx_lock_wd, escalation) never reset the
shell. Older images: after a vio_rst, rewrite every symbol's parameters (`trctl set SYM fv=.. edge=.. clip=..
max_pos=..`), then `trctl enable SYM on`.
**OE responses split over datagrams (ku5p_exchange ME_FAST, PR #15).** The exchange now sends an IOC's 'A' alone and its
'C' I (no fill) or its 'E's in the next datagram (and a self-cross's 'A' apart from the passive 'E'). The trader handles
OE responses per message (tr_rx's OE seq, the cores' oe_resp), so nothing changes here. tb_t2t covers it (stub / hls /
rtl): 'A' alone, then 'C' I, and 'A' alone, then the last 'E' (leaves 0), each in its own datagram: the order stays
outstanding after the 'A' (core modes), ends on the 'C' / 'E' (the next firing top fires), no unmatched / late
response and no ack timeout (ACK_TO 20 us, 40 us waited). Mutant MUT_OE_NOEND (the closing message as an unknown type)
fails it in hls / rtl (the stub has no one-outstanding rule and no counters).
Review additions to tb_spec: MAC backpressure throughout (ot_ready low on 30 % of cycles) with every frame's IP
checksum checked, a parameter-write order on a top whose datagram is still pending after a synthetic 'C' (must carry
that datagram's dep), the RX buffer full with the core stalled (two phases: spec start with marker room only, and
no room; at most 128 entries every cycle), and the log's datagram structure (no input record inside another
datagram). `sim/tb_rxrand.sv` (run_rxrand.sh [seeds]) runs tr_rx with random traffic (0..40 messages, bad FCS,
cuts, bad lengths, trailing bytes, bubbles) and a slow bursty reader, checking the entry stream's invariants
(complete datagram or failed speculative + marker, no header before the verdict, <= 128 entries). Mutants killed:
no marker room check, full = (used == D), a message lost on the last beat committed good, the stub's dep taken from
every input, a 'C' injected mid-datagram. Survivor: id_step without ~kill_q is equivalent (tr_tx takes no order
for 2 cycles after a kill, ab_pend, so the checksum register has the right ip_id again).
`sim/tb_trader.sv` runs trader_port + tr_shell against a peer MAC. It covers an ARP reply; `'Q'`
-> order with every byte and the IP checksum checked; position from a fill; buy and sell;
no-edge; an OE duplicate dropped; gap -> unknown top (a parameter write must not fire); snapshot refresh; bad FCS, bad
version, bad length and fragment drops; epoch change; kill; the position limit; all counters,
the tick-to-trade stats and histogram; and the log (seq without gaps, each header before its
first message, all kinds present, PCIe writes logged, a stats record).

`sim/tb_regbus.sv` runs tr_regbus with the real pcie_pio (MRd/MWr TLPs), an AXI-Lite master, spi_regs,
tr_logdma and a tr_shell stand-in: readback over both masters, 200 + 200 random accesses from both at
once against a model, every PCIe request acked exactly once 2 cycles after pcie_pio's strobe (mutants:
the old one-cycle PCIe or AXI ack both fail it).

`sim/tb_logdma.sv` runs tr_log + tr_logdma with a host memory model and a consumer that follows
the logdma.md polling contract: every record once, in order, intact; head writebacks only over written
data and in whole records; TLPs <= MPS, never across an MPS boundary (MPS 128 and 256, 3DW and 4DW);
ring wrap; a slow host (ring full, stalls, FIFO drops = log seq gaps + tail, no overwrite); EN = 0
drains and PIO continues without a gap; LOG_DATA off in DMA mode; LOG_CLEAR during DMA; RESET
ignored while busy; bus master off; TIMEOUT 1 with a trickle; ABORT in the middle of a TLP (the TLP
finished, nothing after it, held records = LDMA_ABORT_RECS = gaps, EN blocked until RESET); the
keep-alive (no expiry while the host writes TAIL, abort ~1 ms after it stops); restart after an
abort; double LOG_CLEAR (DMA and PIO); 80 stop / restart cycles with PIO in between; a head across
2^32 (a sim-only preload of the engine's head), with a fast and with a slow host (the ring full
across the 32-bit wrap). Each of these mutants fails it: no whole-record rounding, no ring-space check, PIO not gated,
EN = 0 stopping the writer at once, a double pop, an abort that cuts a TLP, no abort count, a
keep-alive not restarted by TAIL, EN accepted after an abort, no stray-marker drop, PIO allowed
while only BUSY, LOG_COUNT counting markers, HEAD_HI latched on the wrong read, a ring-space check
that isn't modulo 2^32.

Load (phase 5, volatile over JTAG; tell R3 first): as k7_link, `program.tcl` with
`build/top.bit`. With more than one JTAG cable on the hw_server (oldgamer has one per card), set
`K7_JTAG_SERIAL=<the K7 cable's serial>`: `open_k7.tcl` then opens only the target whose name contains it
(the xc7k325t check stays as a guard); unset, it scans every target for the K7 as before.

## Hardware results (2026-11-30, TRADER_PORT=B, exsim + oec flow + oec md on zlab ens6d1)

The K7 loaded over JTAG with the port-B build of a27d5d1 (before the fixes on this branch); exsim, oec and
simcheck from main 4b6e988 (static, built on the VM); trctl / trlog on oldgamer; trader config as
trading_sim's default.conf (rate 2/ms, ack 1 ms, sym 0 fv 12060, sym 1 fv 12035, edge 2, clip 5, max_pos 30).

- **Run 1** (40 s flow, 500 msg/s): 14 orders, all acked and filled (qty 60), positions +30 / -30 = max_pos;
  73,651 MD datagrams, 0 gaps; trlog 315,356 records, 0 seq gaps, 0 drops. `simcheck --t2t-scale k7
  --stall-ms 0`: PASS, all invariants.
- **Run 4** (fresh load; trlog started before the config; KILL on before the flow, released ~6 s in):
  36,538 MD messages while killed and 0 orders; the first order 70 ns after the KILL=0 write (the release
  re-evaluates every symbol). simcheck PASS, all invariants. One of two orders fired back to back by the
  release never reached exsim (a timeout; zlab IpInHdrErrors +1): the back-to-back IPv4 checksum bug fixed
  on this branch.
- **Run 4 again on the fixed build** (main f75f19a with TRADER_PORT=B; WNS +0.153 ns, WHS +0.032 ns, 0 critical
  warnings, 39.9k LUTs, 89 BRAM tiles; top.bit sha256 f357f5b224dc1ad87580882c3c80bb318d4282523b392aeaf42721b898c4c317,
  top.bin e4612619eb139d9d6da136178ad13280af7309907b6ba035b428b5c5685ca10b): simcheck PASS, all invariants; 15 orders,
  15 fills, timeouts 0, rejects 0, positions +30 / -30. The two orders fired back to back by the KILL release
  (90 ns apart) were both acked and filled; zlab IpInHdrErrors unchanged. 36,539 MD messages while killed, 0
  orders; one core S_PARAM record per KILL write (2 writes, 2 records). trlog 192,971 records, 0 seq gaps,
  LOG_DROPS 0, WR_LOST 0. t2t 41 / 61 / 48.0 cycles (262 / 390 / 307 ns).
- Check card logs with `simcheck --t2t-scale k7 --stall-ms 0` (`--stall-ms 0` whenever any log is from a card,
  trading_sim/README.md "FPGA logs"); the trader-rate check bins orders by decision time (its trigger `'Q'`
  record to its 0x10 record), not by TX time.
- simcheck needs one session per card load: positions, MD / OE sequence state and the parameter timeline
  (from the log) carry over between exsim runs otherwise.

**Tick-to-trade.** The card's T2T counter (MD frame first beat after the CDC to the order's first beat to
the MAC) gave 41 / 60 / 47.9 cycles min / max / mean (262 / 384 / 306 ns) on hardware against 29 / 41 / 31.5
in simulation. It is the same measurement point; the difference is the datagram shape. The simulation sends
one message per MD datagram, exsim up to four, and the shell holds a frame until its FCS (+4 cycles per
extra 32-byte message) while the core works through the earlier messages first:

| orders | datagram | t2t (cycles) |
|---|---|---|
| 1 | 4-message snapshot, the firing Q first | 29 + 12 (FCS hold) = 41 |
| 10 | 'A' add, then the firing 'Q' | 29 + 4 (hold) + ~13 (the 'A' first) = 46-47 |
| 2 | 4-message snapshot, the firing Q second | 29 + 12 + ~17 (one Q evaluation) = 58-60 |

Hold-until-FCS was replaced on 2026-12-01 by FCS speculation (section above); a faster skip of 'A' / 'X' / 'E' in the core is on the HLS backlog.
