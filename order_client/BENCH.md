# oec bench prep (phase 5): zlab ↔ KU5P

The first live session runs oec on zlab against `ku5p_exchange` on the KU5P card, over KU5P QSFP lane 2 ↔ zlab ConnectX-3 port A (`ens6`).

Sections 1-5 cover the client side and log capture; sections 6-8 add exchange control, the K7 trader and a first trading session. Loading or flashing the KU5P is a separate step with its own gates (architecture.md "Bench"). **Sections 1-5 change nothing on the FPGAs; sections 6-8 change FPGA state** (exchange and trader registers): see the ⚠ marks.

**Lab state on 2026-12-03 (read this first):**
- Both cards boot the accepted images from flash: ku5p_exchange a96edbb (0x0010000A, low-latency GT lanes 1/2; flashed 2026-12-03 09:3x UTC) and k7_trader 80a56fc
  (0x00110002, FCS speculation; flashed 2026-12-02). The JTAG load in 7.1 is only needed for a different build. `sudo ~/ku5p_pcie/bin/fpgaflash -b k7 reboot`
  gives a freshly reset trader; tell R3 first, as for any load.
- After an `fpgaflash ... reboot`, PCIe memory decode is off and BAR reads return all-ones. Turn it back on with
  `sudo setpci -s 02:00.0 COMMAND=0002:0002` (K7) or `01:00.0` (KU5P). A host reboot needs nothing extra.
- The flashed K7 has the HLS strategy core and #31's kill-release fix, so the kill-off caveat in 7.2 and the stub-core caveat in 8 don't apply.
- On zlab the deployed client is `~/oec/bin-perf/oec` (e08eda9); `~/oec/bin` doesn't exist right now. Either use
  `OEC=~/oec/bin-perf/oec` or deploy to `~/oec/bin` as in section 1. The checker R3 uses is `~/r3_k7trader/bin/simcheck2`
  (built from main c73dd25).

**Session name:** pick it **once**, on the VM, and set the same value in every shell you use, including each zlab/oldgamer login:

    export S=2026-11-30-1400        # the session name; the same in every shell
    R=tsim_runs/$S                  # relative to $HOME on each host (ssh starts in $HOME)

Steps that **change state** on a host or the exchange are marked ⚠. Everything else only reads or writes files in `~/tsim_runs/$S`.

Opening a ssh shell on zlab and on oldgamer, and running the session commands there directly, is the simplest way to work.

| | zlab (client) | KU5P (exchange) |
|---|---|---|
| interface | `ens6`, ConnectX-3 Pro, 10G | QSFP lane 2 (breakout end 3) |
| IPv4 | 10.30.0.2/24 (netplan `63-10g-ku5p.yaml`) | 10.30.0.1, MAC 02:4B:55:00:03:01 |
| ports | OE source 9000 + user (9001 manual, 9002 flow); MD listen 9100 | OE 9000; MD to 10.30.0.2:9100 (reset destination for lane 2) |

## 1. Deploy oec to zlab

oec is one static binary (glibc and libstdc++ linked in). Use one of two ways. Both give the **bit-identical** binary, because the same `hw-cxx:1` image builds it on both hosts: for main 5866cf3, `oec` sha256 starts `257515f5e21632f4`. Both were checked on zlab on 2026-11-29 at that commit: `regress.sh` 18/18 PASS with each binary, the zlab build in `~/build/oec-MAFX`.

**A. Build on the VM, copy the binary** (the default: the binary is the one the tests ran):

    cd ~/work/dromos/order_client
    docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -v $PWD:/w -w /w hw-cxx:1 make
    ssh zlab 'mkdir -p ~/oec/bin'
    scp build/oec build/oec-stub zlab:oec/bin/
    scp -r test zlab:oec/        # regress.sh / e2e-exsim.sh, for a check on zlab

