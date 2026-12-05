# Dromos: an FPGA exchange and trader

A small electronic market on two lab FPGA cards:
- an exchange on a Kintex UltraScale+ KU5P card;
- an arbitrage trader on a Kintex-7 325T card;
- a C++ order client on a Linux host.

They talk over 10G UDP using a fixed-format binary protocol (order entry and market data). Both cards log every message and decision to host memory by PCIe DMA. A checker replays the logs against the protocol rules.

On hardware (2026-12-01):
- tick-to-trade 243 ns median, 230-352 ns min-max;
- exchange order in to first response, p50 236 ns;
- a 10-minute soak at 20k msg/s, with 138 M log records and none lost.

New here? Start with **[docs/exchange-guide.md](docs/exchange-guide.md)**. It covers the components, the network and logical topology, the life of a trade, and a first live session step by step.

## Layout

| Folder | What it is |
|---|---|
| `ku5p_exchange/` | KU5P: 4 order books, an HLS matching engine, order entry and market data over 10G, an event log by PCIe DMA. Host tools `exlog`, `exctl`. Spec and architecture in `ku5p_exchange/doc/`. |
| `k7_trader/` | K7: fair-value arbitrage trader with an HLS strategy core, kill switch, rate limit and log DMA. Host tools `trlog`, `trctl`. |
| `order_client/` | `oec`: single orders, liquidity flow, market-data listener, log decode. Bench runbook in `BENCH.md`. |
| `trading_sim/` | The whole system in software (exsim, trsim, oec) and `simcheck`, the log checker for software and card runs. |
| `web_client/` | Order-entry web app (v0.4, planning): gateway + React UI, reached through `ssh -L` on zlab. Plan in `web_client/PLAN.md`. |
| `refdata/` | Reference data: instruments (name, tick, band), the source for the web app's reference-data channel. |
| `tools/fpgaflash/` | Flash tool for both cards over PCIe. |
| `docs/` | Newcomer guide; lab wiring map `10g-lab-map.html` (open it in a browser). |
| `archive/` | The earlier Dromos prototype: C++ reference engine, `book_core` RTL in Verilator, design plan. Kept for reference; to be archived. |

Each project folder is self-contained, and its README gives the build steps and the last result. FPGA builds run through `./timed_build.sh <folder> 2024.2 <numa node> <steps>` from the repo root. The protocol header is `<folder>/include/trading_proto.h`. Its copies in `ku5p_exchange`, `k7_trader` and `order_client` must stay identical.

## Toolchain

- Vivado / Vitis HLS 2024.2 for the FPGA designs. The KU5P part needs the UltraScale+ devices installed.
- C++17 for the host tools in the project folders, linked static so they run on the lab boxes.

## Boards

- **KU5P x8 card**:
  - `xcku5p-ffvb676-1-e`, PCIe Gen3 x8, 16 MB QSPI (MT25QU128), 2 GB DDR4;
  - QSFP28 as 4 x 10GBASE-R through a 40G-to-4x10G breakout.
- **K7 card**:
  - `xc7k325tffg676-2`, PCIe Gen2 x4, 32 MB QSPI (S25FL256S);
  - two SFP+ cages.

Both cards boot the current images from flash, so `fpgaflash ... reboot` returns a fresh exchange or trader.

## Where this came from

The four project folders, the docs and fpgaflash were copied from [dzheresc/HW](https://github.com/dzheresc/HW) at commit 5a8311d (2026-12-01).
- Their git history stays in HW.
- So do the designs they grew from: `ku5p_pcie`, `ku5p_10g`, `k7_link`, `k7_cap` and others. READMEs here name those designs when they explain where a module came from.
- Paths like `~/ku5p_pcie/bin/fpgaflash` or `~/hwtools` are on the lab machines, not in this repo.

The scripts and READMEs use the original lab's hosts and addresses:
- `oldgamer` holds both cards;
- `zlab` is the client host;
- the agentic VM does the builds.

The guide lists them all.
