#!/bin/sh
# Engine-only latency bench on the csynth RTL (run ../run.sh csynth first). Native xsim (the VM has gcc).
# Usage: [WORK=../work] sh run_lat.sh
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
H=${WORK:-../work}/hls/syn/verilog
D=$(mktemp -d ${TMPDIR:-/tmp}/melat.XXXXXX)
cp tb_me_lat.sv $H/*.v $D/; cp $H/*.dat $D/ 2>/dev/null || true
cd $D
$V/xvlog -sv $XD *.v tb_me_lat.sv > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/xelab -debug off tb_me_lat -s tb > xelab.out 2>&1 || { cat xelab.out; exit 1; }
$V/xsim tb -R $XA > xsim.out 2>&1
grep -E "^(LAT|FSM|BURST|DONE|ERROR|FATAL)" xsim.out
cd /; rm -rf $D