**B. Build on zlab** (allowed for C++ since 2026-11-29). First check that nothing else runs there: `uptime`, `ps`, and no tsim/latency job. Build in a private dir with `nice`, using the same `hw-cxx:1` image (loaded on zlab):

    # from the VM: a clean source tree of the commit you want
    J=$(ssh zlab 'mktemp -d ~/build/oec-XXXX'); echo $J
    git -C ~/work/dromos archive HEAD order_client | ssh zlab "tar -x -C $J"
    ssh zlab "cd $J/order_client && nice -n 10 docker run --rm -u \$(id -u):\$(id -g) -v \$PWD:/w -w /w hw-cxx:1 make"
    ssh zlab "mkdir -p ~/oec/bin && cp $J/order_client/build/oec $J/order_client/build/oec-stub ~/oec/bin/"

**Check on zlab** before the session (about 1 minute, loopback only). Don't run it while another test runs on zlab:

    ssh zlab 'cd ~/oec && nice -n 10 test/regress.sh ~/oec/bin'     # "0 failed"

`~/oec/bin/oec --help` should print the usage. Every run of a session goes into its own directory, `~/tsim_runs/<date>-<time>/`, not into `~/oec`.

## 2. Check ens6 and the path (zlab)

    ip -br addr show ens6                 # UP, 10.30.0.2/24
    ip link show ens6 | grep -o 'mtu [0-9]*'   # mtu 9000
    ethtool ens6 | grep -E 'Speed|Link'   # 10000Mb/s, Link detected: yes
    ip route get 10.30.0.1                # dev ens6 src 10.30.0.2
    ping -c 3 10.30.0.1                   # the KU5P keeps ARP/ping on every lane
    ping -c 3 -M do -s 1472 10.30.0.1     # 1500-byte frames, DF
    sudo ufw status                       # inactive (2026-11-29). If active: ⚠ allowing udp 9100 from 10.30.0.1
                                          # changes the host firewall: ask the user first

- **MTU:** ens6 is at **MTU 9000**, which is fine. The protocol never sends more than 16 + 40 × 32 = 1296 B of UDP payload, so every datagram fits in a 1500-byte frame both ways, and the exchange needs no jumbo support. Don't change the MTU during a session: on the CX3 (mlx4) a change bounces the link and loses about one packet.
- **No ping reply:** check `ip neigh show dev ens6`, which should show 10.30.0.1 → 02:4b:55:00:03:01, and the KU5P lane-2 block lock (`qsfp10g` / `exlog --stats` lane counters on oldgamer) before going further.

## 3. Logs on oldgamer, in parallel (exlog)

On oldgamer, as root (passwordless sudo). The ssh launch must not hold the channel open; see the lab-remote-testing notes: `cd` first, then `nohup` as a command of its own.

    # once per release, on the VM: build the host tools (static) and deploy them to ~/hwtools/bin on oldgamer
    MK='docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -v $PWD/..:/w -w /w/host hw-cxx:1 make'
    cd ~/work/dromos/ku5p_exchange/host && eval $MK && ./deploy.sh -n && ./deploy.sh   # exlog, exctl
    cd ~/work/dromos/k7_trader/host && eval $MK && ./deploy.sh -n && ./deploy.sh       # trlog, trctl
    # deploy.sh refuses a stale build or uncommitted sources and writes <tool>.version next to each tool
    ssh oldgamer 'cat ~/hwtools/bin/*.version'                    # what is installed (git describe, sha256)
    # per session
    ssh oldgamer "mkdir -p $R"                 # $R as defined at the top (same $S everywhere)
    ssh oldgamer "sudo ~/hwtools/bin/exlog --stats > $R/stats-before.txt"            # counters, read-only
    ssh oldgamer "cd $R || exit 1; sudo nohup ~/hwtools/bin/exlog -o ex.log --follow > exlog.out 2>&1 < /dev/null & echo \$! > exlog.pid"; date

