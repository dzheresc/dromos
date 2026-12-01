# Hardware latency A/B plan (10G latency branches)

Run this once oldgamer is back. Every image is loaded over JTAG only; neither flash is touched. Each run reloads
both cards, as `e2e_final.sh` already does.

## Images

| id | KU5P (exchange) | K7 (trader) |
|---|---|---|
| A | ku5p_builds/ku5pex-8fe46a0 (sha 7787bd0a), main | k7_builds/k7trader-8b68e01 (sha 1047cda8), main |
| X | tx-ex-cutthrough | A |
| S | A | tx-k7-specfcs |
| GX | tx-ex-gtlat | A |
| GK | A | tx-k7-gtlat |
| C | cutthrough + gtlat combined | specfcs + gtlat combined |

- **Build and hand-off:** build each image with `timed_build.sh`. Copy it to `~/work/ku5p_builds/ku5pex-<commit>/`
  or `~/work/k7_builds/k7trader-<commit>/` with its sha256, and never hand over a live build dir.
- **One change per run:** X, S, GX and GK each change one card, so every run isolates one change.
- **GT interop:** GX and GK also test GT interop against an unchanged partner.

## Run recipe

Use `~/work/e2e_results/e2e_final.sh NAME RATE DUR MAXPOS` with `KUDIR/KUSHA/K7DIR/K7SHA` set and `VMCHECK=1`.
It runs on the VM, with the drains started before the trctl writes. Results go to
`~/work/e2e_results/lat_<id>_<n>_<HHMMSS>`.

- **Normal run:** 20k msg/s for 60 s, max_pos 1000000. That gives about 72k orders and 1.3M exchange OE
  responses per run, taking the final soak's 720k orders / 12.6M responses in 600 s as the rate.
- **Interleave the images:** `A X S GX GK C A X S GX GK C A X S GX GK C A`, 19 runs of about 3 min each. Interleaving
  cancels drift (temperature, zlab load, link retrain); never run all of one image back to back. The K7 is
  reloaded every run (K7KEEP unset): carry-over positions and OE seq break simcheck.
- **Tails:** one 600 s soak at 20k for C and one for A, for p99.9.
- **Determinism (GX, GK, C):** C6 in the adversarial list. Run 20 GT resets / lane bounces within one run (zlab
  `ip link set ens6/ens6d1 down; sleep 0.2; up` and the rx_lock_wd manual trigger), then 5 reloads. Report the
  per-episode p50 of the loop metrics below: a latency that jumps by whole cycles between lock events shows up as
  separate modes.

Before and after every run, record:
- **KU5P:** `exlog --stats`: LANE_FCS / LANE_DROP per lane, RX watchdog episodes / retries, the gearbox data-valid
  counter (qsfp10g e_dv), LOG_DROPS.
- **K7:** `trctl show` (T2T_MIN / MAX / COUNT / SUM, the 32-bin T2T_HIST at 0xF00), RX_DROPS, `k7rxwd.py show`,
  LOG_DROPS.
- **zlab:** `ethtool -S` rx_crc / rx_errors on ens6 / ens6d1.

Any FCS error, drop, watchdog episode or log loss that A doesn't have is a finding in its own right, even when the
latency improves.

## What gives per-stage latency

| metric | from | clock | what it covers | branches it shows |
|---|---|---|---|---|
| t2t | trader OE-out record `aux` (simcheck "tick-to-trade"; T2T_HIST) | K7 counted cycles × 6.4 ns | MD frame first beat after the RX CDC → order first beat to the MAC | specfcs |
| order → first response | trader OE-out header → first OE-in with its token (simcheck) | K7 | K7 MAC/PHY TX, wire, KU5P PHY/MAC RX, exchange, KU5P TX, wire, K7 RX up to its OE-in record | cutthrough, both gtlat |
| exchange aux per response type | exchange 0x05/2 records `aux` (A / E / C / J by the 0x02 copy) | KU5P core cycles × 6.4 ns | MAC RX first beat → TX FIFO first beat | cutthrough |
| OE in → first response | exchange 0x05/1 → 0x05/2 per peer (simcheck) | KU5P | as above, but from the input header record's stamp. Cut-through may stamp that record earlier: use `aux`, not this, to compare X with A | (cutthrough, read with care) |
| loop MD → order | exchange MD 0x05/2 (seq S) → trader MD 0x05/1 (seq S) → 0x10 / OE-out token → exchange OE-in 'O' with that token | KU5P only (both ends of the loop are exchange records) | KU5P TX PHY, wire, K7 RX PHY/MAC/CDC, t2t, K7 TX, wire, KU5P RX PHY up to the OE-in stamp | all four, and the only one-clock end-to-end number. Not in simcheck yet: verif adds it on request |

- **Stratification:**
  - Split t2t and the loop metric by the MD datagram's message count and the trigger's position in it (the
    trader's MD-in records and the 0x10 record's dgram id give both). Speculation helps late positions in long
    datagrams most.
  - Split the exchange metrics by response type and input lane: lane 1 is the K7 at 9200, lane 2 the zlab clients.
- **oec latencies** (zlab, Linux socket path) are too noisy for these differences: use them only as a sanity check.

## Samples needed

- **Resolution:** the counters are quantized to 6.4 ns cycles. The smallest change worth detecting is 1 cycle;
  the expected gains are larger.
  - Cut-through: about one OE frame time, ~70-100 ns per input.
  - Speculation: up to the datagram tail after the trigger, 0-80 ns, plus the FCS check.
  - Buffer bypass and sync gearbox: tens of ns per direction.
- **p50:** main's hardware t2t spread is 230/243/333/346/352 ns (min/p50/p90/p99/max), so σ ≈ 40 ns.
  - The standard error of the median is about 1.25 σ / √n. n ≥ 2000 per stratum puts it near 1 ns, well under one
    cycle.
  - One 60 s run gives far more than that for the main strata.
- **p99:** ≥ 100 samples beyond it, so n ≥ 10k per stratum. Pool the 3 runs per image (about 216k orders, 4M
  exchange responses).
- **p99.9:** only the 600 s soaks have enough (720k orders).
- **Decision rule:** call a change real only when:
  - all 3 B runs differ from all 3 interleaved A runs in the same direction;
  - and the pooled bootstrap 95% CI of the p50 (and p99) difference excludes 0.

  Also compare the whole histograms (T2T_HIST, and per-cycle counts of `aux`). A shift of one mode is more
  telling than a percentile.

## Load order and procedure

1. Check that oldgamer, zlab and the JTAG cables are up. KU5P JTAG serial `13620207920da2`, K7 `20250619a4f901`.
2. A smoke run (A, 500 msg/s, 60 s) checks that the recipe still passes.
3. The interleaved series above, one image pair per run. `e2e_final.sh` reloads KU5P (`load_jtag.sh`) and then the
   K7 (PCI remove, `program.tcl`, rescan) every run. Never leave B images loaded between sessions.
4. The 600 s soaks: A, then C.
5. Determinism episodes for GX, GK and C.
6. Reload A on both cards at the end, the state R3 expects.

simcheck (VM checker, main) must PASS every run: the latency numbers of a run that fails an invariant don't
count.
