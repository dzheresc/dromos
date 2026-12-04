#!/bin/sh
# GTX core latency bench (tb_gtcore.sv), xsim 2024.2. Buffered: the gtx10g output products in ip/gtx10g
# (sim/gen_gtx10g.tcl). BYP=1 (auto phase alignment) / BYP=2 (manual): GTDIR = output products of a wizard
# run with txbuf_en/rxbuf_en false (1 lane for auto; any lane count for manual: the FSMs run with 1 lane).
#   numactl --cpunodebind=1 --membind=1 sh k7_trader/sim/run_gtcore.sh       [BYP=1|2 GTDIR=... NLOCK=4 NMK=50 XDEF='-d BUF_RX' TAG=_x]
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
G=$(cd ${GTDIR:-../ip/gtx10g} && pwd)
W=gtcore_${BYP:-0}${TAG:-}
mkdir -p $W && cd $W
D="-d NLOCK=${NLOCK:-4} -d NMK=${NMK:-50} ${XDEF:-}"
X=""
E=$G/gtx10g/example_design
case "${BYP:-0}" in
  1) D="$D -d BYP"; X="$E/gtx10g_auto_phase_align.v $E/gtx10g_sync_block.v" ;;
  2) D="$D -d BYP -d MAN"; X="$E/gtx10g_tx_manual_phase_align.v $E/gtx10g_rx_manual_phase_align.v $E/gtx10g_sync_block.v $E/gtx10g_sync_pulse.v" ;;
esac
$V/xvlog -sv $D ../tb_gtcore.sv ../../rtl/eth10g.v $G/gtx10g_gt.v $X $V/../data/verilog/src/glbl.v > xvlog.log 2>&1 || { tail -20 xvlog.log; exit 1; }
$V/xelab -debug off -L unisims_ver -L secureip tb_gtcore glbl -s snap > xelab.log 2>&1 || { tail -20 xelab.log; exit 1; }
$V/xsim snap -R > xsim.log 2>&1 || true
grep -E "^lock|ERR|ALL|DONE|FAIL" xsim.log
grep -q "^DONE" xsim.log