- `exlog` refuses anything that isn't ku5p_exchange (ID KUPC, VERSION 0x0010xxxx, MAGIC EXCH). Only one drainer may run per card (lock file `/run/lock/fpgalog-<bdf>.lock`).
- At the end, stop exactly that process by its recorded PID. Never use `pkill`/`killall`, which could hit another session's drainer:

      ssh oldgamer "sudo kill -INT \$(cat $R/exlog.pid)"

  The PID is that of the root `sudo` wrapper, hence `sudo kill`; sudo passes the SIGINT on to exlog. This works because exlog installs its own SIGINT/SIGTERM handlers: a job started with `&` from a non-interactive shell otherwise ignores SIGINT. That was checked on oldgamer on 2026-11-29 with a stand-in that installs handlers; a plain `sleep` really does ignore it. exlog then prints the record count, log_seq gaps and LOG_DROPS to `exlog.out`, and exits 1 if anything was lost. Then run `sudo ~/hwtools/bin/exlog --stats > $R/stats-after.txt`.
- The PID file lives in the session directory `$R`, not in `~`, so two sessions can't overwrite each other's.
- ⚠ Don't use `exlog --clear` during a session: its gap is explained, but it throws away the queued records.

## 4. First live session (zlab)

Run everything from the session directory, each process with its **own** `--log`, because processes running at the same time must not share a log file. tmux keeps the windows visible: `tmux new -s bench`.

    mkdir -p ~/$R && cd ~/$R      # $S set as at the top: the same session name as on oldgamer
    OEC=~/oec/bin/oec
    export OEC_HOST=10.30.0.1  # the KU5P exchange: sending commands refuse to run without a target
                               # (or give --host 10.30.0.1 / --host default each time); --port 9000 --md-port 9100

1. **Market data first** (window 1). Start it before any order, otherwise its L3 check is off ("joined mid-stream").

       $OEC --log md.log md --top --check

   Expect the epoch and seq at the top and 1 ms snapshots arriving (the `hb` count rising). All four symbols should show an empty book, and there should be no gaps.

2. **Round trip / session heartbeat** (window 2). Every order command first sends a `count = 0` OE heartbeat, which creates the session. A cancel of a ref that doesn't exist is a harmless full round trip:

       $OEC --log cl.log cancel 0 1             # expect: J reason R unknown-ref, a few us + wire time

3. **One DAY order:** a buy of 1 lot at 101.00 on symbol 0 (default band 10000..14095 ticks).

       $OEC --log cl.log buy 0 1@101.00         # expect: A accept ... ref R1; md: A add + Q bid 1@10100

4. **One IOC against it:** self-matching is allowed in the sim.

       $OEC --log cl.log sell 0 1@101.00 --ioc  # expect: A, then E 1@10100 removed leaves 0, no C
                                                 # md: E exec ref R1, Q bid --

5. **Cancel:** rest one more order, then cancel it by the ref printed in its `'A'`.

       $OEC --log cl.log buy 1 2@100.50         # note ref R2
       $OEC --log cl.log cancel 1 R2            # expect: C reason U qty 2; md: X + Q

   A reject check while at it: `$OEC --log cl.log buy 0 1@5` should give J P (price band).

6. **Flow at a conservative rate.** Use one symbol, 50 msg/s, for 60 s with a fixed seed. It rests a 5-level ladder on each side and cleans up at the end:

       $OEC --log flow.log flow --syms 0 --rate 50 --duration 60 --seed 1

   - **Expect:** a status line every second; at the end "cleanup: done, nothing open", 0 timeouts and exit 0. In window 1, the top of symbol 0 should follow the mid.
   - **Next steps** only if this is clean: `--syms 0,1,2,3 --rate 200`, then 1000. The software exchange did 1000 msg/s with 0 gaps; the FPGA's input FIFO holds 512 messages.
   - **High rates (5k msg/s and up):** see "High-rate runs" below.

7. **Stop:** quit `md` (Ctrl-C; it prints a summary: gaps, mismatches, socket drops). Then stop exlog on oldgamer (section 3).

