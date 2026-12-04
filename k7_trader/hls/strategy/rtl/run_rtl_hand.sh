#!/bin/sh
# tb_rtl.sv on the hand-written RTL core (k7_trader/rtl/tr_strat_core.v, through strategy_rtl_tbw.v) instead of the
# HLS csynth output: the same vectors (C TB / model), isolated and stress. Native xsim (the VM has gcc).
# Usage (from hls/strategy): ST_N=20000 ST_VEC=$PWD/rtl/vectors.txt ./run.sh csim; ...; sh rtl/run_rtl_hand.sh
#   env: DEFS="-d MUT_X" (mutants), VEC / VECS (vector files, default rtl/vectors.txt, rtl/vectors_stress.txt),
#        XARGS (extra xsim plusargs for the stress run, e.g. -testplusarg longbp)
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
S=$PWD
T=$(mktemp -d ${TMPDIR:-/tmp}/rtlhand.XXXXXX); cd $T
# tb_rtl keeps the file name in 64 characters: local copies
cp ${VEC:-$S/vectors.txt} v_iso.txt; cp ${VECS:-$S/vectors_stress.txt} v_str.txt
$V/xvlog -sv -d HAND $DEFS $S/tb_rtl.sv $S/strategy_rtl_tbw.v $S/../../../rtl/tr_strat_core.v > xvlog.out 2>&1 || { cat xvlog.out; exit 1; }
$V/xelab -debug off tb_rtl -s tb_rtl > xelab.out 2>&1 || { cat xelab.out; exit 1; }
fail=0
for mode in isolated stress; do
  args="-testplusarg vec=v_iso.txt"
  [ $mode = stress ] && args="-testplusarg stress -testplusarg seed=${SEED:-7} -testplusarg vec=v_str.txt $XARGS"
  rc=0; $V/xsim tb_rtl -R $args > xsim_$mode.out 2>&1 || rc=$?
  grep -E "MISMATCH|^PASS|^FAIL|^LAT|^OCC" xsim_$mode.out | head -12 || true
  if [ $rc -eq 0 ] && grep -q "^PASS" xsim_$mode.out && ! grep -q "MISMATCH\|^FAIL" xsim_$mode.out; then echo "rtl $mode: PASS"
  else echo "rtl $mode: FAIL"; fail=1; fi
done
cd /; rm -rf $T
[ $fail -eq 0 ] && echo "rtl-hand: PASS" || { echo "rtl-hand: FAIL"; exit 1; }
