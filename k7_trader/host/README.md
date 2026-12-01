# k7_trader/host

`trlog` drains the k7_trader event log from the K7 card (10ee:7022, BAR0 ID "K7PC") over PCIe, following `ku5p_exchange/doc/protocol.md` ("Logging").
- **v2 log DMA** (`ku5p_exchange/doc/logdma.md`), when the card has it (`LDMA_ID`): the card writes the records into a ring of 2 MB hugepages and its head into host memory; the tool polls that memory and gives space back through `LDMA_TAIL`. No BAR reads while records flow; limited by the link, not by read latency.
- **v1 PIO** otherwise: it reads `LOG_COUNT`, then 16 × `LOG_DATA` per record; the FPGA pops a record on its 16th word. Each read is a ~1.8 µs round trip on oldgamer, so PIO tops out at about 35k records/s (2026-11-30 at 5k msg/s).
- It appends the raw 64-byte records to a file and/or decodes them to stdout.
- It warns on `log_seq` gaps and reports `LOG_DROPS`.

The core is `fpgalog.h` (sha256 prefix `a7d3b234d3839a49`). Byte-identical copies are in `ku5p_exchange/host/` and `k7_trader/host/`, as is `test_fake.sh`; change both copies together. `fpgactl.h` (the shared part of exctl/trctl) is copied the same way. `trlog.cpp` only names the target.

## Build

On the build VM, in `hw-cxx:1` (node 0), from this folder:

    docker run --rm --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -v $PWD/..:/w -w /w/host hw-cxx:1 make

This produces `build/trlog`, a static binary. Don't build on the lab hosts.

Deploy to oldgamer with `./deploy.sh` (`-n` first to see what it would do). It copies this folder's built tools to `~/hwtools/bin` there with scp.
- **Temp file:** each file goes to a unique temporary name (`mktemp` on the target), its sha256 is compared on the target, and only then is it renamed into place, so a running copy keeps its old file.
- **Refusals:** it refuses a stale build (`make -q`: a source is newer than the binary) and uncommitted changes in `host/` or `include/` (unless `--allow-dirty`).
- **Version file:** each installed tool gets a `<tool>.version` file next to it, with `git describe`, sha256 and deploy time. Nothing is built on the target. `./test_deploy.sh` tests it in `--local` mode on a copy of the folder: the dry run, the uncommitted-tree refusal, install with `.version`, a corrupted copy, and a stale source.

## Run (oldgamer, root, no driver bound)

    trlog --list                          # matching PCI functions
    trlog                                 # drain what is waiting, decode to stdout, exit
    trlog -o tr.log --follow              # append raw records until Ctrl-C
    trlog -o tr.log --decode --follow --duration 60

Options:
- `-d BDF`: pick the device when there are several.
- `--clear`, `--enable K,...`: see Safety.
- `--stats`: print the trader's BAR0 state and exit. Read-only: no FIFO access, no writes. Map: R3's `k7_trader/README.md`, tx-k7-shell 4645433. It shows:
  - STATUS (bit 1 is the sticky "write lost"), WR_LOST, KILL, USER and RATE;
  - the counters at EC0..EEC;
  - per symbol: FV/EDGE/CLIP/MAX_POS/ENABLE (stride 0x20), POS (F80 + 4s, s32), and the realised EDGE_BUY / EDGE_SELL (F90 / FB0 + 8s, s64);
  - tick-to-trade count/min/max/mean in cycles and ns (6.4 ns per counted cycle);
  - the non-zero bins of the 32-bin, 4-cycle histogram (F00..F7C; bin 31 = 124 cycles and more).
