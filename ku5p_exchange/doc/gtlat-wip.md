# GT/PCS latency (tx-ex-gtlat): WIP, paused 2026-12-01

Paused by the lead (usage budget). Nothing in the design changed yet; only the bench is committed.

Bench: `sim/tb_gtlat.sv` + `sim/run_gtlat.sh` (xsim, GTYE4 model). Two wizard lanes cross-wired serially, the
production eth_phy_10g settings, frames timed XGMII TX /S/ -> far-end XGMII RX /S/, payload checked.
`sim/gen_gtlat_ip.tcl` makes the variant wizards (into sim/gtlat_ip, not committed).

Measured (sim, no cable, one direction, 50 frames, 0 errors, constant):
| config | XGMII -> XGMII |
|---|---|
| PCS only (eth_phy_10g TX + RX, serdes wired across) | 44.8 ns |
| today: 64B66B_ASYNC gearbox, TX FIFO, RX elastic buffer (gty10g_full) | 171.2 ns |
| 64B66B sync gearbox, TX + RX buffer bypass, RXOUTCLKPMA (gty10g_ll), PCS on BUFGCE-gated USRCLK2 | 101.4 ns |
So about 70 ns saved per direction per GTY end (the GT share drops from ~126 to ~57 ns).
The wizard only offers the sync gearbox with a 4-byte internal width and with TX and RX both sync
(set in one set_property -dict); mixed TX async / RX sync is not offered.

Plan (not started):
- gen_ip.tcl: gty10g_full/_ch as gty10g_ll (64-bit user, 4-byte internal, TX/RX 64B66B, buffers bypassed).
- qsfp10g.v lane: TXSEQUENCE 0..32 counter on TXUSRCLK2 (pause at 32); lane TX PCS/MAC clock = BUFGCE of
  TXUSRCLK2 gated at the edge ending seq 32; RX PCS clock = BUFGCE of RXUSRCLK2 with CE = RXDATAVALID[0];
  PCS resets wait for buffbypass done; buffbypass errors replace stat[31:28] (the async datavalid flag).
- Proposed, NOT agreed with rtl (no reply before the pause): lane_txclk / link_port clocks become the gated
  161.13 MHz (156.25 M edges/s), so link_port/MAC/aux must close at 6.206 ns. Nothing depends on it.
- Still to prove in sim: rx_lock_wd datapath resets and GT resets rerun the bypass alignment (verif C4),
  latency the same after every relock (C6), +/-200 ppm (C1, bench has PPM), recovered-clock stop (C5).
