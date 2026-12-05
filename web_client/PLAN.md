# web_client: order-entry web app (dromos v0.4): plan

Status: **plan, signed off with changes by the user on 2026-12-05** (section 11). Written 2026-12-05 by the lead. Work starts in the week of 2026-12-07.

## 1. Goal and fixed constraints

Basic order entry in a browser against the real KU5P exchange (10G), as a prototype. Set by the user on 2026-12-04 and
2026-12-05:

| | Decision |
|---|---|
| Scope | an order-entry form, a list of orders with their status, cancel, and a top-of-book view |
| Host | **zlab** (it has the 10G link to KU5P lane 2: `ens6` 10.30.0.2 ↔ exchange 10.30.0.1) |
| Deployment | a **Docker container**, not directly reachable; clients use **`ssh -L`** port forwarding |
| State | prototype: **no persistence, no recovery**. The order list starts empty after a restart. |
| Release | ships as **dromos v0.4**. **Persistence, recovery and a top-5 depth book are v0.5** (user, 2026-12-05). |
| After it | v0.5 (persistence, recovery, top-5 depth); then TCP order flow and persistent sessions |

What follows from those constraints:
- **No auth layer in the app.** The ssh tunnel is the authentication and the encryption. The app binds `127.0.0.1` only.
- **A browser can't send UDP.** A small server-side **gateway** has to sit between the browser and the exchange:
  - towards the browser, WebSocket;
  - towards the exchange, OE UDP on :9000, plus the MD feed on :9100.
- **zlab also runs the latency soaks** (`oec flow` / `oec md`). The app must not disturb them:
  - pinned CPUs;
  - nothing extra on the OE path;
  - it must not take over the MD port that `oec md` binds.

## 2. Architecture

```
 browser ──ssh -L 8080:127.0.0.1:8080 zlab──┐
                                            ▼
 zlab ┌──────────── one container (host network, cpuset 10-11) ─────────────────┐
      │  oe-web: one C++ process, one thread (Asio io_context)                   │
      │   HTTP :8080 on 127.0.0.1 ── serves the built UI (static files)          │
      │   WebSocket /ws ─────────── JSON events ⇄ commands                       │
      │   OE sessions: UDP 10.30.0.2:93NN ⇄ 10.30.0.1:9000  (one per web user)   │
      │   MD tap: AF_PACKET on ens6 + BPF "udp dst port 9100" (read-only)        │
      │   log: oec-format records (oec::Log) → simcheck can check web orders     │
      └──────────────────────────────────────────────────────────────────────────┘
                     │ 10G ens6                          ▲ MD copy (lane 2)
                     ▼                                   │
                  KU5P exchange (0x00100015) ── lane 1 ── K7 trader (bot)
```

Key design choices:
1. **One OE session per web user.** The exchange keys sessions by (lane, source IP, source port), and **cancel needs the owner's user id**.
   - Each web user gets a fixed user id and a fixed source port, 9300 + user id. That stays clear of `oec`'s 9000 + user and the K7's 9200.
   - The exchange's session table has 16 entries and is emptied only by `CLEAR`, so web users are capped at **4** (ids 20–23).
2. **MD by a passive packet tap, not by binding :9100.**
   - Why: the exchange sends one MD copy per lane, and lane 2 goes to zlab :9100, which `oec md` binds during soaks.
   - How: an `AF_PACKET` socket with a kernel BPF filter (`udp dst port 9100`) sees the same datagrams without owning the port, so the web app and `oec md` can run side by side.
   - Cost: the container needs `CAP_NET_RAW`.
   - Dev fallback: `--md bind` takes the port directly; used against `exsim` on the VM.
3. **The gateway holds all state; the browser is a view.** Orders, top of book and session health live in the gateway.
   - A browser that connects or reconnects gets a snapshot, then events.
   - Tabs and users all see the same truth.
   - A gateway restart loses everything, which is in line with "no persistence".
4. **Reference data has its own channel** (user, 2026-12-05). Instruments are no longer hard-coded in the UI or the gateway: see section 5.
5. **Log everything** (the project rule since 2026-11-29). The gateway writes every OE datagram, in and out, through **`oec`'s own logger** (`oec::Log`, same records and format).
   - That way `simcheck` can include web orders in a hardware run.
   - Without it, a soak with web traffic would show exchange activity that no client log accounts for.

## 3. Technology stack (decision)

It follows two things already in the user's repos. In `dzheresc/wealth` (`wms-web` / `wms-bff`), the web UI conventions. In
dromos, the **C++** protocol code (`trading_proto.h` and `order_client/src/common.cpp`, which `oec` already uses on zlab and
`simcheck` already understands).

