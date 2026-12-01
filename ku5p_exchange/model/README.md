# ku5p_exchange/model: C++ reference model and exsim

The exchange's matching engine as plain C++17 (STL only, no threads, deterministic), following
`doc/protocol.md` (protocol version 2, spec rev 3). It is the golden model for the HLS `match_engine`
testbench and for checking FPGA logs offline, and it is the core of `exsim`, the software exchange
that `oec` and the trader logic are tested against.

| file | what |
|---|---|
| `match_engine.h/.cpp` | `tx::MatchEngine` |
| `md_book.h` | `tx::MdBook`: rebuilds the books from MD `'A'`/`'E'`/`'X'` alone and checks every `'Q'` (tests; offline MD-capture checks) |
| `test_engine.cpp` | directed unit tests |
| `fuzz.cpp` | randomized streams with invariant checks |
| `exsim.cpp` | UDP software exchange |

## Build and test

The VM has no g++, so build in `hw-cxx:1`, pinned to your node (node 1 shown):

    cd ku5p_exchange
    docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -v $PWD:/w -w /w/model hw-cxx:1 make test

`make` builds `build/test_engine`, `build/fuzz` and `build/exsim`. `make test` runs the unit tests and
a 1M-message plus a 200k-message (64-slot) fuzz run. Each prints `PASS` or `FAIL` and exits 1 on failure.
Other runs: `build/fuzz -n 10000000 -seed S [-cap SLOTS] [-full EVERY]`.

## API

```cpp
tx::MatchEngine me;                          // 16384 slots, band base 10000 for every symbol
tx::Output out;                              // reuse it: every call clears it first
me.process(msg, tag, now_ns, out);           // one OE input message (client -> exchange)
me.process_ctrl(ctrl, lane, now_ns, out);    // CTRL message, same encoding as the HLS core:
                                             //   'K' CLEAR, 'B' band (sym u16 @4, base u32 @12),
                                             //   'H' halt (sym u16 @4, byte 1 = 1 halt / 0 resume),
                                             //   'S' snapshot (one 'Q' per symbol), else log 0x30/2
me.clear(now_ns, out);                       // wrappers that build the CTRL message
me.set_band(sym, base, now_ns, out);         //   (returns false when ignored)
me.set_halt(sym, on, now_ns, out);
me.snapshot(now_ns, out);
me.log_opts = {false, false};                // only the engine's state/error events (as the HLS log_out)
```

- `out.oe`: the OE responses `{dst tag, 32-byte message}`, in processing order.
- `out.md`: the MD messages in publishing order. They carry no header and no sequence number; the
  transport adds those. `out.new_epoch` is set by CLEAR: everything in `out` belongs to the old
  epoch, and the next MD message is seq 1 (the HLS core's epoch marker after CLEAR's last `'Q'`).
  `out.snapshot` is set by `'S'`: `md` is one `'Q'` per symbol for a `SNAPSHOT` datagram.
- `out.log`: the engine's log records in order. `log_seq` and `dgram_id` are 0; the logger fills them in.
- `tag` is opaque: it is stored with each resting order and returned as the destination of that order's
  `'E'`/`'C'`. exsim uses `tx::make_tag(lane, ip, port)`. An HLS testbench can pass the session index.
- The caller passes the time: every output of one call carries that `ts`. Nothing else is
  time-dependent, so a run is a pure function of its input sequence.
- Inspection: `book(sym)` (resting orders in priority order), `top(sym)`, `live()`, `epoch()`,
  `next_match()`, `stats()`, `band_base()`, `halted()`.
- For HLS comparisons, mask `ts` as protocol.md says. Everything else (refs, slots, match ids, response
  and MD order, log record content) is meant to be bit-exact.

## Formerly open points (now in protocol.md)

Both are settled in protocol.md (57032fb, 6ca1920), and the model follows them:
- the slot release order inside one event ("Order refs, slots and match ids");
- the band-overflow rule and the nonzero halt byte ("Matching rules").

## Log event codes

