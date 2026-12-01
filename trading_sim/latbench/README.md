# latbench: sim latency A/B for the 10G latency work

One script prints the same per-path latency table for any dromos worktree, so a branch can be compared with
main without touching its own testbenches:

    numactl --cpunodebind=0 --membind=0 trading_sim/latbench/run_latbench.sh -r <worktree> [-o OUT] [-n NREP] [tr|tr_stub|ex|all]

- **Which RTL is measured:** `-r` names the worktree (default: the one the script is in). The benches always come
  from this folder, so every branch gets the same stimulus.
- **Compiled files:** every `.v` file in `<worktree>/k7_trader/rtl` and `<worktree>/ku5p_exchange/rtl` is
  compiled, so new files on a branch are picked up. Only the bench top is elaborated.
- **HLS cores:** the generated cores are not in git. The script uses `<worktree>`'s own
  `k7_trader/hls/strategy/work/hls/syn/verilog` and `ku5p_exchange/hls/match_engine/work/hls/impl/ip/hdl/verilog`.
  `HLS_TR=DIR` / `HLS_EX=DIR` point at main's copies instead, for a branch that doesn't change the HLS sources.
  To generate them, run `(cd k7_trader/hls/strategy && NODE=0 ./run.sh csynth)` and
  `(cd ku5p_exchange/hls/match_engine && NODE=0 ./run.sh csynth && NODE=0 ./run.sh package)`, about a minute each.
- **Output:** the run writes nothing into the worktree. `OUT/latbench.txt` holds the table, `OUT/<bench>/xsim.out`
  the raw output.
- **Exit code:** 0 only if every bench prints `LATBENCH PASS`.
- **Run times on node 0:** `tr` takes about 2 min at the default NREP 40, `ex` about 4 min at NREP 30.

## What is measured

**Trader (`tb_lat_tr.sv`)** runs trader_port + tr_shell + the HLS strategy core (`tr_stub`: the stub) against a
peer eth_mac_10g, as `k7_trader/sim/tb_trader.sv` does.
- **Stimulus:** NREP MD datagrams per group:
  - `md1_q0`: 1 'Q';
  - `md4_qP`: 4 'Q's on the 4 symbols, where only the 'Q' at position P has edge (P = 0..3).
- **Responses:** each order gets a final 'C', so the next one can fire.
- **Clocking:** the peer TX runs 156 ppm slow, so the RX CDC phase sweeps across the samples.
- **wire:** XGMII /S/ of the MD frame into the trader → XGMII /S/ of the order frame out.
- **t2t:** the OE-out log record's `aux`, the same counted cycles the hardware reports (MD first beat after the CDC
  → order first beat to the MAC; × 6.4 ns).

**Exchange (`tb_lat_ex.sv`)** runs ex_core + the HLS match_engine + link_port MACs, as
`ku5p_exchange/sim/tb_ex.sv` does. NREP rounds of:

| class | input | outputs measured |
|---|---|---|
| rest | client (lane 2) 'O' DAY buy 4 @ 10100 | 'A' to the client; MD 'A'+'Q' on lanes 1 and 2 |
| cross | bot (lane 1) 'O' IOC sell 4 @ 10100 | 'A' and 'E'(R) to the bot; 'E'(A) to the client; MD 'E'+'Q' |
| cancel | client 'O' DAY buy 4 @ 10090 (counted as rest), then 'X' on it | 'C' to the client; MD 'X'+'Q' |

- **Clocking:** lane clocks run +31..+125 ppm slow against the core clock (the benches use 1 fs precision so the
  offsets are real), and the start phase is varied per round.
- **wire:** XGMII /S/ of the input frame into our RX → XGMII /S/ of each output frame from our TX.
- **aux:** per OE output datagram, the `aux` of its log header record (0x05 code 2). That is core cycles from the
  input's MAC RX first beat to the output's TX FIFO first beat. MD has no aux.

Neither bench includes the GT or the PCS: both start at XGMII. GT / gearbox / buffer-bypass changes need a
PCS + GT loopback sim or hardware (`HW_AB.md`).

## Baseline: main c29443f

See `baseline_c29443f.txt` (the table printed by `run_latbench.sh -r <main> all`).
