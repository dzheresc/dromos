# ku5p_exchange

Exchange on the KU5P card: order ingestion, order books, matching engine, market data publisher, event log over PCIe. Part of the trading sim; see `ku5p_exchange/doc/architecture.md` and `ku5p_exchange/doc/protocol.md`.

Status: phase 4, the RTL shell. `model/` holds the C++ reference model and `exsim` (see `model/README.md`),
`hls/match_engine` the HLS core. The FPGA design (`rtl/`, `build.tcl`) wraps the core; simulations pass
(see "RTL shell" below). Accepted on hardware 2026-12-01 with k7_trader 8b68e01: 10-minute soak at 20k msg/s,
simcheck 0 violations, 138 M log records from both cards with 0 lost.

**In the KU5P flash since 2026-12-03 09:3x UTC: a96edbb, VERSION 0x0010000A** (low-latency GT on lanes 1 and 2, see "gtll"; cut-through RX with the RX reset-window fix, OE datagram close on idle, cut-through TX). Trader order → first response p50 851 ns (915 on 7edc771). It is a single image at 0; MultiBoot was shelved once the KU5P got a JTAG cable. 7d1747f (0x00100003) and 2636a16 (0x00100004) were in flash earlier that day and must not be flashed again: they can commit a garbage datagram after a lane RX reset during traffic. The previous images are backed up on oldgamer in `~/flash_backups/`, with copies in the VM's `~/work/lab-import/flash_backups/`:
- 7edc771, 0x00100008 (restore target): `ku5p_flash_ku5pex-7edc771_0x00100008_2026-12-03.bin`
- 8fe46a0, 0x00100001: `ku5p_flash_ku5pex-8fe46a0_0x00100001_2026-12-02.bin`
- 7d1747f, 0x00100003 (reference only): `ku5p_flash_ku5pex-7d1747f_0x00100003_2026-12-02.bin`
- ku5p_10g v3, 0x000A0003

### Cut-through on hardware (2026-12-02)

The A/B ran at 20k msg/s with the K7 running k7_trader 80a56fc. Results are in `~/work/e2e_results/verif_hw_ct_spec_1212/` on the VM.

Exchange in to out, p50 (ns), base 8fe46a0 → 7d1747f:
| Response | Base | Cut-through |
|---|---|---|
| 'A' to client | 493 | 378 |
| 'A' to trader | 467 | 352 |
| 'C' to client | 474 | 358 |
| 'E' (resting) to client | 685 | 570 |
| 'E' (aggressor) to trader | 781 | 666 |

Every class is 18 core cycles (115 ns) faster, and simcheck PASSes in both the JTAG soak and the soak from flash.

The p90 of the trader 'A' rose from 467 to 787 ns. That is a change in workload mix, not a regression. The trader's second order of a back-to-back pair (< 200 ns apart) waits behind the first order's outputs, because the engine handles inputs serially. Faster responses let the trader fire such pairs more often: 8.8% → 13.1% of orders, which crosses the p90 line.

Within each class the latency in cycles fell:
| Class | Base | Cut-through |
|---|---|---|
| single | 73 | 55 |
| first of pair | 73 | 55 |
| second of pair | 141 | 123 |

Order → first response, p50/p90/p99 (soak from flash): 1177/1184/1613 → 992/998/1421 ns.

`include/trading_proto.h` is the canonical protocol header (copies in `k7_trader/include` and `order_client/include`) (sha256 prefix `17bc4acf34d6d9b4`); change all three copies together.

## Log event codes (authoritative)

Every engine record has component 1, `port` = the input's lane, the call's `ts`, and the input
message (OE message or CTRL container) in `msg`, except where noted. The 0x20 and 0x30 engine
events are the HLS core's table (`hls/match_engine`), field for field.

Message copies (0x01 OE in, 0x02 OE out, 0x03 MD out) have code 0, peer = the session's (IPv4, UDP
port), and the message in `msg`. 0x05 headers: code 1 in, 2 out, with the header in `msg[0..15]`.
On the FPGA the RTL logger makes the copies and the 0x10 decisions are not emitted. Set
`log_opts = {false, false}` to get the same set from the C++ model (`model/`).

| kind | code | name | peer_ip | peer_port | aux | msg |
|---|---|---|---|---|---|---|
| 0x20 | 1 | CLEAR done | 1 (next match id) | 0 | orders canceled | input |
| 0x20 | 2 | band base set | base | symbol | 0 | input |
| 0x20 | 3 | halt changed | 1 halted / 0 resumed | symbol | 0 | input |
| 0x20 | 4 | book full (first `'F'` since a slot was last free) | 0 | symbol | capacity | input |
| 0x30 | 1 | band change ignored (orders resting, symbol ≥ NSYM, or band past 2^32-1) | base | symbol | 0 | input |
| 0x30 | 2 | unknown CTRL type, or halt for symbol ≥ NSYM | type | symbol | 0 | input |
| 0x30 | 0x0110..0x0114 | transport: bad magic / version / length / count, unknown port | peer | peer port | the bad value | first 32 bytes of the datagram |
| 0x30 | 0x0115 | session table full | peer | peer port | sessions | the 16-byte header (bytes 16..31 zero: on the FPGA the merge decides before the first message is read) |
| 0x30 | 0x0116 | engine input FIFO full (RTL) | peer | peer port | - | - |
| 0x30 | 0x0117 | socket error (exsim) | peer | peer port | errno | the header |
| 0x10 | 1 | reject | 0 | 0 | reason char | input |
| 0x10 | 2 | accept | order ref | 0 | slot | input |
| 0x10 | 3 | match | aggressor ref | 0 | match id | the MD `'E'` |
| 0x10 | 4 | rest | order ref | 0 | slot | the MD `'A'` |
| 0x10 | 5 | IOC remainder canceled | order ref | 0 | canceled qty | input |
| 0x10 | 6 | user cancel | order ref | 0 | canceled qty | input |
| 0x40 | 1 | stats snapshot, every 100 ms | rx messages | sessions | drops | see below |

Transport codes are 0x0110..0x0117: on the FPGA they come from the RTL front end, which owns codes
0x0100 and up (protocol.md "Event code ranges"), so they can't collide with the engine's 0x30 codes.

### Stats record (kind 0x40, code 1)

| field | value |
|---|---|
| `peer_ip` | OE messages received |
| `peer_port` | sessions in the table |
| `aux` | datagrams dropped (all 0x30 transport drops) |
| `msg` words 0..7 (u32) | orders accepted, fills, cancels (user + IOC + CLEAR), rejects, live orders, next MD seq, rx datagrams, tx datagrams |

Counters are since reset/start and not cleared by `CLEAR`, except `live` and the MD seq. On the FPGA,
rx/tx datagrams are summed over the lanes; per-lane counts are in the BAR0 counters.

## BAR0 trading registers (0xE00–0xFFC)

The pre-existing ku5p_pcie / ku5p_10g map below 0xE00 (VERSION, FEAT, SPI flash, REBOOT, per-port
registers) is unchanged; ku5p_10g's latency generator (0xE00–0xE7C) is not part of this design.
All registers are 32-bit. Writes to RW/WO registers in this range are logged as kind 0x20 code
0x0100 (protocol.md); writes to RO or reserved registers are ignored and not logged.

