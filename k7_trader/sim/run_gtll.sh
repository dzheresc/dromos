#!/bin/sh
# SFP A low-latency GT path (tb_gtll.sv): two eth10g, SFP A in TX/RX buffer bypass, xsim 2024.2.
# Needs the gtx10g, gtx10g_ll and gtx10g_llm output products: vivado -mode batch -nojournal -nolog -source sim/gen_gtx10g.tcl
#   MODE=0|1|2 PH=2 NFR=60 PPM=0 PULL_US=40 TAG=   (work dir gtll_<MODE><TAG>)
#   Run pinned: numactl --cpunodebind=1 --membind=1 sh k7_trader/sim/run_gtll.sh
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
W=gtll_${MODE:-0}${TAG:-}
mkdir -p $W && cd $W
R=../../rtl; E=../../rtl/verilog-ethernet; G=../../ip/gtx10g; L=../../ip/gtx10g_ll; M=../../ip/gtx10g_llm/gtx10g_llm/example_design
D="-d MODE=${MODE:-0} -d PH=${PH:-2} -d NFR=${NFR:-60} -d PPM=${PPM:-0} -d PULL_US=${PULL_US:-40} ${XDEF:-}"
$V/xvlog -sv $D ../tb_gtll.sv ../gtx_bypass_chk.sv $R/eth10g.v $R/gearbox.v $R/rx_lock_wd.v \
  $E/eth_phy_10g.v $E/eth_phy_10g_tx.v $E/eth_phy_10g_rx.v $E/eth_phy_10g_tx_if.v $E/eth_phy_10g_rx_if.v \
  $E/eth_phy_10g_rx_ber_mon.v $E/eth_phy_10g_rx_frame_sync.v $E/eth_phy_10g_rx_watchdog.v \
  $E/xgmii_baser_enc_64.v $E/xgmii_baser_dec_64.v $E/lfsr.v \
  $G/gtx10g.v $G/gtx10g_init.v $G/gtx10g_multi_gt.v $G/gtx10g_gt.v $G/gtx10g/example_design/*.v \
  $R/gtx_ll_lane.v $R/gtx_rx_phalign.v $L/gtx10g_ll_multi_gt.v $L/gtx10g_ll_gt.v \
  $L/gtx10g_ll/example_design/gtx10g_ll_tx_startup_fsm.v $L/gtx10g_ll/example_design/gtx10g_ll_rx_startup_fsm.v \
  $L/gtx10g_ll/example_design/gtx10g_ll_sync_block.v $M/gtx10g_llm_tx_manual_phase_align.v $M/gtx10g_llm_tx_startup_fsm.v \
  $M/gtx10g_llm_sync_block.v $M/gtx10g_llm_sync_pulse.v \
  $V/../data/verilog/src/glbl.v > xvlog.log 2>&1 || { grep -E "ERROR" xvlog.log | head; exit 1; }
$V/xelab -debug off -L unisims_ver -L secureip tb_gtll glbl -s snap > xelab.log 2>&1 || { grep -E "ERROR" xelab.log | head; exit 1; }
$V/xsim snap -R > xsim.log 2>&1 || true
grep -E "^phase|^ALL|^end 0|ERR|PASS|FAIL|locked and aligned|soft reset|pull " xsim.log | head -60
grep -q "^PASS" xsim.log
