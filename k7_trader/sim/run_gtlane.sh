#!/bin/sh
# gtx_ll_lane alone (tb_gtlane.sv): serial loopback, QPLL speedup, FSM trace, GT-pin protocol check, verdict.
# Needs the gtx10g_ll and gtx10g_llm output products (sim/gen_gtx10g.tcl).
#   T_US=250 SOFT_US=60 NAL=3 TAG=   [XDEF='-d DV0' | '-d MUT_A' | '-d MUT_B']   (work dir gtlane<TAG>)
#   numactl --cpunodebind=0 --membind=0 sh k7_trader/sim/run_gtlane.sh
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
W=gtlane${TAG:-}
mkdir -p $W && cd $W
R=../../rtl; L=../../ip/gtx10g_ll; M=../../ip/gtx10g_llm/gtx10g_llm/example_design
D="-d T_US=${T_US:-250} -d NAL=${NAL:-1} ${SOFT_US:+-d SOFT_US=$SOFT_US} ${XDEF:-}"
$V/xvlog -sv $D ../tb_gtlane.sv ../gtx_bypass_chk.sv $R/eth10g.v $R/gtx_ll_lane.v $R/gtx_rx_phalign.v \
  $L/gtx10g_ll_multi_gt.v $L/gtx10g_ll_gt.v $L/gtx10g_ll/example_design/gtx10g_ll_rx_startup_fsm.v \
  $L/gtx10g_ll/example_design/gtx10g_ll_sync_block.v $M/gtx10g_llm_tx_manual_phase_align.v $M/gtx10g_llm_tx_startup_fsm.v \
  $M/gtx10g_llm_sync_block.v $M/gtx10g_llm_sync_pulse.v $V/../data/verilog/src/glbl.v > xvlog.log 2>&1 || { grep ERROR xvlog.log | head; exit 1; }
$V/xelab -debug off -L unisims_ver -L secureip tb_gtlane glbl -s snap > xelab.log 2>&1 || { grep ERROR xelab.log | head; exit 1; }
$V/xsim snap -R > xsim.log 2>&1 || true
grep -E "^ERR|^END|^PASS|^FAIL" xsim.log
grep -q "^PASS" xsim.log