| offset | name | access | meaning |
|---|---|---|---|
| 0xE00 | `LOG_COUNT` | RO | protocol.md "Log registers" |
| 0xE04 | `LOG_DATA` | RO | 32-bit reads only |
| 0xE08 | `LOG_DROPS` | RO | |
| 0xE0C | `LOG_CTRL` | RW | |
| 0xE10 | `CLEAR` | WO | write 0x434C5221 ("CLR!") to run CLEAR; other values are ignored (and logged); reads 0; CLEAR is done when `EPOCH` has incremented |
| 0xE14 | `SNAP_MS` | RW | MD snapshot period in ms, 1..1000 (larger values are clamped to 1000), reset 1; 0 = snapshots off (bring-up only; receivers then rely on sequenced `'Q'`s) |
| 0xE28 | `MAGIC` | RO | 0x45584348 "EXCH" |
| 0xE34 | `LOG_SEQ` | RO | last log sequence number assigned |
| 0xE38 | `EPOCH` | RO | current epoch |
| 0xE40 + 0x10·s | `BAND_BASE[s]` | RW | price band base of symbol s (0..3), reset 10000; applied only while the symbol's books are empty and `base + 4095 ≤ 2^32-1`; **reads return the applied value**, so a refused write is visible as no change |
| 0xE44 + 0x10·s | `HALT[s]` | RW | write: any nonzero 32-bit value = halt, 0 = resume; reads 1 / 0 (the applied state) |
| 0xE80 + 0x10·l | `MD_DST_IP[l]` | RW | MD destination for lane l (0..3), IPv4 numeric (see "quasi-static" below the table) |
| 0xE84 + 0x10·l | `MD_DST_MAC_LO[l]` | RW | MAC[31:0], i.e. the last four bytes (02:4B:37:00:00:6E → 0x3700006E), same convention as ku5p_10g's port MAC registers |
| 0xE88 + 0x10·l | `MD_DST_MAC_HI[l]` | RW | [15:0] MAC[47:32], the first two bytes (→ 0x024B); [31] enable |
| 0xE8C + 0x10·l | `MD_DST_PORT[l]` | RW | UDP port, reset 9100 |
| 0xE18–0xE24, 0xE2C–0xE30, 0xE3C, 0xEC0–0xEFC, 0xF2C–0xF3C, 0xF80+36–0xFFC | reserved | RO 0 | writes ignored and not logged |
| 0xF28 | `CNT_TX_ABORT` | RO | TX frames sent with /E/: ended early by the cut-through gate, or by a MAC TX underflow (all lanes; should stay 0) |
| 0xF00 | `CNT_OE_IN` | RO | OE messages accepted into the engine |
| 0xF04 | `CNT_ACCEPTED` | RO | `'A'` sent |
| 0xF08 | `CNT_REJECTED` | RO | `'J'` sent |
| 0xF0C | `CNT_FILLS` | RO | fills (match ids issued) |
| 0xF10 | `CNT_CANCELED` | RO | `'C'` sent (all reasons) |
| 0xF14 | `RESTING` | RO | orders resting now |
| 0xF18 | `MD_SEQ` | RO | next MD sequence number |
| 0xF1C | `CNT_MD_OUT` | RO | MD messages sent (sequenced, one copy counted) |
| 0xF20 | `CNT_IN_DROPS` | RO | datagrams dropped: input FIFO full |
| 0xF24 | `SESSIONS` | RO | session table entries in use |
| 0xF40 + 0x10·l | `LANE_RX[l]` | RO | frames received on lane l |
| 0xF44 + 0x10·l | `LANE_TX[l]` | RO | frames sent on lane l |
| 0xF48 + 0x10·l | `LANE_DROP[l]` | RO | datagrams dropped by validation on lane l |
| 0xF4C + 0x10·l | `LANE_FCS[l]` | RO | frames with a bad FCS on lane l |
| 0xF80 + 4·i | `CNT_REJ[i]` | RO | `'J'` per reason, i = 0..8 for S, P, Q, D, F, R, W, H, T |

**Quasi-static settings.** `MD_DST_*`, `SNAP_MS` and the per-lane IP / MAC registers (0xD20..0xD28 + 0x40 n,
ku5p_10g map) cross into the core / lane clocks as plain multi-bit registers (2-flop, no handshake): a value
rewritten while traffic flows can be seen half old, half new for a cycle, so one datagram may go to a mixed
address. Change them only while that lane / destination is idle or disabled (MD: clear the enable bit
first, write, then set it). `BAND_BASE` and `HALT` are safe at any time: they reach the engine as CTRL
messages through a FIFO.

All counters are 32-bit, wrap, reset at power-up / reset (not by `CLEAR`, except `RESTING`, `MD_SEQ` and `SESSIONS`, which follow the state).

Reset MD destinations, port 9100: lane 1 → 10.20.0.1 / 02:4B:37:00:00:6E (K7 SFP A, k7_link), lane 2 →
10.30.0.2 / 24:8A:07:6E:19:B0 (zlab ens6), both enabled; lanes 0 and 3 disabled. A destination with an
all-zero MAC is never sent to, even if enabled. `exsim` accepts the same writes on stdin (`w <offset> <value>`) and logs them
the same way.

## RTL shell (`rtl/`, ku5p_exchange top)