- **If something goes wrong:**
  - **Timeouts with no response at all:** check `exlog.out` and `exlog --stats`. The lane-2 `drop`/`fcs` counters and `CNT_IN_DROPS` show where the datagrams died.
  - **Orders left resting** after a failed cleanup: `flow` reports them. Don't reuse the same `--seed` until they are gone (the same tokens on the same session would be misattributed).
  - ⚠ **CLEAR** over PCIe (`exctl clear --yes` on oldgamer) removes them, but it acts on the **whole exchange**: every session's resting orders are canceled (including the K7 trader's), the epoch changes, and MD seq, refs and the session table restart. **Warn the lead and R3 before using it**, and note the time in `notes.txt`.
- **Sessions:** each user/source port is one of the exchange's 16 session entries until a CLEAR.

## 5. What to capture

| where | file | what |
|---|---|---|
| zlab `$R` | `md.log`, `cl.log`, `flow.log` | oec records (component 3): every datagram header and message in and out, flow decisions, errors, stats |
| zlab `$R` | terminal output | copy the `md` summary and the flow `final` line into `notes.txt` |
| oldgamer `$R` | `ex.log`, `exlog.out` | exchange records (component 1) and the drain summary (gaps, LOG_DROPS) |
| oldgamer `$R` | `stats-before.txt`, `stats-after.txt` | exchange counters (engine, per-lane rx/tx/drop/fcs, rejects per reason) |
| zlab, optional | `ens6.pcap` | `sudo tcpdump -i ens6 -w ens6.pcap udp and host 10.30.0.1` (wire reference) |

Afterwards, copy both directories to the VM and merge the logs there:

    scp -r zlab:$R ~/tsim/zlab-$S; scp -r oldgamer:$R ~/tsim/oldgamer-$S
    cd ~/tsim && oec log-dump zlab-$S/cl.log zlab-$S/flow.log zlab-$S/md.log --offset $OFF oldgamer-$S/ex.log --rel > merged-$S.txt

- **Clock offset:** the client's ts is CLOCK_REALTIME ns, while the exchange's is ns since the FPGA's reset. `--offset` applies to the next file. Take it from one known pair: the client's `OE-out O enter ... tok T` and the exchange's `OE-in O enter ... tok T`. Then `OFF ≈ ts_client − ts_exchange` (this includes the one-way wire time, a few µs).
- **Gaps:** `log-dump` warns about `log_seq` gaps per file. Together with exlog's summary that tells whether the exchange log is complete. For replay it must be.

## 6. Exchange control (exctl, oldgamer)