- `--transport auto|pio|dma`: auto (default) uses the DMA when the card has the block (`LDMA_ID` at 0x17C), else PIO; if the hugepages can't be had it warns and uses PIO. `dma` makes both of those an error.
- `--ring-mb N`: DMA ring size, 2..128 MB, even (default 16 = 8 hugepages, about 1.7 s at 150k records/s), plus one hugepage for the head writeback. The tool raises `vm.nr_hugepages` itself when too few are free (as k7cap). The ring is the hugetlbfs file `/dev/hugepages/fpgalog-<bdf>.ring`, kept after exit and reused (without a hugetlbfs mount: anonymous hugepages, with a warning). Its hugepages (18 MB per card at the default size) stay reserved after a clean stop too; `rm /dev/hugepages/fpgalog-*.ring` returns them when no drainer runs.
- `--ka-ms N`: the card's keep-alive (default 200; 0 = off, bring-up only): the card aborts the DMA by itself N ms after the last `LDMA_TAIL` write. A keep-alive thread writes `LDMA_TAIL` (= the position consumed so far) every 1 ms when it moved and at least every N/4 ms, independent of output: a slow `--decode` reader or a blocking file write can't let it run out. The same thread reads `LDMA_STATUS`; if the card aborts anyway (the process was stopped longer than N, or another tool wrote ABORT), the tool takes the records up to `LDMA_HEAD`, reports how many the card discarded (`LDMA_ABORT_RECS`) and exits 2.
- `--batch N`: PIO only, at most N records per `LOG_COUNT` read (default 256).
- `--interval-us N`: poll interval while nothing new arrives (default PIO 1000, DMA 100).
- `--strict`: records dropped before the drainer started (the idle backlog), or in its start-up window before the log DMA was on, count as loss too: rc 1.
- **Start-up window:** LOG_SEQ / LOG_DROPS are read again right after EN. Records the card dropped between the start and EN (its FIFO still full from the backlog, ~0.5 ms) are reported on their own line (`dropped in the start-up window`, with LOG_DROPS before and after) and, like the backlog, are not loss unless `--strict`.
- `--startup-timing`: print where the time from start to the log DMA's EN went. Under load the card's FIFO (~4k records) covers only ~20 ms, so the engine is turned on right after the ring, the output file and the signal handlers (a bad `-o` stops before EN; only the header text comes after), the ring file is reused without clearing (only its head writeback word is zeroed), pagemap is opened once, and `-d BDF` skips the PCI bus scan. Every DMA run prints `log DMA on N ms after start`.
- Decoded output goes to stdout without ever blocking a stop: if the reader stops reading, a SIGINT/SIGTERM is still acted on, stdout gets 1 s more, then the decoded output is cut (rc 2; the `-o` file is complete).
- `--quiet`.

The raw file is the input for `oec log-dump`, which decodes and merges it with `oec`'s and the other card's logs.

**Changed 2026-11-30 (00225a5):** drops before the drainer started no longer give rc 1. A script that checks the exit code only should pass `--strict`, which counts those drops as loss again (rc 1); otherwise look for the `records were dropped before this drainer started` line (printed even with `-q`). simcheck's lost-record check still sees the gap.

**Exit codes:** 0 = clean; 1 = `log_seq` gaps or `LOG_DROPS` grew while draining, so a replay is not exact; 2 = error, wrong device, an output error, or the card aborted the DMA. Records the card dropped before the drainer started (the idle backlog: their log_seq is at most `LOG_SEQ` at start) are reported on a line of their own, with `LOG_DROPS` at start, and don't make rc 1.

## Safety

- **Device check:** before touching the FIFO, trlog checks the PCI ID, the BAR0 ID register (0x000), the VERSION family (`VERSION >> 16` = `0x0011`) and MAGIC (0xE28 = "TRDR" (0x54524452)). It refuses any other design, because a `LOG_DATA` read on a wrong design could have side effects. `--expect-major 0xNNNN` overrides the family, for bring-up only.
- **Link down:** a BAR that reads all-ones (link down) stops the tool.
- **One drainer per card:** `LOG_DATA` pops and a `LOG_COUNT` read restarts the head record, so two readers would corrupt each other's records. The tool takes an exclusive `flock` on `/run/lock/fpgalog-<bdf>.lock` for any run that touches the FIFO (drain, `--clear`, `--enable`) and refuses if another exlog/trlog holds it. `--stats` reads no FIFO register and runs without the lock, also next to a running drainer.
- **Access width:** every register access is a single 32-bit volatile load or store; a 64-bit read of `LOG_DATA` would also hit the next register.
- **DMA stop:** at the end (duration, SIGINT, SIGTERM, SIGHUP from a dropped ssh session, SIGQUIT, drained once, or an error) the tool writes `LDMA_CTRL` = 0, keeps consuming until the card clears BUSY (it sends what it holds and writes the final head back), then unmaps the ring. Records that arrive later wait in the card's FIFO for the next reader; the summary says how many. SIGPIPE is ignored: a closed stdout or a full disk is a write error, which stops the drain the same way and exits 2. An exception turns the engine off too (EN = 0, then ABORT).
- **A drainer that dies anyway** (`kill -9`, a crash): the card's keep-alive aborts the DMA within `--ka-ms` (200 ms). Until then it can only write into ring space already given back, and the ring is a hugetlbfs file that keeps its pages, so nothing else is overwritten. The next drainer (DMA or PIO) finds the engine on, ABORTs it (the records it held become a log_seq gap; a warning says how many) and goes on.
- **DMA registers:** the DMA session writes the `LDMA_*` block (0x100..0x17F; not logged by the card) and sets bus mastering in the PCI command register. Needs root, hugepages and no IOMMU translation for the device (as k7cap): a device in an IOMMU group that isn't pass-through (`identity`) is refused, since physical addresses would not reach memory.
- **Writes:** trlog writes only `LOG_CTRL` (and, in DMA mode, the LDMA block), and only with an explicit flag:
  - `--clear` sets LOG_CLEAR (bit 31): this empties the FIFO and zeroes LOG_DROPS, and the bit self-clears; log_seq continues.
  - `--enable all|none|K,...` sets the enable bits of record kinds 0x01..0x05, 0x10, 0x20, 0x30, 0x40.

  The FPGA logs every write (kind 0x20 code 0x0100).