Built on ku5p_10g (`rtl/top.v`, `qsfp10g.v`, `link_port.v`): PCIe endpoint, flash SPI and REBOOT
unchanged (pcie_cq_pio.v, spi_regs.v, fpga_reboot.v are byte-identical to ku5p_pcie's), the 4 QSFP lanes
with their MAC + ARP/ping/UDP-7 responders, the BAR0 map below 0xE00. ku5p_10g's latency generator is
removed; 0xE00..0xFFC is the trading map above. VERSION 0x00100015 (0x00100014 + ex_tx at 2 beats per core cycle into 128-bit lane TX FIFOs (ex_txw), one read port per message bank, constant bits zeroed; doc/symeng.md 'ex_tx'; tb_p90 NENG=2: single 'A' 243.2 ns / aux 32 (= main), double A2 36, sweep6 A2 45; 0x00100014 0x00100012 + per-symbol match engines with the per-word OE arbiter and the CLEAR fixes, doc/symeng.md; 0x00100013 the timing probe 236bf7a, never released; 0x00100010's async LUTRAM read again (RD_REG 0), with the lane reset synchronized into wr_clk before it reaches the reset-less pointers (review-am B1), the data checked by build.tcl's RXCDC DATA gate after route instead of a bus skew; 0x00100011 0x00100010 with ex_rxcdc RD_REG = 1: the LUTRAM read registered, +1 core cycle / +6.4 ns (tb_p90 243.2 -> 249.6 ns), so the crossing's data is a clean 139-register bus skew against its write pointer and the async read no longer feeds ex_rx; 0x00100010 0x0010000F + low-latency lane RX crossing: ex_rxcdc's xpm_fifo_async replaced by a LUTRAM Gray-pointer FIFO with an asynchronous read, rxcdc_cdc.tcl; ex_rx first beat 73.1 -> 41.1 ns in tb_ex; 0x0010000F 0x0010000E + ex_rx releases an OE datagram 2 cycles after its last beat instead of 4, after the same FCS verdict: messages written on their own beat, the header entry written early, cp moved at the good last beat; tb_ex order in -> 'A' out 281.6 -> 268.8 ns; 0x0010000E 0x0010000D + ex_log holds while the log FIFO is write-busy after a reset (tb_logrst), and the gate's length term dropped, see "TX trims"; 0x0010000D 0x0010000C + TX / merge trims, see "TX trims" below: gate PRE 0, merge FIFO bypass, no MAC TX FIFO; trader order -> first response 339.2 -> 288.0 ns in tb_p90; 0x0010000C 0x0010000B + match engine latency options, ME_FAST: the 'A' 4 cycles after the engine takes the order, was 16 IOC / 24 passive; engine streams identical, but the 'A' of an IOC no-cross / self-cross now goes in its own OE datagram, one extra frame and header log record per such input; see hls/match_engine/README.md "ME_FAST"; 0x0010000B 0x0010000A + PHY pipeline trim: eth_phy_10g TX / RX_SERDES_PIPELINE 0, one PCS clock less each way, about -12.4 ns per direction in tb_gtll; 0x0010000A 0x00100009 + review-ll fixes: LL buffer-bypass reset, one CLR net per GT direction; 0x00100009 main 0x00100008 + the low-latency GTY lanes of tx-ex-gtll, see "GT lanes" below; 0x00100008 cut-through TX; 0x00100007 RX reset-window fix; 0x00100006 low-latency GTY lanes on tx-ex-gtll only; 0x00100004 OE close on idle; 0x00100003 cut-through RX; 0x00100001 before,
0x00100000 before the log DMA),
MAGIC "EXCH".

**GT lanes (`rtl/qsfp10g.v` gt_lane, VERSION 0x00100006 on tx-ex-gtll, 0x00100009 merged onto main).** Per lane, qsfp10g's GTLL_LANES (default 4'b0110)
picks the low-latency path (lanes 1 = K7 trader and 2 = zlab client) or the buffered one (lanes 0 and 3: gty10g_full
/ gty10g_ch, 64B66B_ASYNC gearbox, TX/RX buffers, 156.25 MHz user clocks, as before 0x00100006). Lane 0 owns the QPLL
and must stay buffered. All four low-latency lanes do not fit the clock routing (58cc162: place_design 30-678, 6
BUFG_GT + 2 BUFGCE per lane); the free-running 100 MHz is the system oscillator (H23/H24) since 58cc162.
Low-latency lanes: GTY wizard gty10g_ll_ch (gen_ip.tcl): 64B66B
sync gearbox with a 4-byte internal width, TX and RX buffers bypassed (the wizard's buffer-bypass controllers
realign after every reset), RXUSRCLK from the recovered clock. TXUSRCLK2 / RXUSRCLK2 are 161.13 MHz with one
paused cycle in 33 (TXSEQUENCE 32 / RXDATAVALID low); the PCS, the MAC (link_port) and everything on
lane_txclk / lane_rxclk run on BUFGCE-gated copies, 32 edges in 33 = 156.25 M edges per second (as k7_trader),
so they close at 6.206 ns. The GT's RX USRCLK / USRCLK2 BUFG_GTs load only the GT (their Max Skew check); the
fabric's RX clock is a third /2 BUFG_GT on the same source with the same CLR (~rxpmaresetdone, PG182), so all
three leave every PMA reset phase-aligned (UG572). TX takes its BUFGCE straight off TXUSRCLK2 (each USRCLK pair
in a CLOCK_DELAY_GROUP, clock_groups.tcl).
Latency, XGMII to XGMII per direction (sim, no cable; the figures in this paragraph are from before 0x0010000B, which
takes one SERDES pipeline register out of each direction: tb_gtll buf0 lane 1 88.955 .. 95.161 ns against 101.367 .. 107.573, the
buffered lane 0 158.388 against 171.188 ns): about 101 ns mean against 171.2 ns with the earlier
64B66B_ASYNC gearbox and TX / RX buffers (`sim/tb_gtlat.sv`; the PCS alone is 44.8 ns). It is not constant:
within one lock a frame sees 0 or 1 extra gated cycle (6.2 ns) from where the 1-in-33 TX / RX pauses fall, and
each PMA reset re-picks USRCLK2's phase against USRCLK (half-cycle, 3.1 ns steps) and the word / block alignment
(whole UI): up to 9.3 ns within a lock and 12.7 ns across locks in `sim/tb_gtll.sv`, which runs the production
gt_lane through watchdog resets, wizard resets (QPLL relock), cable pulls and +/-200 ppm. QSTAT [31:28] is now
a sticky buffer-bypass alignment error per lane (it was the async gearbox's datavalid drop).
Reset and clock rules on the low-latency lanes (review-ll, 2026-12-03, tx-ex-gtllm):
- The wizard's buffer-bypass controllers are held in reset while their user clock is inactive
  (`gtwiz_buffbypass_{tx,rx}_reset_in = ~gtwiz_userclk_{tx,rx}_active_out`, PG182). Tied to 0 (up to 34107f5), their
  done output stayed 1 from the previous alignment, so after every reset but the first the PCS left reset for 2
  cycles (12.4 ns) when the wizard's reset finished, then went back into reset for the ~2.3 us alignment: an
  xpm_fifo_async reset protocol violation for the cut-through RX FIFO behind it. tb_gtll now checks that rx_rst and
  tx_rst fall once per reset, only with the alignment done (the old tie-off FAILs: 20 re-asserts in wd20; so does
  releasing rx_rst without the bb_rxd term), and tb_rr drives such double pulses and a lane clock that stops in reset.
- The CLR of each direction's three BUFG_GTs (the wizard's USRCLK / USRCLK2 and the fabric /2 copy) is one net
  (`txclr` / `rxclr` in gt_lane); `gt_clr_check.tcl`, sourced by build.tcl after opt_design, fails the build unless
  every low-latency lane and direction has a single CLR driver (on the routed design: one BUFG_GT_SYNC).

**gtll status and handoff (2026-12-03).** Branch tx-ex-gtll on tx-ex-oeclose d19579f. Reference build of 5fb9a42
(~/work/ku5p_builds/ku5pex-5fb9a42-ref, REFERENCE ONLY, NEVER FLASH: d19579f predates the RX reset-window fix):
WNS +0.004, WHS +0.001, Max Skew after place: GT USRCLK pairs +0.467..+0.789 (PCIe PIPECLK +0.155 / CORECLK +0.201,
as in every build). Left to do: merge onto main (conflicts expected in README.md, rtl/top.v, sim/tb_pcie.v; rtl's
cut-through TX adds a lane_txufl port and .tx_ufl on link_port in qsfp10g.v, outside gt_lane), then a fresh VERSION,
the gated build and the hardware A/B (latency, C1/C5/C8 on the card). Merged onto main (7edc771 features: cut-through RX/TX, OE
close, RX reset-window fix, CNT_TX_ABORT) as branch tx-ex-gtllm, VERSION 0x00100009; the cut-through TX gate and the
MAC underflow count run on the gated lane TX clock of lanes 1 and 2 (tb_cttx3 is that clock). Simulation:
`numactl --cpunodebind=1 --membind=1 sh sim/run_gtll.sh` with env LANES, GTLL_MASK (2 = lane 1 low latency), EVLANE,
NWD / NALL / NPULL / PULL_US, PPM, FLEN / GAP (run set used: wd20 NWD=20, all5 NALL=5, pull2 NPULL=2, +/-200 ppm with
FLEN=180 GAP=1 NWD=3, buf0 EVLANE=0; all PASS). Build with the Max Skew gate: `python3 build_gate.py` (writes
build_gate.tcl from build.tcl), then `numactl --cpunodebind=1 --membind=1 vivado -mode batch -nojournal -log
build_build.log -source build_gate.tcl`; check `grep -E '^(GATE FAIL|ERROR|BUILD DONE)' build_build.log`.

