# The FPGA exchange: a guide for newcomers

A small stock exchange and an automated trader, each running in hardware on its own FPGA card, talking over 10 Gb
Ethernet. A Linux client provides the other market participants. Every message is logged, and a checker proves
afterwards that nothing went wrong.

State of 2026-12-03: both cards boot these images from flash (KU5P ku5p_exchange a96edbb, VERSION 0x0010000A, with
low-latency GT lanes 1/2, cut-through RX, OE datagram close on idle and cut-through TX, since 2026-12-03 09:3x UTC; K7 k7_trader 80a56fc,
VERSION 0x00110002, with FCS speculation, since 2026-12-02).

| | |
|---|---|
| Trader tick-to-trade | 205 ns median, 256 ns p99 (with FCS speculation; 243 / 346 ns before) |
| Exchange, order in → first response out | 236 ns median |
| Client order flow in the 10-minute soak | 20k msg/s |
| Log records in that soak (both cards) | 138 M, 0 lost; simcheck 0 violations |

## What it does, in plain words

- **Exchange:** it keeps an **order book** for each of 4 symbols (0-3): the list of everyone's resting buy and sell
  offers. When a new order meets an opposite one at a matching price, the exchange **matches** them (a **fill**) and
  reports it to both sides.
- **Market data:** the exchange also publishes a public feed of every change to the books. The most useful message in
  it is the **top of book** (`Q`): the best bid and best ask.
- **Trader:** it listens to that feed. It has a configured opinion of what each symbol is worth, its **fair value**
  (`fv`). When someone offers to sell below `fv − edge`, it buys at once with an immediate-or-cancel order; the same
  holds in reverse. It never holds more than `max_pos`.
- **Client** (`oec` on zlab): it plays the rest of the market. It keeps a ladder of buy and sell orders around a
  slowly drifting price, so the trader has something to trade against.

## Life of one trade

Median values, measured on hardware in the final 10-minute soak.

| Who | What happens | Time |
|---|---|---|
| Client (zlab) | sends a sell order to the exchange, UDP 9000 | — |
| Exchange (KU5P) | books it, accepts it, publishes the new top of book | 236 ns |
| Trader (K7) | sees the ask below `fv − edge`, sends an IOC buy | 243 ns |
| Exchange | matches it, sends fills (`E`) to both sides; the trader's first response is back | 1.17 µs round trip |
| Client | receives its responses through the Linux network stack | 10.1 µs |
| Both cards | log every message in and out over PCIe DMA to oldgamer | all of it |

The client's 10 µs is almost all the host's receive path, not the FPGA.

## Components

| Folder | Runs on | What it is | Key pieces |
|---|---|---|---|
| `ku5p_exchange` | KU5P card in oldgamer | exchange: order entry, 4 books, matching, market data, event log | HLS `match_engine`, UDP front/back ends, log DMA; `exsim` (software exchange); `exlog`, `exctl` |
| `k7_trader` | K7 card in oldgamer | fair-value arbitrage trader (IOC only) | HLS `strategy` core, kill switch, rate limit, tick-to-trade counters, log DMA; `trsim`; `trlog`, `trctl` |
| `order_client` | zlab | `oec`, the other participants | `buy`/`sell`/`cancel`, `flow` (liquidity), `md` (market-data listener with an L3 book check), `log-dump` |
| `trading_sim` | VM or zlab | the whole system in software, plus the referee | `run.sh`, `suite.sh` (9 scenarios); `simcheck`: 22 rules over all logs |

- The protocol header `trading_proto.h` is byte-identical in three folders.
- Specs live in `ku5p_exchange/doc/`: `protocol.md`, `architecture.md` and `logdma.md`.
- The detailed bench runbook is `order_client/BENCH.md`.

## Network topology

```
 zlab                              oldgamer (PCIe host)
 oec flow / md / buy / sell        +--------------------+   PCIe Gen3 x8   +---------------------+
 ens6   10.30.0.2 <=== 10G ======> | KU5P exchange      | <--------------> | Linux host          |
                     orders +      | lane 2 10.30.0.1   |  regs + log DMA  | exlog exctl         |
                     MD copy       | lane 1 10.20.0.2   |                  | trlog trctl         |
                                   +---------||---------+                  | fpgaflash           |
                                 MD -> trader||orders <-> exchange         | hw_server :3121     |
                                   +---------||---------+   PCIe Gen2 x4   | (JTAG, both cards)  |
                                   | K7 trader          | <--------------> |                     |
 ens6d1 10.10.0.2 - - - - - - - -  | SFP A 10.20.0.1    |  regs + log DMA  +---------------------+
                (responder only)   | SFP B 10.10.0.1    |
                                   +--------------------+
 Build VM 192.168.0.30 --- 1G LAN, ssh --- oldgamer 192.168.0.215, zlab
```