## Registers (constants in `fpgalog.h`, the same on both cards)

| offset | name | use |
|---|---|---|
| 0x000 | ID | board ID, checked |
| 0x004 | VERSION | design family in bits 31:16, checked |
| 0xE00 | LOG_COUNT | records waiting, including a partly read head record; a read restarts the head at word 0 |
| 0xE04 | LOG_DATA | 16 reads = one record (little-endian words), popped on the 16th; returns 0 and doesn't advance when the FIFO is empty |
| 0xE08 | LOG_DROPS | records dropped because the FIFO was full; cumulative since reset or LOG_CLEAR |
| 0xE0C | LOG_CTRL | bits 0..8 enable kinds 0x01, 0x02, 0x03, 0x04, 0x05, 0x10, 0x20, 0x30, 0x40 (reset 0x1FF); bit 31 LOG_CLEAR |
| 0xE28 | MAGIC | design magic, checked |
| 0xE34 | LOG_SEQ | last log_seq assigned, including to dropped records |

**Gap accounting:**
- **FIFO full:** a dropped record bumps `LOG_DROPS` and leaves a `log_seq` gap at the next record that gets through.
- **Last record dropped:** no later record reveals the gap, so the tool reads `LOG_SEQ` before `LOG_COUNT`; when the FIFO is empty, anything numbered up to `LOG_SEQ` and not seen was dropped ("lost after the last record").
- **LOG_CLEAR:** a gap that ends at the LOG_CLEAR's own register-write record (0x20/0x0100, offset E0C, bit 31) is reported as "explained by LOG_CLEAR" and doesn't count toward exit 1. LOG_DROPS restarting from 0 after a clear isn't counted as loss either.
- **Decoding:** event records are decoded with the names from R3's k7_trader/README.md (BAR0 map, log event codes). Register writes include the register name, for example `reg write 0xE0C LOG_CTRL = 0x800001FF (LOG_CLEAR)`. Records it doesn't know are printed as numeric words.
- **Strategy core records** (k7_trader/hls/strategy `log_put`) are decoded by name:
  - `param fv[2] = 12050 (applied)` (0x20/1, parameter ids 1-5 per symbol, 16-19 global);
  - `tops-unknown ... after md-gap + epoch-change` (0x20/2);
  - `order-done sym 1 tok 7 filled 3 (final 'C' reason I)` (0x20/4);
  - unmatched-response, bad-param, ack-timeout (symbol disabled), late-response and unmatched-fill (0x30/1-5).

## Tests (no hardware)

    make test         # = ./test_fake.sh build/trlog [REAL_LOG]

`--fake-bar FILE` replaces `resource0` with an mmap'd file: ID, VERSION, LOG_DROPS and LOG_CTRL are read from it at their offsets. `--fake-fifo RECORDS` feeds a model of the log FIFO with the hardware's read side effects:
- a record is popped on its 16th word;
- a `LOG_COUNT` read restarts a partial record;
- `--fake-visible N` lets N more records arrive per `LOG_COUNT` read;
- `--fake-drop-every N` drops every Nth record and bumps LOG_DROPS in the file;
- `--fake-preload N` puts N records in the FIFO before the tool starts;
- LOG_SEQ, the LOG_CTRL enables and LOG_CLEAR behave as on the FPGA: records of a disabled kind use no log_seq; a write to a RW/WO register in 0xE00..0xFFC is always logged (0x20/0x0100), whatever LOG_CTRL says.