**Log DMA (v2 log transport, `rtl/ex_logdma.v`, BAR0 0x100..0x17F).** The register block, ring and host
contract are in [doc/logdma.md](doc/logdma.md) (shared with k7_trader). ex_logdma runs on the PCIe user
clock and takes whole records from ex_log's user-clock FIFO (the one the PIO reads drain) into an
8-record buffer, then writes them to the host ring as RQ memory writes of up to min(MPS, 256 B) (4
records at MPS 256, 2 at 128), never across an MPS-aligned boundary, followed by an 8-byte head
writeback. With EN = 0 (reset) the card is v1 PIO; while EN or BUSY, `LOG_DATA` reads 0. STALLS counts
episodes (the writer starting to wait for ring space). ABORT (CTRL[2]) and the keep-alive (KA_MS,
default 200 ms, restarted by TAIL writes and by setting EN) finish a TLP already on the stream, discard
the rest of the buffer into ABORT_RECS (0x144), send nothing more and lock EN off until RESET. The
engine resets with the register block and on a PCIe link reset (`user_reset`). The RQ interface is otherwise unused; RC stays tied off.

```
lane RX (MAC, frame FIFO) -> lane->core FIFO -> ex_rx (lanes 1, 2) -> ex_merge (sessions, CTRL) -> ex_tap
   -> match_engine (HLS) -> ex_tap -> ex_tx -> core->lane frame FIFO -> link_port aux TX -> lanes 0..3
ex_tap / ex_rx / ex_merge / ex_tx / ex_regs records -> ex_log (URAM) -> BAR0 (ex_regs)
```

| file | |
|---|---|
| `rtl/ex_core.v` | the shell top: MMCM core clock, protocol clock, lane FIFOs, all blocks below |
| `rtl/ex_rx.v` | per lane OE front end: parse, validate, realign, commit at the frame end, drop records |
| `rtl/ex_merge.v` | session table, datagram-granularity merge of lanes 1/2 + CTRL, 512-entry engine input FIFO |
| `rtl/ex_tap.v` | engine-boundary tap: ordered log copies, datagram ids and output boundaries, counter events |
| `rtl/ex_tx.v` | OE and MD datagrams, MD replication, framing, epoch handling, output header records |
| `rtl/ex_log.v`, `ex_lfifo.v` | the log: 6 sources, round robin, log seq, 4096 x 512 b URAM FIFO, PIO read side |
| `rtl/ex_regs.v` | BAR0 0xE00..0xFFC, CTRL messages, SNAP_MS timer, stats record, counters |
| `rtl/ex_defs.vh` | log record builder, event codes |
| `rtl/verilog-ethernet/ptp_clock_cdc.v` | local replacement (core cycle counter Gray-crossed into the lane RX clock) |

**GT RX lock recovery (`rtl/rx_lock_wd.v`).** Each lane's GT RX datapath reset (gtwiz_reset_rx_datapath_in,
i.e. GTRXRESET: PMA, CDR, DFE, PCS) is pulsed by eth_phy_10g's own RX watchdog (`serdes_rx_reset_req`: no
block lock or saturated bad blocks for 16 x 125 us, so a retry about every 2 ms), as in Corundum, and by a
backstop in the free-running clock when no block-lock heartbeat (an rxclk toggle every 256 cycles while
locked, so a stopped rxclk counts as no lock) has arrived for 100 ms; QCTRL[7:4] still
resets a lane by hand. No PLL reset: QPLL0 is shared by all four lanes. The lane status register
(0xC20 + 0x20 n) counts, saturating at 255: [15:8] lock-loss episodes (a watchdog reset after the lane had
held a qualified lock, block lock with uninterrupted heartbeats for 10 ms; bring-up before the first lock
counts 0, and one outage counts 1 however many retries and short lock blips it has: with a 256-cycle
qualification one 2 s zlab ens6 bounce counted 27, as the CX3's laser came up). Episodes are distinct
outages of a stable link: **a link that never holds lock for 10 ms counts 0 episodes** (a lane flapping
every few ms, or one whose lock drops for more than ~3.4 us more often than every 10 ms, stays at its
count, and so does a 9 ms working link between two losses); check [23:16] retries and LANE_FCS
(0xF4C + 0x10 l) for those. [23:16] counts all watchdog resets (bring-up included: a ConnectX-3 partner that needs 0.5 s to
restart its TX after a load saturates it, as R3 saw on lanes 2 and 3). Before this a lane that came out
of its one reset unlocked stayed down until the next load (lane 2 after one JTAG load of b226b23: hiBER,
RX clock +1870 ppm). `tb_rxwd` covers it (requests during PCS reset ignored, one 16-cycle pulse per
request, backstop every 100 ms without lock, also with rxclk stopped while locked, manual bit,
episodes once per outage after a qualified lock, not during bring-up nor for 2..100 us lock blips in
an outage, a 600-rxclk drop without a reset request restarting the qualification and a 200-rxclk one
not (the HB_GAP threshold), both counts saturating); mutants FAIL, HB_GAP 1000 and 100 included.

**Clocks.** core_clk = 156.25 MHz from an MMCM on the 100 MHz system oscillator (H23/H24, 100 x 12.5 / 8; since
0x00100006 on tx-ex-gtll, 0x00100009 on main: it was the QSFP oscillator, whose BUFG_GT site the lanes now need; -1.5 ppm apart on the card, so the
lane / core FIFOs see the same small offset as from the far end. The per-second rate window is timed from the same
system oscillator, so the lane RX / TX Hz registers read 156.25 MHz within the two oscillators' offset, not exactly:
about 230 Hz off on the card, up to ~31 kHz at the +-200 ppm the crystals allow; tb_cttx4/5 run the gated lane clock
at +-200 ppm against the core); not a lane's TXUSRCLK2, because the four TX user clocks come from
separate TXOUTCLK dividers with no fixed phase and a lane reset would stop the core. The engine, the front
and back ends, the logger and the protocol clock (cycles; ns = cycles * 32 / 5) run on it. Lane TX/RX
clocks stay per lane; every crossing is an async FIFO or a Gray counter. `clock_groups.tcl` (sourced after
synth_design) makes core_clk and each lane TX clock its own asynchronous group. PCIe user_clk: registers
and the log read side.

**Decisions (design note + review, 2026-11-29).**
- One 16-entry session table keyed (lane, ip, port) -> 4-bit index (the engine carries it; the back end
  and the tap read the address by index). It is emptied at the CLEAR's epoch beat, after ex_tx has sent the
  CLEAR's 'C' 'K' responses (clr_done); OE datagrams that arrive while a CLEAR is outstanding wait in the
  ex_rx buffers (an overflow there is an E_FIFO_FULL drop).
- FCS hold = store and forward behind the MAC's RX frame FIFO (bad-FCS frames never come out). It costs
  the frame length (12 cycles for a 1-message datagram); cut-through with commit at the FCS is a v2 item.
- RX timestamp = the frame's first beat at the MAC RX (lane RX clock): the MAC's PTP tuser path, fed with
  the core cycle counter through xpm_cdc_gray (32 bits), travels with the frame through the frame FIFO.
- Engine input FIFO: 512 entries x 352 b in BRAM (engine word 288: msg + {first, dgram_id, lane, session,
  src}; + the RX cycle 64). A datagram is admitted only whole and only with 8 entries left for CTRL; CTRL
  messages ('K', 'B', 'H', 'S') are never dropped (the register side waits).
- Snapshots enter the engine as CTRL 'S' only (SNAP_MS timer); ex_tx just packs what the engine emits.
- Log order: every engine-boundary record goes through ex_tap's single ordered stream (outputs before a new
  input in the same cycle), so log_seq is processing order and an OE-out copy never overtakes its OE-in.
  Streams stall only for that one-record-per-cycle contention; a full log FIFO drops and counts.