`exctl` (ku5p_exchange/host, PR #39) writes the exchange's control registers. Every write is read back until the applied value matches, for up to 10 ms; a mismatch is `FAIL ... not applied`, exit 1. Run it as root on oldgamer; it refuses any card that isn't ku5p_exchange. It is deployed with exlog by `ku5p_exchange/host/deploy.sh` (section 3) to `~/hwtools/bin`. `-n` prints the writes it would do and writes nothing.

    sudo ~/hwtools/bin/exctl show          # read-only: epoch, SNAP_MS, LOG_CTRL, bands, halts, MD destinations

**Before trading** (read-only checks, compare with the reset values in ku5p_exchange/README.md):
- **Bands:** every symbol is `10000 .. 14095`, which is what oec's flow and the trader parameters below assume. Changing one is a ⚠ write, `sudo ~/hwtools/bin/exctl band SYM BASE`. The exchange refuses it while orders rest on that symbol (`FAIL ... not applied`).
- **Halts:** no symbol is halted. ⚠ `exctl halt SYM on|off`; a halted symbol rejects new orders with `'J'` `'H'` and still accepts cancels.
- **MD destinations:** both lanes are on, port 9100, with these addresses:

  | lane | ip | mac | consumer |
  |---|---|---|---|
  | 1 | 10.20.0.1 | 02:4B:37:00:00:6E | K7 trader (SFP A) |
  | 2 | 10.30.0.2 | 24:8A:07:6E:19:B0 | zlab `ens6` (oec md) |

  If one differs (⚠ state-changing), set it with:

      sudo ~/hwtools/bin/exctl md 1 ip=10.20.0.1 mac=02:4B:37:00:00:6E port=9100 on
      sudo ~/hwtools/bin/exctl md 2 ip=10.30.0.2 mac=24:8A:07:6E:19:B0 port=9100 on

  While its fields change, an enabled lane is disabled first and re-enabled last, so no MD goes to a half-written destination.
- **SNAP_MS:** must be 1, the 1 ms snapshot heartbeat that both consumers rely on after a gap. ⚠ `exctl snap-ms N`; 0 (off) is for bring-up only.

⚠ **CLEAR:** `sudo ~/hwtools/bin/exctl clear --yes` cancels **every** resting order of **every** session, the K7 trader's and oec's included. The epoch changes, and MD seq, order refs, match ids and the session table restart.
- **Warn first:** warn the lead and R3 before using it, and note the time in `notes.txt`.
- **What it does:** exctl writes `"CLR!"` and waits until `EPOCH` has changed; it refuses without `--yes`.
- **Logs:** `exlog` keeps draining across a CLEAR, because log_seq doesn't restart.
- **Consumers:** `oec md` reports the epoch change, and the trader marks its tops unknown until the next `'Q'`.

## 7. K7 trader (trctl / trlog, oldgamer)

The trader runs on the K7 card in oldgamer (PCI 02:00.0, 10ee:7022). SFP A is 10.20.0.1, KU5P lane 1, with the exchange at 10.20.0.2 / 02:4B:55:00:02:01. Orders go out from source port 9200 as user 100.

- **Map:** R3's `k7_trader/README.md` has the map and owns the design.
- **Tools:** `trlog` drains the trader's log and shows its counters. `trctl` (PR #39) writes its parameters with the same read-back (it polls the applied value, which lags the write; a grown `WR_LOST` or a set STATUS bit 1 means **lost**, exit 1).
- **Deploy:** `k7_trader/host/deploy.sh` copies both to `~/hwtools/bin` on oldgamer (section 3).

### 7.1 Hand-off: loading the trader (R3)

The K7 card is shared with R3's session (work-3-e5), and R3 does the JTAG load. **Send R3 a heads-up first, and wait for its OK.** R3 also needs to know that nobody is draining or writing the K7 at that moment; stop any running `trlog` by its PID first.

The load is volatile over JTAG (R3's procedure, from k7_trader/README.md "Load"):
1. PCI remove 02:00.0.
2. Run `program.tcl` with `build/top.bit`; it uses the hw_server on oldgamer.
3. Rescan the PCI bus.

`fpgaflash -b k7 reboot` returns the card to its flash image afterwards.

After R3 reports it loaded, check it read-only:

    sudo ~/hwtools/bin/trctl show          # refuses unless ID K7PC, VERSION 0x0011xxxx, MAGIC "TRDR"
                                     # expect: KILL off, USER 100, RATE 1/ms, SFP A link up, all symbols disabled
    sudo ~/hwtools/bin/trlog --stats       # counters, T2T, POS / EDGE, WR_LOST 0

### 7.2 Bring-up order

The order is chosen so that the trader can't trade on half-written settings: kill first, kill off last. All steps are ⚠ state-changing.

    T="sudo $HOME/hwtools/bin/trctl"
    $T kill on                                   # 1. orders are dropped at the kill gate from now on
    $T set 0 fv=12060 edge=2 clip=5 max_pos=50   # 2. per symbol (one line per symbol used)
    $T user 100                                  # 3. user id in the trader's orders (bots 100..109)
    $T rate 5                                    #    max orders per ms (resets to 1)
    $T ack-timeout 1000                          #    us; a symbol whose order gets no final answer is disabled
    $T show                                      # 4. check: exchange 10.20.0.2  02:4B:55:00:02:01
    #    if not: $T ex-ip 10.20.0.2 ; $T ex-mac 02:4B:55:00:02:01
    $T enable 0 on                               # 5. refused while clip or max_pos is 0
    $T kill off                                  # 6. last: the trader may now send orders

- `set` on an enabled symbol disables it first and re-enables it last. It leaves the symbol disabled if any write was not applied or if clip/max_pos is 0.
- Each step prints `set ... old -> new`. Any `FAIL` (exit 1): stop there, leave kill on, and check with `trctl show`.
- **`kill off` may FAIL** until #31's kill-release fix lands in the loaded build: the release goes through the shell's write queue and can read back late or not at all. If `trctl kill off` reports FAIL, **don't retry it**. Leave the trader killed, note it in `notes.txt` and report it to the lead and R3; the session then runs without the trader (steps 1-2 of §8 only).

### 7.3 What to watch

Run the trader's drainer next to exlog. The two use separate per-card locks, so they can run at the same time.

    ssh oldgamer "cd $R || exit 1; sudo nohup ~/hwtools/bin/trlog -o tr.log --follow > trlog.out 2>&1 < /dev/null & echo \$! > trlog.pid"
    ssh oldgamer "sudo ~/hwtools/bin/trlog --stats"    # read-only, works while the drainer runs

- **Decisions:** `trlog --decode` (or `oec log-dump tr.log` afterwards) shows each evaluation, for example `eval sym 0 B fired fv 12060 qty 5`. A reason is logged only when it changes: edge-not-met, position-limit, rate-limit, order-outstanding, kill-switch, disabled, top-unknown.
- **Positions:** `position sym 0 = 15 (fill qty 5)` on every fill. In `--stats`, the `pos` column and `edge_buy` / `edge_sell` give the realised edge per symbol.
- **Tick-to-trade:** in `--stats`, count, min, max and mean, in cycles and ns, plus the histogram. Expect tens of cycles; the simulation gave 21-33.
- **Health:** `SEQ_GAPS` 0, `RX_DROPS` 0, `WR_LOST` 0, `REJECTS` low, and `trlog.out` without log_seq gaps.

### 7.4 Emergency stop

    sudo ~/hwtools/bin/trctl kill on        # verified: polls until KILL reads 1, exit 0

- **Verify:** `trctl kill on` exits 0 only once KILL reads back 1. The trader then sends no more orders: in `trlog --stats`, `ORDERS` stops growing and `KILL_DROPS` counts the orders the gate dropped.
- **If trctl fails** (exit 1 or 2):
  1. `sudo ~/hwtools/bin/exctl halt SYM on` for each symbol. The exchange then rejects every new order with `'H'`, and cancels still work.
  2. Last resort: `sudo ~/ku5p_pcie/bin/fpgaflash -b k7 reboot` reloads the K7 from flash. Since 2026-12-01 that image is the trader (8b68e01), so the card comes back with every symbol disabled. Then run `sudo setpci -s 02:00.0 COMMAND=0002:0002`. This needs R3's OK, as for any load.
- **Afterwards:** kill stays on until the bring-up order of 7.2 is run again, ending with `kill off`.

## 8. First trading session (outline)

Everything is in one session dir `$R` ("Session name" at the top), and every process has its own log. The prerequisites are merged: exctl/trctl (#39), trlog's trader map (#36) and simcheck (trading_sim, #38). The lead and R3 are told before step 1.

**§8 as written requires the HLS strategy core** (hls's `k7_trader/hls/strategy`, in progress) in the loaded K7 build. That core enforces the rate limit, one outstanding order per symbol and the ack timeout. R3's shell (PR #31) currently carries a **stub core**, which has none of the three: with the parameters below it would keep firing and **overshoot max_pos**. Check which core the loaded build has before step 3.
- **HLS strategy core loaded:** use the parameters as written.
- **Only the stub is loaded:** in step 3 use `set 0 fv=12060 edge=2 clip=1 max_pos=5` and `rate 1`.
  - **Expect** a possible overshoot of a few lots past 5, because orders are already in flight when the limit is reached.
  - **Watch** `position sym 0 = ...` in trlog and run `trctl kill on` (step 5) as soon as the position reaches 5; don't wait for the limit to stop it.
  - **Report** the overshoot in `notes.txt`. simcheck's |pos| ≤ max_pos check will flag it, and with the stub that is expected.

1. **Exchange up:**
   - check with `exctl show` (bands 10000.., no halts, MD lanes 1+2 on, SNAP_MS 1) and `exlog --stats > stats-before.txt`;
   - start `exlog -o ex.log --follow` (PID file);
   - on zlab, start `oec --log md.log md --top --check` (window 1, before any order).
2. **Liquidity:** on zlab, `oec --log flow.log flow --syms 0 --rate 50 --duration 300 --seed 1` rests a ladder around mid 12048 (asks from 12049). Wait until `md --top` shows a stable two-sided book.
3. **Trader on, with a mispriced fv:**
   - `trctl show` and `trlog --stats > tr-stats-before.txt`;
   - start `trlog -o tr.log --follow` (PID file);
   - run 7.2 with `set 0 fv=12060 edge=2 clip=5 max_pos=50` (stub core: `clip=1 max_pos=5`, `rate 1`, see above). Every ask up to 12058 is now `fv − edge` or less: the trader should buy IOC at once.
4. **Observe fills:**
   - `trlog` shows `fired` evaluations and positions rising by up to 5 per fill;
   - `md --top` shows the asks being taken and flow refilling them;
   - the flow status lines show `E` fills.

   With the HLS core the position must stop at 50 (position-limit evaluations), and then no more orders go out for symbol 0. With the stub, kill at 5 (above).
5. **Kill:** `trctl kill on` (7.4). Check that `ORDERS` stays constant for a few seconds while flow keeps running.
6. **Wind down:**
   - let flow finish (it cleans up its resting orders) and quit `md` (Ctrl-C, keep its summary);
   - `trlog --stats > tr-stats-after.txt` and `exlog --stats > stats-after.txt`;
   - stop both drainers by their PIDs (`sudo kill -INT $(cat $R/exlog.pid)`, the same for `trlog.pid`).

   The trader's position stays as it is: that's the trader's state, not an open order.
   - **Leave the trader safe:** kill on (step 5) and every symbol disabled (`trctl enable 0 off`, and the same for any other symbol used). `trctl show` must then read KILL ON and all four symbols off; copy that output into `notes.txt`.
   - **Hand the K7 back to R3:** tell R3 the session is over. Include the trader's final state (kill on, all symbols disabled, the final positions from `trlog --stats`), and that our trlog has stopped (its PID file is in `$R`).
7. **Collect** both session dirs on the VM (section 5), then:

       cd ~/tsim
       simcheck --t2t-scale 6.4 --stall-ms 0 oldgamer-$S/ex.log oldgamer-$S/tr.log zlab-$S/flow.log zlab-$S/md.log > simcheck-$S.txt; echo rc=$?
       oec log-dump zlab-$S/flow.log zlab-$S/md.log --offset $OFF_EX oldgamer-$S/ex.log --offset $OFF_TR oldgamer-$S/tr.log --rel > merged-$S.txt

   - **simcheck invariants:** no crossed book, |pos| ≤ max_pos, trader fills = the exchange's fills to port 9200, final position = the signed sum of those fills, MD seq consecutive, the L3 replay matches every `'Q'`, no log_seq gaps, no transport drops, and every trader order IOC.
   - **What to report:** exit 0 means a clean run. Put the summary (fills, position, realised edge, t2t p50/p99) in `notes.txt` with any violation.
   - **`--stall-ms 0` is required** whenever any log comes from a card (exlog or trlog), also with only one card
     next to software logs: each card has its own clock, so simcheck's host-stall check (every log silent for 10 ms)
     means nothing across them and could excuse a real trader timeout. simcheck turns it off by itself only when
     `--t2t-scale` is not 1.
   - **`--t2t-scale 6.4`:** converts the K7's counted cycles to ns: 6.4 ns per counted edge (32/5, protocol.md), the same scale as the exchange's 156.25 MHz count, although the K7 clock is gated.
   - **Offsets:** `OFF_EX` and `OFF_TR` come from one token or order each, as in section 5; the trader's ts is its card's own clock.

## 9. High-rate runs (zlab, 5k msg/s and up)

oec flow keeps 20k msg/s and md reads 13k datagrams/s only with its own cores and without per-message text output (order_client/README.md "Performance"). zlab has 6 cores; CPU n and n+6 are the two threads of core n.

    $OEC --cpu 3 --spin --log md.log md --check --quiet   # or --top; never per-message text at these rates
    $OEC --cpu 2 --spin --log flow.log flow --syms 0,1 --rate 20000 --duration 60 --seed 7

- **Cores:** md's receiver on CPU 3 and flow on CPU 2; keep 8 and 9 (their siblings) free of other work. Their other threads (log writers, md's processing) run on the remaining CPUs. `--spin` keeps CPU 2 at 100% for the run.
- **Receive buffer:** oec asks for 8 MB on the MD socket. If stderr says `receive buffer 208 KB ... capped by net.core.rmem_max`, the socket holds ~100 datagrams (~8 ms of MD at 13k datagrams/s), and any longer stall of md's receiver loses MD. ⚠ Raising the cap changes host settings and needs root on zlab: ask the lead first. Then `sudo sysctl -w net.core.rmem_max=16777216` (lost at reboot) and restart md; the warning must be gone.
- **Check afterwards:** the md summary has `gaps 0` and `socket drops 0`; flow's per-second status lines show about the asked rate (19.7-19.8k msg/s at `--rate 20000` on the VM; the `final` line is ~2% lower because its time includes the cleanup). `simcheck` reports md socket drops as a "socket drops" violation.

### Hardware results 2026-11-30

R3 ran the commands above with oec e08eda9 (`~/oec/bin-perf`), with the K7 trader, the exchange and the trader logs drained by DMA, and without changing `rmem_max`. Logs: zlab `~/r3_k7trader/oec5k_195941`, `oec20k_200249`; oldgamer `~/r3_e2e/oec5k_195939`, `oec20k_200247`.

| | before (dma20k_191206, oec main) | 5k | 20k |
|---|---|---|---|
| flow msg/s (final line) | 10471 | 4983 | 19934 (status lines 19997) |
| client request → first response p50 / p90 / p99 | 34 / 671 / 49209 µs | 13.3 / 18.6 / 22.4 µs | 10.3 / 11.5 / 13.9 µs |
| max | 53 ms | 231 µs | 169 µs |
| md gaps / socket drops | 1 (103 lost) / 81 | 0 / 0 | 0 / 0 |
| flow or md log silent > 5 ms during the run | 974 | 0 | 0 |
| simcheck | FAIL (MD gap) | PASS | PASS |

- **Pacing:** at 20k msg/s the send interval is p50 / p99 50.0 / 51.3 µs; the longest silence in flow.log is 0.19 ms: check_timeouts + prune every 100 ms.
- **Tail:** 0.04% of responses take > 30 µs (both runs), max 169 µs at 20k and 231 µs at 5k. It isn't oec: flow kept sending every 50 µs while it waited, and the late responses came in one receive batch, 2-4 together. The exchange answered every request in ≤ 0.81 µs. So the delay is in the host receive path (NIC interrupt / NAPI).
- **IRQs:** ens6 (mlx4, 03:00.0) completion interrupts went to CPU 1 (mlx4-8, 1.31 M in the 20k run), CPU 7 (mlx4-3, 1.20 M) and **CPU 8** (mlx4-4, 1.24 M), about one interrupt per packet. CPU 8 is the sibling of flow's CPU 2.
- **Optional tuning, not applied** (decided 2026-11-30: with 0.04% of responses over 30 µs it isn't worth changing zlab's host settings). Both need root and change host settings, so ask the lead first: move mlx4-4 off CPU 8 (`/proc/irq/N/smp_affinity`), and turn interrupt moderation off (`ethtool -C ens6 adaptive-rx off rx-usecs 0`).
- **Receive buffer:** 208 KB (rmem_max not raised) was enough: md's receiver thread never fell behind.

