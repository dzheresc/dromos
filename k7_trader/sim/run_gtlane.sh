#!/bin/sh
# gtx_ll_lane alone (tb_gtlane.sv): RX alignment regression (bring-up, NSOFT soft resets, RX-only reset with TX up,
# aligner restart with RXPHALIGNDONE high), GT-pin protocol, stale done, verdict. ~30-40 min.
# Needs the gtx10g_ll output products (sim/gen_gtx10g.tcl).
#   NSOFT=5 TAG=   [XDEF='-d MUT_A' | '-d MUT_B']   (work dir gtlane<TAG>)
#   numactl --cpunodebind=0 --membind=0 sh k7_trader/sim/run_gtlane.sh
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
W=gtlane${TAG:-}
mkdir -p $W && cd $W
R=../../rtl; L=../../ip/gtx10g_ll
$V/xvlog -sv -d NSOFT=${NSOFT:-5} ${XDEF:-} ../tb_gtlane.sv ../gtx_bypass_chk.sv $R/eth10g.v $R/gtx_ll_lane.v $R/gtx_rx_phalign.v \
  $L/gtx10g_ll_multi_gt.v $L/gtx10g_ll_gt.v $L/gtx10g_ll/example_design/gtx10g_ll_rx_startup_fsm.v \
  $L/gtx10g_ll/example_design/gtx10g_ll_tx_startup_fsm.v $L/gtx10g_ll/example_design/gtx10g_ll_sync_block.v \
  $V/../data/verilog/src/glbl.v > xvlog.log 2>&1 || { grep ERROR xvlog.log | head; exit 1; }
$V/xelab -debug off -L unisims_ver -L secureip tb_gtlane glbl -s snap > xelab.log 2>&1 || { grep ERROR xelab.log | head; exit 1; }
$V/xsim snap -R > xsim.log 2>&1 || true
grep -E "^ERR|^STEP|^END|^PASS|^FAIL" xsim.log
grep -q "^PASS" xsim.log