- Output datagrams: OE per session, closed at the engine's `last`, at 40 messages or at a session change;
  no coalescing across inputs in v1. MD closed at `last` or 40, one copy per enabled destination.
- BAR0 reads never depend on the core clock or the engine: registers and shadows (26 us) in the user
  clock, LOG_COUNT/LOG_DATA from the logger's user-clock side, LOG_SEQ via a Gray crossing. If the core
  clock stops (no shadow for ~0.8 ms), the shadowed reads return 0xDEADBEEF.
- Log FIFO in URAM (8), engine 16: 24 URAM of 64.

**Latency.** Measured in tb_ex (the output header record's `aux`: MAC RX first beat of the input ->
first beat of the OE frame into the lane's TX FIFO, core cycles; and XGMII /S/ of the order in -> XGMII
/S/ of the 'A' out, i.e. including both MACs but not the PCS/GT). Since tx-ex-cutthrough (VERSION
0x00100003):
- **Cut-through RX.** ex_rx takes the MAC's own RX output (link_port `r_*`, before the RX frame FIFO, in
  the lane RX clock) through one async FIFO. It commits a datagram only at the frame's last beat with a
  good FCS, so nothing reaches the merge before the FCS check. A bad FCS or /E/ rolls the buffer back
  silently, as before: there is no record, and the MAC counts it (LANE_FCS). A frame cut off by an RX
  reset is rolled back when the next frame's first beat arrives (`r_tfirst`). The responder still uses
  the frame FIFO.
- **RX reset window.** The lane->core FIFO (`rtl/ex_rxcdc.v`) writes whole frames only. A frame that starts
  while the FIFO is in reset or reset-busy (just after a lane RX reset) is not written at all; before
  this fix its head was lost and its tail could be glued onto a frame cut off by the same reset (in
  7d1747f / 2636a16). tb_rxrst covers it; the ungated FIFO and a per-beat-only gate both FAIL it.
  Since the 4dba632 review, two hardening steps:
  - A full FIFO also blocks writes from that beat to the frame's end, so a stalled core clock cannot punch
    a hole in a frame.
  - After a core reset, ex_rx (FIRST_SYNC) ignores beats until the first s_first: the FIFO keeps draining
    during the reset, so the first beat after it may be mid-frame.
  - Benches: tb_rr (review-dromos's random-reset bench, 3000 resets at +200 ppm), tb_rrfull (the same
    with the core clock stopping), and a core-reset phase in tb_rxrst (a frame whose payload holds an OE
    frame at a beat boundary). Their mutants FAIL: full not blocking, and FIRST_SYNC = 0.
- **1-cycle merge.** ex_merge pops combinationally and admits the next datagram's header right after the
  last message, so it takes one entry per cycle (it was 2). Its decisions are unchanged: tb_mergeq shows
  identical output streams.
- **TX.** ex_core's lane TX FIFOs are no longer frame FIFOs: the MAC's TX FIFO already holds each frame
  until it is complete.

| 1-message 'O', lane 2 (tb_ex, ns from XGMII /S/ in) | c29443f | tx-ex-cutthrough |
| --- | --- | --- |
| MAC RX first beat | 25.6 | 25.6 |
| ex_rx first beat (after the RX frame FIFO + lane FIFO / the lane FIFO) | 181.9 | 73.1 |
| ex_rx commit (frame end, FCS) | 258.7 | 149.9 |
| merge FIFO write | 297.1 | 181.9 |
| engine in | 316.3 | 201.1 |
| engine OE out | 463.5 | 348.3 |
| TX FIFO first beat | 482.7 | 367.5 |
| XGMII /S/ out | **704.0** | **512.0** |
| aux, resting 'O' -> 'A' / IOC 'A' to the bot / fills 'E' (core cycles) | 78 / 73 / 107, 122 | 60 / 55 / 89, 104 |

