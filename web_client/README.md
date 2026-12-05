# web_client: order-entry web app (dromos v0.4)

A browser front end for the dromos exchange: enter orders, follow their status, cancel them, and watch the top of book.
It is a prototype (no persistence) and runs in one Docker container on zlab, reached through `ssh -L`.

**Status: planning.** No code yet. The plan, with the stack decisions, features, milestones and the user's decisions, is in
[PLAN.md](PLAN.md). Work starts in the week of 2026-12-07.

| Piece | What | Where (planned) |
|---|---|---|
| Gateway | C++20, Boost.Beast/Asio. Serves the UI and a WebSocket, holds one OE UDP session per web user, taps MD on `ens6`, logs through `oec::Log` | `gateway/` |
| UI | React 19 + TypeScript + Vite (as `wms-web` in dzheresc/wealth) | `ui/` |
| UI kit | Shared tokens, the live WebSocket client, formatting and base components | `ui-kit/` |
| Reference data | Instruments (names, tick, band), served to the UI over the gateway | `../refdata/instruments.json` |
| End-to-end tests | Playwright against the gateway + `exsim` | `e2e/` |

How it will be used, once built:

```sh
# on your machine: tunnel to the gateway on zlab, then open http://localhost:8080
ssh -L 8080:127.0.0.1:8080 zlab
```