| Link | Addresses | Carries |
|---|---|---|
| KU5P lane 2 ↔ zlab `ens6` | 10.30.0.1 ↔ 10.30.0.2 | client orders and responses; a market-data copy |
| KU5P lane 1 ↔ K7 SFP A | 10.20.0.2 ↔ 10.20.0.1 | market data to the trader; trader orders and responses |
| K7 SFP B ↔ zlab `ens6d1` | 10.10.0.1 ↔ 10.10.0.2 | ping/ARP responder only, not used for trading |
| KU5P lanes 0, 3 | — | LAN switch and the Proxmox host, not used |
| 1G LAN | VM 192.168.0.30, oldgamer 192.168.0.215 | ssh, builds, JTAG server (:3121) |

## Logical topology

| Flow | Port | Direction |
|---|---|---|
| Order entry (OE) | UDP 9000 | client/trader → exchange; responses go back to the sender's source port |
| Market data (MD) | UDP 9100 | exchange → K7 and zlab, the same sequence numbers on both copies, a snapshot every 1 ms |
| Trader source | UDP 9200 | the trader's orders, user id 100 |
| Client source | 9000 + user | 9001 manual orders, 9002 `oec flow` |
| Control and logs | PCIe BAR0 | registers (`exctl`/`trctl`); log DMA into a hugepage ring (`exlog`/`trlog`) |

A datagram is a 16-byte header plus up to 40 messages of 32 bytes, so it always fits a 1500-byte frame. Prices are
integer ticks. The default band is 10000-14095, so `101.00` is tick 10100.

## Before you touch anything

**Learn in software first.** These run on the VM and touch no hardware:

    cd ~/work/dromos
    trading_sim/run.sh          # default 10 s scenario, in Docker, pinned; exit 0 = every rule held
    trading_sim/suite.sh        # all 9 acceptance scenarios, PASS/FAIL table

**House rules for the lab:**
- The K7 card is shared with another session (R3). Tell R3 before you reload or reboot it.
- Only one log drainer may run per card; a lock file enforces this.
- Stop processes by their exact PID from the PID file. Never use `pkill` or `killall`.
- `exctl clear` wipes *every* session's orders on the exchange, so warn others first.
- Nothing builds on oldgamer. Builds run on the VM; zlab takes C++ and one FPGA build at a time.

## User guide: your first live session

You work from the VM, with one shell on oldgamer (the cards) and one or two on zlab (the client).
`ssh oldgamer` and `ssh zlab` are set up, and sudo on oldgamer needs no password. Pick a session name once and use
it in every shell:

    export S=2026-12-01-1400            # same value in every shell
    R=tsim_runs/$S                       # each host keeps its files in ~/$R

1. **Check that both cards run the right design** (oldgamer).

       sudo ~/hwtools/bin/exctl show    # bands 10000.., no halts, MD lanes 1+2 on, SNAP_MS 1
       sudo ~/hwtools/bin/trctl show    # VERSION 0x0011xxxx, KILL off, USER 100, all symbols disabled

   Each tool refuses a card that isn't its own design. If the reads return all-ones, the card was just rebooted
   from flash and its PCIe memory decode is off. Fix it with `sudo setpci -s 01:00.0 COMMAND=0002:0002` (KU5P) or
   `02:00.0` (K7).

2. **Check the network path** (zlab).

       ip -br addr show ens6            # UP, 10.30.0.2/24
       ping -c 3 10.30.0.1              # the exchange answers ping on every lane

3. **Start recording the logs** (oldgamer). Do this before any trading, so the log is complete.

       mkdir -p ~/$R && cd ~/$R
       sudo ~/hwtools/bin/exlog --stats > stats-before.txt
       sudo nohup ~/hwtools/bin/exlog -o ex.log --follow > exlog.out 2>&1 < /dev/null & echo $! > exlog.pid
       sudo nohup ~/hwtools/bin/trlog -o tr.log --follow > trlog.out 2>&1 < /dev/null & echo $! > trlog.pid

4. **Watch the market data** (zlab, window 1). Start it before any order, or its book check stays off.

       mkdir -p ~/$R && cd ~/$R
       OEC=~/oec/bin-perf/oec; export OEC_HOST=10.30.0.1
       $OEC --log md.log md --top --check

   Expect four empty books and a heartbeat count rising every millisecond.

5. **Send a few orders by hand** (zlab, window 2).

       cd ~/$R; OEC=~/oec/bin-perf/oec; export OEC_HOST=10.30.0.1
       $OEC --log cl.log cancel 0 1              # harmless round trip: J (unknown ref)
       $OEC --log cl.log buy 0 1@101.00          # A accepted; window 1 shows bid 1@10100
       $OEC --log cl.log sell 0 1@101.00 --ioc   # E fill; the bid disappears
       $OEC --log cl.log buy 0 1@5               # J reason P: outside the price band