Not changed, and still the largest items:
- the engine itself, 147 ns (HLS; since 0x0010000C the 'A' leaves it after 4 cycles, 26 ns, and the trader's 'A' aux drops from 53 to ~41 cycles);
- the frame time ex_rx holds for the FCS, about 77 ns for a 1-message frame;
- the lane RX FIFO crossing, about 48 ns;
- the MAC TX frame FIFO plus the TX MAC, about 145 ns from the TX FIFO first beat to /S/ out.

**OE datagram close (tb_p90).** An OE datagram now also ends in the first cycle with no OE word (ex_tap
`bo_close`). Before, it ended only at the engine's `last` or at the next word for another session.
- **Why.** In the HW tail, the second of two back-to-back trader IOCs had its 'A' wait for the
  engine's next OE word, about 15 cycles, and then for an MD copy that ex_tx started meanwhile. The p90
  of 'A' to the trader is the second-of-double class: 8.8 % of trader orders on c29443f, 13.1 % on the
  cut-through build.
- **Effect** in tb_p90, aux in core cycles (before -> after):
  - single IOC: 'A' 55 -> 53, 'E' to the trader 104 -> 83;
  - double: A1 / E1 / A2 / E2 = 55 / 104 / 124 / 156 -> 53 / 83 / 84 / 114.
  - tb_ex: fills 'E' 89 / 104 -> 68 / 83.
- **Unchanged.** Words the engine streams back to back still share a datagram, the session seq stays
  contiguous (it is assigned at send), and MD is untouched.
- **Not done.** A TX path per lane would take the double's A2 to about 80, deferred. The engine's
  serial processing (HLS) sets the floor.
- **Running it.** `run_sim.sh tb_p90` (not in the default list) is self-checking. It runs four sweeps:
  single, double, 2-fill, and the trader crossing its own order. Limits: single 'A' <= 55 cycles, the
  double's second 'A' <= 90. Every OE output header's dgram id must be new and carried by its message
  copies; the self-cross case gives one session consecutive OE words with gaps. The mutant "ex_tap does
  not clear oe_open on close" FAILs it (reused ids). Options as XSIM_ARGS `-testplusarg`s: `+ONE` /
  `+TWO` (one sweep), `+RMIN=` / `+RSTEP=` / `+RMAX=`, `+TRACE` (timeline).

**Cut-through TX (tx-ex-cttx, VERSION 0x00100008).** No frame is stored whole on the way out any more:
- **MAC.** link_port's MAC TX FIFO is no longer a frame FIFO, so TX_FRAMES now counts frames entering it,
  aborted ones included.
- **Start gate.** A per-lane gate (`rtl/ex_txgate.v`, lane TX clock) sits behind ex_core's lane TX FIFO.
  It starts a frame once PRE + 2 + (IPv4 total length >> 8) beats are buffered (PRE = 2; 0 since 0x0010000D), or once its
  last beat is in. That is at least PRE + frame_beats/32 + 1, enough for today's lane clock and for the
  gated 161.13 MHz one (one edge in 33 held). ex_tx only writes a frame once its datagram is complete,
  one beat per core cycle.
- **Abort.** A frame that still runs dry ends at once with a tlast + tuser beat: /E/ on the wire, never
  a short good frame. The rest of it is discarded and counted in `CNT_TX_ABORT` (0xF28), which also counts
  any frame the MAC itself sent with /E/ after a TX underflow (link_port `tx_ufl`, through qsfp10g).
  A frame over 16 beats that has no usable length starts once the gate's 16-beat buffer is full.
- **Core reset.** A frame cut by a core reset comes out of the lane TX FIFO with tuser and goes out
  with /E/ as well.
- **tb_ex.** XGMII /S/ out moves from 512.0 to 460.8 ns. tb_p90 order -> first response: 467 -> 416 ns.
  aux is unchanged (it ends at the TX FIFO).
- **tb_cttx0..5.** An ex_tx-like writer -> lane FIFO -> gate -> link_port MAC -> peer MAC, at lane clock
  = core frequency, +200 ppm, -200 ppm, the gated 161.13 MHz clock, and the gated clock at +200 / -200 ppm
  (modes 4 / 5, review-ll: the core runs on the system oscillator since 0x00100009). review-dromos added two phases:
  responder traffic (ARP and UDP echo up to 1400 B) mixed with 1500 aux frames, and 3000 frames with
  random writer stalls of 1..60 cycles.
  - 1500 frames of 1..40 messages are exact with 0 aborts. The lowest gate level before a running
    frame's last beat is in: with PRE = 2, 4 beats (same clock, +-200 ppm) and 3 (gated); with PRE = 0,
    2 (gated).
  - A writer stall mid-frame gives one bad frame and one abort. A core reset mid-frame gives a bad frame.
  - Mutants that FAIL it: no prefill (gated mode: 142 of 400 frames aborted), no abort, rest of an
    aborted frame not dropped, and tuser not passed.

**Lane RX crossing (ku5p-rxcdc, VERSION 0x00100010, on top of ku5p-fcsrel's 0x0010000F; 0x00100011: RD_REG = 1, +6.4 ns; 0x00100012: RD_REG = 0, lane reset synchronized, RXCDC DATA gate).** Since 0x00100012 the lane reset (asserted asynchronously by qsfp10g's rst_sync) passes a 2-flop synchronizer in wr_clk before it can block writes: combinationally it reached the reset-less pointers' next state, and an edge inside their setup window could corrupt wp / wpg for good (review-am B1; RTL sim cannot show the setup-window effect, so there is no mutant for it; tb_rr / tb_rrraw / tb_rxrst cover the 2 extra cycles). The LUTRAM data is checked after route by build.tcl's RXCDC DATA gate (every path from the LUTRAM cells per lane, -nworst 4: data path delay below one core period, else GATE FAIL), not by a constraint: a set_max_delay is overridden by the async clock groups, and a data-vs-pointer bus skew over ~1400 endpoints per lane stalled route_design. `rtl/ex_rxcdc.v`: the xpm_fifo_async (FWFT, CDC_SYNC_STAGES 2,
7.6 core cycles from a beat's lane write to s_valid) is now a 64-entry LUTRAM FIFO with Gray pointers through 2-flop
synchronizers each way and an asynchronous read: 2..3 core cycles. Still a real async FIFO (the lane RX clock is
recovered from the link partner, the core clock runs on the system oscillator). It has no reset: the pointers only
move forward, and a lane reset only blocks writes through the unchanged whole-frame gate (a frame that starts while
the lane is in reset or the FIFO is full is not written at all; one that meets it midway is cut, and ex_rx rolls it
back at the next s_first). A flush-on-reset handshake was tried and dropped: its mutants (no flush, writes before
the flush ends) both pass tb_rr / tb_rrfull, so it guarded nothing. Constraints: `rxcdc_cdc.tcl` (set_bus_skew on
both pointer crossings per lane, 4 in all, via eth_cdc.tcl's ethcdc_skew); the LUTRAM data is unconstrained like
every axis_async_fifo RAM here (read at least 2 core cycles after its write pointer left the lane side).
- tb_ex stages: ex_rx first beat 73.1 -> 41.1 ns; client 'O' -> 'A' /S/ 281.6 -> 249.6 ns. tb_p90 order -> first
  response 288.0 -> 256.0 ns, 'A' aux 39 -> 34 cycles.
- tb_rxrst, tb_rr (3000 resets: double pulses, lane clock stopped in reset), tb_rrfull (core clock stalls): PASS,
  0 headless / glued. Mutants that FAIL tb_rrfull: `MUT_RXQ_NOFULL` (a full FIFO does not block) and
  `MUT_RXQ_NOGATE` (per-beat block, no whole-frame decision). Without xpm's wr_rst_busy window a reset alone no
  longer needs the frame gate (the lane reset blocks the same cycle), so only the full case exercises it.

**TX trims (ku5p-txtrim, VERSION 0x0010000D).** Items 1-3 of rtl-hls's input / output path design
(`~/work/e2e_results/hls_profile_0948/KU5P_INPUT_PATH_DESIGN.md` on the VM), one image:
- **Gate prefill PRE 2 -> 0** (`ex_txgate.v`, the `len >> 8` term kept). A frame starts once 2 + (length >> 8) beats
  are in, but never before beat 2 (the length) is: 3 beats for an order-size frame (was 4), -1 lane cycle.
  tb_cttx0..5 phase 1 (1500 frames each, 0 aborts): lowest level before a running frame's last beat 3 / 2 / 3 / 2 /
  2 / 2 beats (modes 0..5; with PRE 2: 4 / 4 / 4 / 3 / 3 / 3). A mutant without the len term does not fail
  tb_cttx1 / 3 (level still 2): the term is kept for the analysis' sake, not because a bench needs it.
  **Since 0x0010000E the term is gone** (review-am: the gated lane's lead is bounded per 33-edge burst, not
  cumulative; +-200 ppm drifts 0.03 beat over 1338 B). Every frame not yet complete starts at 3 beats (the
  `cnt >= 3` floor, which reads the length for the over-2 KB guard). tb_cttx0..5: lowest levels unchanged
  (3 / 2 / 3 / 2 / 2 / 2, `MUT_LEN_TERM` restores the term and gives the same), 0 aborts. Start wait of frames of
  256 B or more (multi-message OE, MD bursts; tb_cttx phase 1, lane cycles with the frame at the head, not
  started): mean 3.3-3.4 -> 1.9, max 6-7 -> 2-3, i.e. -1.5 cycles (-9 ns) mean and up to -4 cycles (-26 ns).
  Counted from the frame's first beat entering the gate instead (independent of when it reaches the head):
  >= 256 B mean 4.66-4.76 -> 3.01-3.07, max 8 -> 5; < 256 B mean 3.21-3.29 -> 3.01-3.11, max 7 -> 5 (a short frame
  behind a long one waits less too). The head-based count shows short frames 0.2 cycles slower only because they
  reach the head earlier.
- **Merge FIFO bypass** (`ex_merge.v`, `BYPASS` = 1). An entry written while the input FIFO is empty, with no
  write in flight (`fwe`) and the output register free or being taken, goes straight into the output register:
  no fmem write and registered read, -2 core cycles per OE / CTRL input. Nothing can be ahead of it, so the
  order is unchanged. tb_mergeq: the five pairs against ex_merge_base still match, plus a bypass pair (BYPASS 0
  vs 1 on the same stream, lanes offered on a random half of the cycles, the engine ready on a random 3 in 4: the
  FIFO fills to 7 and drains, 1883 of 3068 words bypassed) that must match word for word with the RX cycle.
  Mutants that FAIL it: bypass past a queued entry (`MUT_BYP_NONEMPTY`), past a write in flight (`MUT_BYP_FWE`),
  bypass without the RX cycle (`MUT_BYP_TS`, also fails every other pair).
- **No MAC TX FIFO** (`link_port.v`, eth_mac_10g_fifo `TX_FIFO_BYPASS` = 1, a local change). It was an async FIFO
  with tx_clk on both sides (pointer sync for nothing, not a frame FIFO since 0x00100008, so it never absorbed a
  gap either). Both sources (the gate, the responder's RX frame FIFO) already stream a frame without gaps; the
  MAC's tready stalls them directly. -5 lane cycles per frame, responder replies included. tb_cttx phase 4
  (responder mix) and phase 6 (lane TX resets) unchanged: all replies exact, no aborts.
- **Measured.** tb_p90 trader order -> first response 339.2 -> 288.0 ns (-51.2: gate -6.4, merge -12.8, MAC TX
  FIFO -32.0, each alone), 'A' aux 41 -> 39 cycles, 'E' 71 -> 69. tb_ex client 'O' -> 'A' /S/ 332.8 -> 281.6 ns.
  The double sweep at R = 256 ns now shows A1 45 (was 41): the MD datagram reaches the trader earlier, so its
  order (sent R after the MD /S/) meets the client's second 'O' still in the engine; at R >= 512 A1 is 39.

The core clock (system oscillator since 0x00100009 on main) and the lane TX clocks (QSFP oscillator) are about
1.5 ppm apart on the card, far inside the +-200 ppm tb_cttx covers. So a cut-through TX FIFO,
with no frame store, could save most of the frame time there, but only if ex_tx is shown to write
frames without gaps. Outputs caused by a CTRL input (CLEAR's 'C' 'K') have aux 0.

**Simulation** (`sim/run_sim.sh [tb_name]`, one TB per call or all without an argument, Docker, see its
header; needs the packaged HLS IP for tb_ex and tb_model):
- `tb_txorder`: ex_tx alone with random OE / MD word streams under the tap's boundary rules (snapshot
  flips included), random lane TX backpressure and two MD destinations; checks from the output header
  records that every lane's MD datagrams go out in MD seq order (snapshots carrying the next number)
  and every session's OE datagrams in session seq order. A directed phase first pins R3's pattern:
  after a snapshot, a count-2 E + Q waits; one OE frame arrives in the cycle the snapshot buffer is
  released and a count-1 X refills it 0..80 cycles later (the pre-fix ex_tx sends X first for some
  delays: 8 errors, e.g. seq 45 count 1 before seq 43 count 2 on both lanes). PASS (5 seeds, ~1600 MD and ~10700 OE frames
  each). The pre-fix ex_tx (o_old / m_old a cycle late) FAILs every seed with MD reorders like R3's
  e8c3925 capture (seq 257 sent before 253 on both lanes).
- `tb_logdma`: ex_log + ex_logdma against an RQ sink and a host model (3 scrambled 4 KB blocks, one
  above 4 GB), MPS 256 and 128: every TLP's address, size, MPS boundary and no-overwrite against TAIL,
  head writebacks (= data bytes sent before them), ring records byte-identical to what was pushed with
  log_seq gaps = LOG_DROPS, many ring passes with random RQ backpressure, a stalled host (ring full,
  STATUS[3], STALLS, FIFO drops), LOG_DATA 0 while EN and while BUSY after EN = 0, EN toggled every 80
  cycles under traffic (no loss, no duplicate), EN = 0 drain / final head / HEAD register, PIO continuing
  at the next log_seq, two back-to-back LOG_CLEARs in PIO and in DMA mode (the second marker is dropped,
  never read or sent). Since the PR #68 review it also has the reviewer's cases R1-R10: every register's
  read-back, clamps and read-only behaviour; a dead host (stop on a full ring, RESET refused while BUSY,
  ABORT with EN = 0); a session with no TAIL write after RESET; bus master off, dropped and restored
  mid-run; keep-alive off, restarted by EN, idle with EN = 0; head across 2^32 and the HEAD_LO / HI latch;
  64 x 4 KB blocks; 64 x 1 GB (flow control on 1 GB); 8 link resets during a data TLP, each next session
  byte-identical; LOG_CLEAR with a 400-record FIFO backlog; per TLP the STAT_THR bound and per session
  RECORDS / TLPS against the sink. PASS. Mutants that each FAIL it (checked on this RTL, 2026-12-01): no
  flow control, no MPS boundary, no block wrap, PIO not gated, PIO gated by EN only, stray marker not
  dropped, DMA port open during a LOG_CLEAR drain (R10: the session never drains), RESET accepted while
  BUSY, records taken / TLPs started with bus master off, no threshold writeback, HEAD_HI read live, wrong
  RECORDS, no 1 GB flow-control clamp, keep-alive counting with EN = 0, BLKCFG not clamped, TIMEOUT 0
  stored, STATUS[0] = EN and bus master, payload word index not cleared by a link reset (R9), TAIL kept
  over RESET, STATUS[3] only while EN, STAT_LO bits [2:0] kept.
  Abort cases: ABORT (with EN in the same write) while a data TLP is on the stream (that TLP completes,
  nothing after it, HEAD = bytes sent, ABORT_RECS > 0, EN locked, the next PIO record's seq gap = the
  discarded count), RESET then restart, keep-alive kept up by TAIL writes for 3 ms at KA_MS 1, then
  expiring 1.0..1.1 ms after the last TAIL write (KA_EXPIRED), restart and full drain: seq gaps = the
  discarded records, records + discarded + drops = pushed. Mutants (TLPs not stopped by an abort, no
  keep-alive, EN not locked, buffer not discarded) each FAIL.
- `tb_cut`: cut-through RX (verif A1/A2/A8 shapes and A3 gaps, unit level): a bad FCS on count 1 and
  count 40, frames cut with no last beat (after the UDP header, inside message 0, 1, count-1) and
  abandoned by the next frame's first beat, a good frame right after an abandoned one, /E/ mid-frame,
  a short datagram (E_LENGTH, one record), count-40 datagrams on both lanes with random 1-cycle valid
  gaps, and a frame left hanging. Only the good datagrams' messages reach the merge, with no extra
  session or record, and the buffers end empty. Since the 8b2a687 review, it also covers:
  - a 1-beat bad frame right after a datagram;
  - a bad frame to port 9000 that ends on beat 4 (the header-slot beat);
  - an ex_rx with a reader that never pops, whose last message is refused on the frame's last beat
    (E_FIFO_FULL, nothing committed).
  PASS. Mutants that FAIL it: no rollback on abandon, s_first ignored, and each of the three review
  fixes reverted. The reviewer's ex_rx bench (the new ex_rx on the full stream against the base one
  on the stream without bad frames, cycle for cycle, 6 seeds x 4000 frames, and a slow-reader mode)
  also passes.
- `tb_mergeq`: verif A6. The 1-cycle ex_merge against the c29443f one (`sim/ex_merge_base.v`), in 5
  pairs on one random stream (18 peers for 16 sessions, count 0..40, CTRL with 3 CLEARs). The engine is
  always ready in one pair and stops for good after 300 / 377 / 451 / 523 words in the others. Every
  engine word, header entry and record, and the session count, are identical. The new merge finishes
  the stream in 50.6 us, against 99.0 us. PASS. Mutants that FAIL it: room check without the in-flight
  write, round robin inverted, room check off by one, and the header-FIFO full check without its
  in-flight write (FAILs the directed case: 70 count-0 headers with nothing popped must hold at 64).
- `tb_front`: ex_rx x2 + ex_merge with frames at the MAC tap: every drop code (0x0110..0x0116) and its
  record, sessions (heartbeat creation, reuse, the 17th key), the whole-datagram FIFO-full drop, CTRL, the
  CLEAR hold and the renumbering at the epoch beat, the RX timestamp. PASS.
- `tb_pcie`, `tb_reboot`: gate 2 of architecture.md: ku5p_pcie's tb.v against this BAR0 decode (spi_regs
  ORed with ex_regs and ex_logdma; all ku5p_pcie checks plus VERSION, FEAT, REBOOT signature, MAGIC, a
  reserved offset, LDMA_ID, an LDMA register write / read back)
  and ku5p_pcie's tb_reboot on this fpga_reboot.v. PASS.
- `tb_ex`: ex_core with the HLS match_engine RTL, the MMCM, and a real link_port MAC per lane against a
  verilog-ethernet peer MAC: an order and a crossing IOC (every OE response frame and both MD copies byte
  for byte), counters, CLEAR, a bad-version drop, snapshots, the log over BAR0 (contiguous seq, order),
  0xDEADBEEF with the core clock stopped. PASS (2.5 ms simulated).
- `tb_model`: a random scenario (`sim/model_gen.cpp`, SEED/N, default 1/300: three sessions on lanes 1
  and 2, orders, IOCs, cancels incl. other users' refs, rejects, band and halt writes) through the C++
  golden model and through ex_core; every OE response per destination port and symbol (in order per
  port and symbol: cross-symbol interleave is allowed, protocol.md) and every sequenced MD message compared
  (ts masked), datagram seqs contiguous. XDEFS mutants: `-d MUT_SWAP_SAME` (two same-symbol responses to one
  port swapped) FAILs; `-d MUT_SWAP_CROSS` (different symbols) PASSes, and FAILs with `-d CMP_PORT_ONLY` (the old
  per-port compare). `-d MD_PER_SYM`: MD compared per symbol in order (N > 1 match engines interleave events across
  symbols; datagram seq contiguity still checked); `-d MD_PER_SYM -d MUT_MD_SWAP_SAME` (two same-symbol MD messages
  swapped) FAILs. PASS: 292 OE inputs + 8 register writes,
  604 OE responses and 415 MD messages equal to the model. It found an ex_tx bug (both MD buffers full:
  the second destination's copy taken from the newer buffer, losing and duplicating datagrams), fixed.

**Load** (volatile, JTAG, flash untouched; tell R3 / lab first): `./load_jtag.sh [build dir]` from the build
VM (PCI remove on oldgamer, `program.tcl` through oldgamer's hw_server picking the KU5P cable by
KU5P_JTAG_SERIAL = 13620207920da2 with an xcku5p check, rescan). The image is **standalone**: no
MultiBoot settings (TIMER 0 = no configuration watchdog, no CONFIGFALLBACK / NEXT_CONFIG, WBSTAR 0;
checked in the decoded bitstream), and REBOOT (fpga_reboot from ku5p_10g v3, WBSTAR 0) reloads whatever
image is in the flash at 0. MultiBoot is shelved (ku5p_10g README); the size check below only reports the
image size against the v2 update slot in case it comes back.

**Build**: `./timed_build.sh ku5p_exchange 2024.2 0 gen_ip build` from the repo root, after packaging the
HLS core (`cd hls/match_engine && NODE=0 ./run.sh csynth && NODE=0 ./run.sh package`). build.tcl reads the
packaged IP (ip_repo_paths, `match_engine_0`) and reports build/top.bin's size against the MultiBoot
update slot (v2 layout, golden = ku5p_pcie: 0x500000-0xFFFFFF, 11534336 bytes): `SIZE WARNING` if it is
larger, but the build does not fail (a warning only since #59). The warning is expected while MultiBoot is shelved: the
image is a single one at 0 in the 16 MB flash (a96edbb, 0x0010000A: 11564092 bytes, 29756 over the slot). The build does fail, with no bitstream (the previous
build's top.bit/ltx/bin are deleted at its start), when bus skew or any timing constraint fails: setup, hold,
recovery/removal or pulse width. `ALLOW_TIMING_FAIL=1` (exactly `1`, bring-up only) writes it anyway and says so
on a WARNING line and on `BUILD DONE ... TIMING FAILED (overridden)`. The first full build
(pre-fix, 2026-11-30) was 10094904 B: 66.2k LUT (30.5 %), 106k FF (24.5 %), 110 BRAM, 24 URAM, WNS +0.168 ns;
it did not fit the v1 slot (9961472 B), which is why the golden moved to ku5p_pcie. Besides eth_cdc.tcl, build.tcl sources `rate_cdc.tcl` (byte-identical
to ku5p_10g's): set_bus_skew (4 ns) on qsfp10g's 25 rate_meter Gray counters; dry run on the dbc0733
routed checkpoint: 25 constraints, all MET (bus skew 67 MET in total).

## Build results

**b226b23** (2026-11-30, Vivado 2024.2 (v2024.2.2), `timed_build.sh`, 59 min):

| Item | Result |
| --- | --- |
| Timing | WNS +0.220 ns, WHS +0.011 ns, all constraints met |
| Bus skew | 42 constraints MET, 0 violated |
| eth_cdc | 12 axis_async_fifo + 4 same-clock (16 by cell type), 16 bus-skew constraints |
| top.bin | 10,679,504 B (fits the 11,534,336 B v2 update slot) |
| top.bit sha256 | `b98665f55db5248a3d5f85ec7cd2771a5ff918eeee8248487da8a6f3b3174018` |