`test_fake.sh` covers:
- design identification: wrong ID, VERSION family or MAGIC refused, `--expect-major`, all-ones;
- a byte-identical drain and the decoding;
- trickling arrival with `--follow`;
- drops, where the surviving records must be byte-identical and the gaps must match LOG_DROPS;
- the idle backlog: drops before the drainer started are reported apart and leave rc 0 (PIO and DMA), rc 1 with `--strict`; with more drops while draining only those count (rc 1);
- `--batch 1`;
- records of another component;
- `--clear` (byte-exact expected output), a gap explained by LOG_CLEAR against a real loss, `--enable` filtering, register-write decoding, and the tail drop seen via LOG_SEQ;
- the log DMA against the fake BAR's DMA model (`--fake-dma`, a 2 × 4 KB ring unless `--fake-ring-shift S` / `--fake-ring-blocks N`; `--fake-dma-burst N` records moved per poll): auto is PIO on a v1 card and `--transport dma` is refused there; 20000 records through a 128-record ring byte-identical with EN 0 and TAIL = every byte at the end; trickle with `--follow`; a 3 × 64 KB ring with raw and decoded output identical to PIO; drops = gaps + the tail drop seen via LOG_SEQ after the stop; `--clear`; `--stats` showing the LDMA block; bad `--ring-mb` / `--transport` / `--ka-ms`; the keep-alive programmed; a stop while records flow (an engine model that holds records and lags a step, so the stop must drain until BUSY = 0 and once more: exact prefix, no HEAD mismatch); SIGHUP and SIGQUIT stop cleanly with EN 0; a closed stdout is an output error (rc 2, EN 0); an error mid-drain (a corrupt head, `--fake-dma-bad-head-at N`) still turns the engine off; after `kill -9` the next drainer ABORTs the engine left on and PIO drains everything; a `--decode` reader at 2 ms a line with a 20 ms keep-alive (no abort, exact prefix); a process stopped (SIGSTOP) past the keep-alive (the fake card's timer is card-accurate: a late TAIL can't revive it, and records arrive on a clock, `--fake-arrive-us N`): abort noticed at once, the output reaches `LDMA_HEAD` beyond the last writeback, rc 2; SIGTERM while stdout is blocked by a reader that never reads: stopped about 1 s later, EN 0, rc 2; the pre-start boundary (the first record numbered after the start, dropped while draining, is loss); idle for 25 keep-alive periods without an abort;
- optionally, a real log of component 2 (trader) pushed through the fake FIFO (`exsim`'s log for exlog).

## trctl (control)

`trctl` writes the trader's parameters and switches (R3's k7_trader/README.md "BAR0 registers") on oldgamer, as root. It shares `fpgalog.h`, which does the device selection and refuses anything that isn't k7_trader (ID, VERSION 0x0011, MAGIC "TRDR"), plus `fpgactl.h` (write helpers). Both headers are byte-identical in both folders.

    trctl show                                     kill, user, rate, ack timeout, link, exchange IP/MAC, per-symbol parameters
    trctl set SYM [fv=T] [edge=T] [clip=Q] [max_pos=Q]
    trctl enable SYM on|off                        on needs fv, clip and max_pos > 0 (fv = 0, the reset value, would sell down to -max_pos)
    trctl kill on|off                              global kill switch (orders dropped by the kill gate)
    trctl user N | rate N | ack-timeout US | ex-ip A.B.C.D | ex-mac XX:XX:XX:XX:XX:XX | t2t-clear

- **Ordering:** `set` on an enabled symbol disables it first, writes the parameters, and re-enables it last. It stays disabled if a write was not applied or fv/clip/max_pos is 0, so the strategy never trades on a half-written set. If the disabling write itself fails or is lost, `set` aborts before writing any parameter and exits 1.
- **Read-back:** every RW write is read back, and a mismatch is `FAIL ... not applied`, exit 1. The read-back is polled for up to 10 ms, because a write is applied a little after it is issued (on the trader about 0.2 µs, longer when its write queue is busy; a kill release goes through the same queue). Only then is a mismatch a failure. Tests use `--fake-apply-delay-us N` for this lag.
  - **Shell read-back:** since tx-k7-shell 4645433 the shell reads back the applied value.
  - **Lost writes:** a write is also reported as **lost** if `WR_LOST` (0xFD0) grew or STATUS bit 1 became set during it (the 64-deep write queue was full; the shell logs 0x30/0x0120). A sticky STATUS bit 1 from an earlier loss is warned about at start.
- **Write-only:** `T2T_CTRL` can't be read back; `t2t-clear` polls `T2T_COUNT` for up to 100 ms until it reads 0 (the clear applies later, and the count is a periodic snapshot).
- **Validation:**
  - user 1..65535, with a note outside the bot range 100..109;
  - rate ≥ 1 (use `kill` / `enable off` to stop trading);
  - ack-timeout ≥ 1.
- **One writer per card:** writing commands take an exclusive lock, `/run/lock/fpgactl-<bdf>.lock`, so two exctl/trctl processes can't interleave their write sequences. `show`, dry runs and the drainer (its own lock) run alongside.
- **Other options:** `-n` is a dry run (reads, prints the planned writes, writes nothing); `-d BDF` picks the card.
- **Logging:** the FPGA logs every write (0x20/0x0100), and `trlog` shows them by register name.
- **Tests:** `./test_trctl.sh build/trctl` runs 22 fake-BAR cases, covering the masked fields, the T2T clear, the set ordering in the dry run, and a lost write (the fake's test knob 0xFFC loses the next write).
