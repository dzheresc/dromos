#!/bin/sh
# Side by side (tb_sbs.sv): the HLS core's csynth RTL (../work/hls/syn/verilog, run ../run.sh csynth first) and the
# RTL core on one event stream. Usage: [DEFS="-d MUT_X"] [ARGS="-testplusarg n=4000 -testplusarg seed=3"] sh run_sbs.sh
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
S=$PWD
T=$(mktemp -d ${TMPDIR:-/tmp}/sbs.XXXXXX); cd $T
$V/xvlog -sv $DEFS $S/tb_sbs.sv $S/../work/hls/syn/verilog/*.v $S/../../../rtl/tr_strat_core.v > xvlog.out 2>&1 || { grep -E "ERROR" xvlog.out | head; exit 1; }
$V/xelab -debug off tb_sbs -s tb_sbs > xelab.out 2>&1 || { grep -E "ERROR" xelab.out | head; exit 1; }
rc=0; $V/xsim tb_sbs -R $ARGS > xsim.out 2>&1 || rc=$?
grep -E "MISMATCH|^PASS|^FAIL|^PHASE|^RESET|^decisions|^FREECLK|ERROR|Fatal" xsim.out | head -${LINES:-30}
cd /; rm -rf $T