6. **Turn on the liquidity** (zlab, window 2). This keeps a 5-level ladder on both sides around a mid near 12048,
   and cleans up at the end.

       $OEC --log flow.log flow --syms 0 --rate 50 --duration 300 --seed 1

7. **Arm the trader** (oldgamer). The kill switch goes on first and comes off last.

       T="sudo $HOME/hwtools/bin/trctl"
       $T kill on                                   # nothing can leave while you configure
       $T set 0 fv=12060 edge=2 clip=5 max_pos=50   # buy asks <= 12058, 5 lots at a time, 50 at most
       $T rate 2                                    # at most 2 orders per ms
       $T ack-timeout 1000                          # us without an answer disables the symbol
       $T enable 0 on
       $T kill off                                  # live

   Every write is read back. On a `FAIL`, stop and leave the kill switch on.

8. **Watch it trade** (oldgamer).

       sudo ~/hwtools/bin/trlog --stats   # orders, fills, position, realised edge, t2t histogram

   The position climbs 5 lots per fill and stops at exactly 50. Healthy counters: `SEQ_GAPS`, `RX_DROPS` and
   `WR_LOST` all at 0.

9. **Stop in the right order.**

       $T kill on; $T enable 0 off                          # oldgamer: trader safe
       # zlab: let flow finish (it cancels its orders), then Ctrl-C the md window
       sudo ~/hwtools/bin/exlog --stats > stats-after.txt     # oldgamer
       sudo kill -INT $(cat exlog.pid); sudo kill -INT $(cat trlog.pid)

   Each drainer prints its record count and any gaps, and exits 1 if anything was lost.

10. **Let the referee check everything.** zlab can't reach oldgamer by name, so copy the card logs over through
    the VM:

        # on the VM (same $S and $R as above)
        D=$(mktemp -d); scp oldgamer:$R/ex.log oldgamer:$R/tr.log $D/ && scp $D/ex.log $D/tr.log zlab:$R/
        # on zlab
        cd ~/$R && ~/r3_k7trader/bin/simcheck2 --t2t-scale k7 --stall-ms 0 \
            ex.log tr.log flow.log md.log > summary.txt; echo rc=$?

    - `rc=0` and `PASS` mean every rule held.
    - `--stall-ms 0` is required whenever a log comes from a card.
    - `k7` converts the trader's clock cycles to ns.

**Emergency stop:**
1. Run `sudo ~/hwtools/bin/trctl kill on`. It exits 0 only once the switch reads back on.
2. If that fails, halt each symbol at the exchange: `sudo ~/hwtools/bin/exctl halt 0 on`.
3. Last resort: `sudo ~/ku5p_pcie/bin/fpgaflash -b k7 reboot` reloads the trader from flash in its reset state.
   Then run the `setpci` line from step 1.

**One trader session per card load.** Positions and sequence state carry over between sessions. For a clean
simcheck, start from a freshly booted trader (the reboot above), and tell R3 first.

## Words you'll meet

| Term | Meaning |
|---|---|
| OE / MD | order entry (private, two-way) and market data (public feed, one-way) |
| DAY / IOC | a DAY order rests in the book; immediate-or-cancel fills what it can at once and cancels the rest |
| Top of book (`Q`) | best bid and best ask of a symbol, with sizes |
| fv, edge, clip, max_pos | fair value, required margin, largest order, largest position allowed |
| Tick-to-trade | market-data packet in at the trader → its order out |
| Epoch / CLEAR | CLEAR wipes all books and starts a new epoch; sequence numbers restart |
| Session | one sender (IP + source port) known to the exchange; it holds 16 |
| BAR0, DMA | the card's register window on PCIe; the card writing its log straight into host memory |
| Flash vs JTAG | flash keeps an image across power cycles; a JTAG load is temporary, for testing |

## Where things are

| What | Where |
|---|---|
| Source and docs | VM `~/work/dromos`, GitHub dzheresc/dromos (copied from dzheresc/HW at 5a8311d; history and the other lab designs stay in HW) |
| Bench runbook | `order_client/BENCH.md` |
| Card tools | oldgamer `~/hwtools/bin`: exlog, exctl, trlog, trctl (c73dd25) |
| Client and checker | zlab `~/oec/bin-perf/oec`, `~/r3_k7trader/bin/simcheck2` |
| Images in flash | oldgamer `~/flash_images/`: ku5pex-a96edbb, k7trader-80a56fc (registry of good images: VM `~/work/GOOD_BITSTREAMS.md`) |
| Previous flash backups | oldgamer `~/flash_backups/` (copy on the VM in `~/work/lab-import/flash_backups/`), with README and restore steps |
| Acceptance results | VM `~/work/e2e_results/final_*` |
