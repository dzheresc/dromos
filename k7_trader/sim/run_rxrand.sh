#!/bin/sh
# tr_rx random bench with a slow reader (tb_rxrand.sv), xsim 2024.2: run_rxrand.sh [seeds] (default 1 2 3).
# Work folder rxrand_work/. PASS only if every seed passes.
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
R=../../rtl
mkdir -p rxrand_work && cd rxrand_work
$V/xvlog -sv ${XDEFS:-} -i $R ../tb_rxrand.sv $R/tr_rx.v > xvlog.out 2>&1 || { tail -5 xvlog.out; echo "run_rxrand: FAIL (xvlog)"; exit 1; }
f=0
for s in ${*:-1 2 3}; do
  $V/xelab -debug off -generic_top "SEED=$s" tb_rxrand -s tb_rxrand_$s > xelab.out 2>&1 || { tail -5 xelab.out; echo "run_rxrand: FAIL (xelab)"; exit 1; }
  rc=0; $V/xsim tb_rxrand_$s -R > xsim_$s.out 2>&1 || rc=$?
  grep -m4 -E "^(FAIL|seed)" xsim_$s.out
  if [ $rc -eq 0 ] && grep -q "TEST PASSED" xsim_$s.out && ! grep -q "^FAIL" xsim_$s.out; then :; else f=1; fi
done
[ $f -eq 0 ] && echo "run_rxrand: PASS" || { echo "run_rxrand: FAIL"; exit 1; }
