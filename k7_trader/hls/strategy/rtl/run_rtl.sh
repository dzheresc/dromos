#!/bin/sh
# Deployed-RTL check: the ap_ctrl_none csynth output (../work/hls/syn/verilog) against the model's vectors, in two
# modes: isolated events, then stress (back to back, random orders/log backpressure, prm + in valid together).
# Run from the strategy folder via ./run.sh rtl (it makes the vectors and calls this in Docker, xsim needs gcc).
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
$V/xvlog -sv tb_rtl.sv ../work/hls/syn/verilog/*.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/xelab -debug off tb_rtl -s tb_rtl > xelab.out 2>&1 || { cat xelab.out; exit 1; }
fail=0
for mode in isolated stress; do
  args="-testplusarg vec=vectors.txt"; [ $mode = stress ] && args="-testplusarg stress -testplusarg seed=${SEED:-7} -testplusarg vec=vectors_stress.txt"
  rc=0; $V/xsim tb_rtl -R $args > xsim_$mode.out 2>&1 || rc=$?
  grep -E "MISMATCH|PASS|FAIL|input:|^LAT|^OCC" xsim_$mode.out | head -12 || true
  if [ $rc -eq 0 ] && grep -q "^PASS" xsim_$mode.out && ! grep -q "MISMATCH\|^FAIL" xsim_$mode.out; then echo "rtl $mode: PASS"
  else echo "rtl $mode: FAIL"; fail=1; fi
done
[ $fail -eq 0 ] && echo "rtl: PASS" || { echo "rtl: FAIL"; exit 1; }