The authoritative table of event codes and the stats record layout is in
[`../README.md`](../README.md#log-event-codes-authoritative). The engine's 0x20/0x30 events match the
HLS core field for field. The 0x10 decisions and the message copies can be switched off with `log_opts`.

## Invariant checker (`fuzz`)

The generator varies its mix in 20k-message phases: build (few cancels, mostly passive prices, books
fill up to the slot limit), normal, and drain. It spreads orders over 4 symbols, 8 users and 6
sessions around a drifting mid. It also sends band-edge and out-of-band prices, bad symbols, sides,
tifs and qtys, cancels with wrong owners, symbols and stale refs, and unknown types. Rarely it
issues CLEAR, halts and band writes. It checks, after every message:

- response shape and routing;
- fills at the resting price, within the limit, best price first, oldest first;
- match ids;
- per-order quantity conservation (qty = filled + canceled + leaves);
- reject reasons against the validation order;
- refs bit-exact against an independent shadow of the slot/generation allocation rule;
- the book never crossed;
- a `'Q'` exactly when the top changed, and last;
- the MD replica's top equal to the engine's.

Every 1000 messages and after each CLEAR it also checks that the engine book, the ledger built from
the OE responses, and the MD replica hold the same orders in the same priority order.

Results (e3bc3e6): 6 seeds of 10M messages each (4 with 16384 slots, 2 with 64), all PASS, about 12 s per 10M
on one core. The unit tests and fuzz were mutation-tested with 20 engine mutations: 19 were caught.
The 20th skipped the owner check for user 99, an id no test sent. `test_rejects` now sends 'X'
with non-owner user ids 0, 99, 100, 109 and 65535.

Known gaps:

- `fuzz` uses users 1..8, so per-id special cases are left to the unit tests.
- The generation wrap (2^18 allocations of one slot) is only exercised by the unit test, with a
  1-slot engine.
- An out-of-band price on a halted symbol is rare in `fuzz` ('H' before 'P' is caught by the unit
  tests).

## exsim

    build/exsim [--bind IP] [--port 9000] [--md-dest IP[:PORT]]... [--log FILE | --no-log]
                [--band-base B] [--band SYM=B]... [--halt SYM]... [--lane N]
                [--hb-ms 1] [--stats-ms 100] [--cap SLOTS] [-v] [--quiet]

- Defaults: OE on 127.0.0.1:9000, MD to 127.0.0.1:9100, log `exsim-<date>.log` (appended), band base
  10000. On zlab, use `--bind 10.30.0.1` (or `0.0.0.0`) and one `--md-dest` (alias `--md`) per consumer.
- Control on stdin, one command per line:
  - `w OFFSET VALUE` is a BAR0 register write, using the map in `../README.md` "BAR0 trading
    registers": CLEAR at 0xE10 with "CLR!", SNAP_MS 0xE14, LOG_CTRL 0xE0C, BAND_BASE / HALT at
    0xE40 / 0xE44 + 0x10·s, and the MD_DST_* registers at 0xE80 + 0x10·lane.
  - A write to a RW/WO register is logged as 0x20/0x0100 (`peer_ip` = offset, `aux` = value), then
    applied. LOG_CTRL is logged after it takes effect, and its kind enables apply to the file log.
    RO and reserved offsets are ignored and not logged.
  - Shorthands for those writes: `clear`, `halt SYM`, `resume SYM`, `band SYM BASE`, `snap MS`.
  - Also `stats` and `quit`. SIGINT and SIGTERM stop it too; the log is flushed every 100 ms and at
    exit.
  - exsim's MD lanes are its `--md-dest` destinations, numbered 0, 1, … and enabled; the BAR0 reset
    destinations (lanes 1 and 2 → K7 and zlab) don't apply to a software exchange. An MD_DST_* write
    reconfigures a lane, and MAC_HI bit 31 enables it. A lane configured through the registers follows
    the zero-MAC rule (enabled with an all-zero MAC → not sent); a `--md-dest` destination has no MAC,
    so the rule doesn't apply to it.
- Fault injection, for test scenarios only (trading_sim). Every injected fault is logged as 0x30/0x0130,
  with `aux` 1 = OE drop, 2 = OE delay, 3 = MD drop.
  - `--drop-oe-every N` drops every Nth OE response datagram to `--fault-port`, which defaults to 9200,
    the trader.
  - `--delay-oe-us US` delays every OE response datagram to that port by US µs, in order.
  - `--drop-md-every N[:LANE]` drops every Nth MD datagram to one lane, or to all of them.
- Datagram validation as in protocol.md: magic OE, version 2, count ≤ 40, payload = 16 + 32 × count.
  Anything else is dropped with a kind 0x30 record and no `'J'`.
- Sessions: 16 entries keyed by (lane, source IPv4, source UDP port). An entry is created by the first
  valid datagram (including `count = 0`, which gets no response). `CLEAR` empties the table. When the
  table is full, datagrams from a new key are dropped (0x30 code 0x0115).
- OE responses go per session, in order, ≤ 40 per datagram. The header seq is the per-session message
  counter, which starts at 1 in each epoch. MD goes to every `--md` destination with the same seq and
  epoch, ≤ 40 per datagram. Every 1 ms a `SNAPSHOT` datagram with one `'Q'` per symbol goes out
  (seq = next MD seq, not consumed). CLEAR's cancels and `'Q'`s go out in the old epoch; then the epoch
  goes up by 1, the MD seq goes back to 1, and the session table is emptied.
- MD is sent from an ephemeral source port, so an `oec md` on the same host can bind 9100.
- Timestamps: `CLOCK_REALTIME` ns; headers carry the low 48 bits.
- Log: binary 64-byte records, `log_seq` from 1 per run. An input datagram's header record (0x05
  code 1) comes before its message records. Output message records carry the `dgram_id` of the
  datagram they were sent in. The output header records follow them (one per MD copy, stamped with
  the send time). There is a stats record (0x40) every `--stats-ms`. `oec log-dump` decodes the file.
- Tested on loopback with `oec` (order_client at cb9163e): single orders, a fill, rejects, cancel,
  3 s of `oec flow` at about 1900 msg/s, IOC takers, and CLEAR with the epoch change. `oec md --check`
  over the run: 0 gaps, 0 L3 mismatches.
