# GT/PCS latency (tx-k7-gtlat): WIP, paused 2026-12-01

Paused by the lead (usage budget). No design change; only an unfinished bench.
`sim/tb_gtlat.sv` + `sim/run_gtlat.sh`: two production eth10g instances, SFP A/B cross-wired, status_vio stubbed,
POR shortened by forcing por_cnt. Not yet run to completion: the first run hit a 32-bit delay overflow in the
timeout (fixed: 64'd3_000_000_000), the rerun was stopped at the pause. No K7 numbers yet.
Candidates: GTX TX buffer bypass (TXUSRCLK is already refclk-derived through an MMCM), RX buffer bypass, and the
fabric RX gearbox (3-word window + 2 extraction stages) vs the GTX internal 64B66B gearbox. Any change to the
gated TX PCS clock changes the trader clock (verif C3): agree the scale with verif first.