| Layer | Choice | Why |
|---|---|---|
| **UI** | **React 19 + TypeScript 5.9 + Vite 7, Vitest** (the same pinned versions as `wms-web`) | The user's own front-end stack. The live tables (blotter, top of book) are what React is for. Same tooling, same habits: `tsc` + `vitest` + `vite build` in the image build. |
| UI patterns reused from `wms-web` | `live.ts` (WebSocket with reconnect and backoff, a `connecting / live / offline` state), the CSS-variable theme with light/dark via `prefers-color-scheme`, the "tables become cards below 720 px" adaptive layout, labels in words (`STATUS_LABEL`) | Consistent look and behaviour across the user's apps; proven code. |
| **Shared UI kit** | A small package, **`web_client/ui-kit/`** (`@dromos/ui-kit`, local path dependency): design tokens and base CSS (taken from `wms-web/styles.css`), `live.ts` (WebSocket with reconnect and backoff), tick and decimal formatting, and 4–5 base components (Table that turns into cards below 720 px, Badge, Notice, StatusDot, NumberCell). It's laid out so it can later move to its own repo and be used by `wms-web` too. | The user wants a shared kit but no big investment: **capped at ~2 hours in M2**, extracted from code the UI needs anyway. Not published to a registry and no cross-repo dependency yet. |
| Numbers in the UI | Prices travel as **integer ticks** and are formatted by `tick × 0.01` in integer arithmetic (BigInt where sums are needed, as `wms-web`'s `decimal.ts`). Never floating point. | Exact display; the protocol is integer ticks anyway. |
| **Gateway** | **C++20**, one thread, **Boost.Asio + Boost.Beast** (header-only, Ubuntu 24.04 `libboost-dev` 1.83) for HTTP static files and WebSocket; Asio for the UDP sessions and the `AF_PACKET` tap in the same `io_context` | It reuses dromos code as is: `trading_proto.h` structs, `make_enter` / `make_cancel`, `reason_str`, `fmt_msg`, and **`oec::Log`**, so the log is `simcheck`-ready with no new format. No protocol re-implementation to drift. Beast gives a correct WebSocket/HTTP server without hand-written framing. |
| JSON | **nlohmann/json** (single header, vendored, pinned) | The only other dependency; simple. |
| Build | gateway: CMake in a build stage (`ubuntu:24.04` + g++-14 + libboost-dev, the same base as `hw-cxx:1`); UI: `node:22-alpine` stage (as `wms-web`) | Multi-stage, reproducible, **built on the VM** (build-host rule), moved to zlab with `docker save \| ssh zlab docker load` |
| Runtime image | `ubuntu:24.04` (slim) with the gateway binary + `dist/` | One container, one process. The `wms-web` nginx + BFF pair isn't needed here: the gateway serves the bundle itself. |
| Run | `docker run --network host --cap-add NET_RAW --cpuset-cpus 10-11 --cpuset-mems 0 --read-only -v logs:/logs oe-web:0.4 --http 127.0.0.1:8080` | Host network: the UDP source must be 10.30.0.2 (the exchange answers the request's source IP and port), and the tap needs `ens6`. Pinned away from `oec`'s CPUs. |
| Tests | gateway: unit tests (doctest, vendored single header, or the `order_client/test` style), plus integration against **`exsim`** (the software exchange, `ku5p_exchange/model`) on the VM; UI: Vitest; end to end: **Playwright** (headless Chromium, `mcr.microsoft.com/playwright` image) through the real gateway + `exsim` | Full dev and CI without the lab; hardware only for the final smoke |

Rejected, for the record:
- **Kotlin/Spring BFF like `wms-bff`:** heavy for a single-process UDP gateway, and it would need the protocol and the log format rewritten on the JVM.
- **Python (aiohttp):** quick to write, but a second protocol codec and log writer that could drift from `trading_proto.h`.
- **A hand-written WebSocket server:** framing, the handshake and edge cases cost more than one header-only dependency.
- **A CDN for the UI:** the tunnel may have no internet path, and versions must be pinned.

## 4. Features

### 4.1 MVP (v0.4): the user's four items, plus what they need to be usable

1. **User picker.** On first load, choose one of the web users (ids 20–23). The choice is stored in the tab (`sessionStorage`) and shown in the header. No password: the tunnel is the auth.
2. **Order entry form:**
   - **Fields:** instrument (from reference data: id, name, tick, band), Buy/Sell, qty, limit price, and TIF (DAY / IOC).
   - **Validation** in the UI and again in the gateway, which catches most `'J'` cases before sending:
     - price inside the instrument's band (from reference data; default 100.00–140.95 at tick 0.01);
     - qty 1 to 1,048,575;
     - symbol valid.
   - **Shortcuts:**
     - clicking a bid or ask in the top-of-book panel fills price and side;
     - qty presets;
     - Enter submits.
   - **Feedback:** the new row shows `Pending`, then `Open` or `Rejected: price outside band` (reasons in words).
3. **Orders blotter** for the selected user:
   - **Columns:** time, symbol, side, qty, price, TIF, **status**, filled, leaves, average fill price, order ref, last update, and the gateway round trip (send → 'A'/'J').
   - **Statuses:** `Pending` → `Open` → `Partially filled` → `Filled`, or `Canceled`, `Expired` (IOC remainder), `Killed` (operator CLEAR), `Rejected (reason)`.
   - **Problem statuses:** `No response` (no 'A'/'J' within 1 s) and `Unknown (gap)` (an OE seq gap may have lost an update).
   - **Filters:** All / Open / Done.
   - **Fills** expand under their order: time, qty, price, match id, liquidity Added or Removed.
4. **Cancel:**
   - a button on each open order;
   - **Cancel all** for the user, which sends one `'X'` per open order;
   - the row shows `Cancel pending` until the `'C'` `'U'` or `'J'` arrives.
5. **Top of book, all 4 symbols:**
   - bid qty, bid, ask, ask qty, spread, last trade (price, qty, time), and the age of the last update;
   - cells flash on change.
   - **Freshness:** a symbol shows **stale** after an MD seq gap or an epoch change until its next `'Q'` (protocol.md). The 1 ms snapshot repairs it at once.
6. **Status bar:**
   - the gateway link (`connecting / live / offline`, as `wms-web`);
   - exchange alive: MD snapshots arrive every 1 ms. An OE heartbeat gets no reply, so it can't serve as a ping;
   - MD seq, gaps and epoch, and the OE seq per session.
   - A CLEAR shows as a banner: "exchange cleared (epoch N): open orders killed".

### 4.2 Cheap extras inside v0.4 (pick at review; each about half a day or less)
- **Trades tape:** the last 50 trades from MD `'E'`. Price and qty only, since MD doesn't publish users.
- **Own fills panel:** every fill across the user's orders, with position and P&L per symbol at the last trade.
- **Latency readout:** the gateway's p50/p99 for send → 'A' over the last 100 orders. It shows ~0.6 µs of exchange time against the software round trip.
- **Keyboard trading:** B/S keys, and arrow keys to step the price by a tick.

### 4.3 Planned for v0.5 (user, 2026-12-05)
- **Persistence and recovery:**
  - gateway state (orders, fills, sessions, token counters) survives a restart;
  - a reconnecting gateway recovers the state of open orders.
  - UDP OE has no replay, so this needs a design: a gateway journal, plus a way to query or rebuild order state, e.g. from the exchange's MD L3 and the gateway's own log.
- **Depth book, top 5 levels per side:**
  - MD is L3 (`A`/`E`/`X` per order), but its snapshots carry only the top of book, so a gateway started mid-session can't know the resting orders.
  - v0.5 therefore needs a **book snapshot** (or depth-snapshot) message on MD, or a request/response for it. That's a protocol and RTL change on the exchange, to be designed then.
- These two are designed together, since both are about "state at join time".

### 4.4 Out of scope (v0.4 and v0.5)
- **Other order types:** modify/replace (not in the protocol), market orders, GTC.
- **Admin actions** (CLEAR, halt, band): they stay with `exctl` over PCIe on oldgamer. The app only **shows** halts and CLEARs.
- **Roles or auth beyond the tunnel; charts.** The layout stays adaptive, as `wms-web`, but without phone-specific polish.

## 5. Reference data channel (new, user 2026-12-05)

Instruments come from one source of truth and are distributed over a channel, not compiled into each component.

- **Source (v0.4):** `refdata/instruments.json` at the dromos root, versioned in git.
  - One entry per instrument: `id` (the wire symbol, 0..NSYM-1), `name` (display ticker), `description`, `tick` (price display unit, 0.01), `band_base` (ticks, must match `exctl band`), `band_width` (4096 ticks, the exchange's fixed band), `qty_max` (1,048,575), `status` (`active` / `halted`, informational).
  - A `version` and `as_of` at the top.
  - A JSON Schema in `refdata/instruments.schema.json`, checked in CI.
- **Channel to the browser:**
  - The gateway loads the file at start and serves it as `GET /api/refdata`.
  - It pushes a **`refdata` WebSocket message** (full set + version) on connect, and again whenever the file changes. It watches the file with inotify, and the UI re-renders.
  - Everything the UI shows or validates about instruments (names, ticks, bands, qty limits) comes from this message. Nothing is hard-coded.
- **Other consumers (later, optional):**
  - `oec` could take `--refdata`, so its tick and band defaults come from the same file;
  - an `exctl band --from refdata/instruments.json` helper could keep the exchange's bands in step;
  - neither is required for v0.4.
- **Consistency:**
  - Today the exchange's band is set over PCIe (`exctl`) and isn't readable from zlab.
  - So a mismatch shows up as `'J'` `'P'` rejects. The gateway counts them per instrument and raises a "band mismatch?" notice after 3 in a row.
- **Later:**
  - The natural next step is an exchange-published refdata message on MD (instrument definitions, band, status, sent on change and every N seconds), so refdata becomes part of the feed itself. It's a protocol change, a candidate for v0.5 next to the book snapshot.
  - Halt status would then become live, where today only a `'J'` `'H'` shows it.

## 6. Gateway design details

- **Tokens must be unique per session, across gateway restarts too.** The exchange keeps the session until `CLEAR`, but the gateway forgets it on restart.
  - So the token counter is seeded from the clock, +1 per message, as `oec` does.
  - Every `'X'` gets a new token too.
- **Session start:** a `count = 0` OE datagram creates the session at startup.
- **OE seq tracking per session** (reuses `OeSession::process`: gap / dup / restart detection already exists):
  - on a gap, the affected open orders become `Unknown (gap)`;
  - on an epoch change, open orders become `Killed`. The `'C'` `'K'` cancels normally arrive first.
- **Order state machine:**
  - keyed by token, with a second map from ref to token;
  - it follows protocol.md's rules: `'A'`/`'J'` first, then `'E'`s, then the final `'C'`;
  - responses of **different symbols may interleave** (v0.3), and the state machine is per order, so that's harmless;
  - unit tests cover every transition, plus reorder, gap, duplicate and epoch cases.
- **MD:**
  - parse `'Q'` for the top of book and `'E'` for the tape and last trade;
  - check the datagram seq for gaps, and the epoch;
  - push updates to browsers **at most every 50 ms**, latest value per symbol, so a 20k msg/s soak can't flood the UI.
- **Load during soaks:**
  - The tap sees ~10–20k MD datagrams/s during a 20k soak. The BPF filter drops all other traffic in the kernel, and C++ header parsing at that rate costs a few % of one core.
  - It's still measured in M4. `--md off` exists for latency runs.
- **WebSocket API (JSON)**, frozen first in `web_client/API.md` so the UI and the gateway can be built in parallel:
  - **Server → browser:** `hello` (version, users), `refdata` (instruments, version; section 5), `snapshot` (orders, top of book, health), `order` (full row on every change), `fill`, `tob` (batched), `trade`, `health`, `notice` (CLEAR, gap).
  - **Browser → server:** `select_user`, `new_order {sym, side, qty, px_ticks, tif}`, `cancel {token}`, `cancel_all`.
  - Every command gets an `ack` or an `error {reason}`. The gateway re-validates, so the browser isn't trusted.
- **Config** (CLI / environment):
  - exchange IP and port, the bind IP, the web users with their ports;
  - the refdata file path (section 5);
  - the MD mode (tap/bind/off), the HTTP bind, and the log dir.

## 7. Repository layout (proposed)

```
refdata/
  instruments.json     reference data (section 5)
  instruments.schema.json
web_client/
  README.md            run it: VM dev with exsim; zlab with ssh -L; config; limitations
  PLAN.md              this file
  API.md               the WebSocket contract (M1, first)
  gateway/             C++20: main.cpp, http_ws.cpp (Beast), sessions.cpp, orders.cpp, md_tap.cpp, config.cpp
                       links ../order_client/src/common.cpp + include/trading_proto.h (no copies)
  gateway/third_party/ nlohmann/json.hpp, doctest.h (pinned, single headers)
  gateway/tests/       unit tests; it_exsim.sh (gateway + exsim over loopback, scripted WS client)
  ui-kit/              @dromos/ui-kit: tokens.css, live.ts, format.ts, Table/Badge/Notice/StatusDot/NumberCell (+ tests)
  ui/                  Vite + React + TS (package.json pinned like wms-web), src/{App,Entry,Blotter,Book,Status}.tsx,
                       live.ts, ticks.ts (+ .test.ts)
  e2e/                 Playwright specs + compose for exsim + gateway
  Dockerfile           3 stages: ui build (node:22-alpine) → gateway build (ubuntu:24.04) → runtime
  run_zlab.sh          docker load + run with the pinning/caps above; prints the ssh -L line for the client
```

## 8. Verification plan

1. **Unit tests:**
   - gateway: the order state machine (all transitions, cross-symbol interleave, gap, epoch, duplicate and late responses), the token generator, the JSON API;
   - UI (Vitest): tick formatting and state reducers.
2. **Integration on the VM:** the gateway against `exsim` over loopback, scripted through the WebSocket. Cases:
   - an order rests, gets filled by a second web user, then is canceled;
   - IOC partial fill;
   - every `'J'` reason we can trigger;
   - CLEAR mid-session;
   - `exsim --drop-oe-every N`, to check the gap handling.
3. **End-to-end UI** (Playwright, headless): pick a user, enter, see Open, cancel, see Canceled; the top of book updates; a reconnect restores the snapshot.
4. **Review gate:** a code review, plus mutants on the state machine, per the team's guard-mutant rule.
5. **Hardware smoke on zlab** with the v0.3 flash images, the K7 trader enabled, and `oec flow` + `oec md` running:
   - web orders trade against the flow and the bot;
   - `simcheck` over ex/tr/flow/md **plus the gateway's log** must PASS;
   - the soak's latency must not move: same p50/p99 within noise against a run without the app.
6. **Release v0.4:** the image tarball, a source tag, notes and screenshots.

## 9. Milestones and team (estimates are agent working time)

| # | Milestone | Owner | Estimate |
|---|---|---|---|
| M0 | This plan signed off; open questions answered | user + lead | — |
| M1 | `API.md` frozen; `refdata/instruments.json` + schema. Gateway core: refdata channel, sessions (reusing `OeSession`), state machine, MD in bind mode, WebSocket API, `oec::Log` logging; unit tests + integration against exsim | **web-gw** (new teammate, Opus 5.5 medium) | ~1 day |
| M2 | UI: user picker, entry form, blotter, cancel, top of book, status bar, refdata-driven instruments; `ui-kit` extraction (≤ 2 h); Vitest; Playwright e2e | **web-ui** (new teammate) | ~1 day, in parallel against `API.md` + a stub |
| M3 | MD packet-tap mode, Dockerfile, run_zlab.sh, simcheck over a mixed run | web-gw | ~0.5 day |
| M4 | Review + fixes; hardware smoke on zlab (the lab hosts must be powered on first) | review-am, verif-am | ~0.5 day |
| M5 | v0.4 release (with the user's OK) | lead | ~1 h |

## 10. Risks

| Risk | Mitigation |
|---|---|
| The tap needs `CAP_NET_RAW` + the host network | A prototype on a lab host behind ssh; documented. `--md bind` works whenever `oec md` isn't running. |
| CPU on the tap during 20k soaks disturbs the latency runs | Pin cores 10–11, away from `oec --cpu`; measure in M4; `--md off` |
| Session table (16) fills up | 4 web users max. A CLEAR empties the table. A session that can't be created shows `No response` on the first order. |
| Tokens reused after a gateway restart | Clock-seeded tokens (section 6) |
| Band config doesn't match the exchange | Bands come from config and are shown in the UI. The exchange is authoritative: a `'J'` `'P'` is explained clearly. |
| Lost OE responses (UDP, no replay) | `Unknown (gap)` on the affected orders; the TCP phase fixes it properly |
| `common.cpp` is shaped for the `oec` CLI | Link it as is; if the gateway needs changes there, make them as a small separate PR that `oec` also benefits from (and re-run `order_client/test/regress.sh`) |

## 11. Decisions (user, 2026-12-05)

| Question | Decision |
|---|---|
| Web user ids | Numeric ids are fine: **20–23**, 4 users |
| Instruments | Display names are fine, but **through a reference-data channel** → section 5 (`refdata/instruments.json`, `refdata` WS message, `/api/refdata`); default names `SYM0`–`SYM3` |
| Persistence, recovery, depth | **v0.5**: persistence and recovery, plus a **top-5 depth book** (section 4.3) |
| Shared UI kit | Yes, but small: `web_client/ui-kit/`, capped at ~2 h (section 3) |
| Plan | Published; folder `web_client/` created in dromos |

Still open (decided at review in M2 unless the user says otherwise):
- which extras from 4.2 go into v0.4; the lead's default is the trades tape and the latency readout, the cheapest and most useful;
- the MD tap with `CAP_NET_RAW`; the lead's default is yes.
