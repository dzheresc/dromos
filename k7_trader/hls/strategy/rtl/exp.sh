#!/bin/bash
# hls-profile experiment for the strategy core: exp.sh NAME "-DST_X_A ..." [csim N]
# exp_NAME.cfg = hls_config.cfg + syn.cflags; C-sim (ST_N, seed 1) vs the model; csynth; the deployed-RTL check
# (rtl/tb_rtl.sv isolated + stress, native xsim) with its LAT line; then the shell t2t probe (sim/tb_t2t_probe.sv).
set -e
cd "$(dirname "$0")/.."
NAME=$1; DEFS=$2; N=${3:-30000}
B=/opt/Xilinx/Vitis/2024.2/bin
P="numactl --cpunodebind=${NODE:-0} --membind=${NODE:-0}"
export LC_ALL=en_US.UTF-8
CFG=exp_$NAME.cfg; W=work_exp_$NAME
{ sed '/^syn.cflags/d' hls_config.cfg; echo "syn.cflags=$DEFS"; } > $CFG
OUT=rtl/out_$NAME; mkdir -p $OUT
ST_N=$N ST_SEED=1 $P $B/vitis-run --mode hls --csim --config $CFG --work_dir $W > $OUT/csim.log 2>&1 && echo "$NAME csim: PASS" || { echo "$NAME csim: FAIL"; tail -n 30 $OUT/csim.log; exit 1; }
$P $B/v++ -c --mode hls --config $CFG --work_dir $W > $OUT/csynth.log 2>&1 || { echo "$NAME csynth: FAIL"; tail -n 30 $OUT/csynth.log; exit 1; }
grep -E "Estimated Fmax" $OUT/csynth.log; sed -n '/^ *|+ strategy/p' $W/hls/syn/report/csynth.rpt
# deployed-RTL check: vectors from C-sim (same macros), then tb_rtl on this RTL
D=$(mktemp -d ${TMPDIR:-/tmp}/strtl.XXXXXX); cp rtl/tb_rtl.sv $D/
ST_N=20000 ST_VEC=$D/vectors.txt $P $B/vitis-run --mode hls --csim --config $CFG --work_dir $W > $OUT/vec1.log 2>&1
ST_N=20000 ST_SEED=5 ST_BURST=1 ST_VEC=$D/vectors_stress.txt $P $B/vitis-run --mode hls --csim --config $CFG --work_dir $W > $OUT/vec2.log 2>&1
cp $W/hls/syn/verilog/*.v $D/
( cd $D && V=/opt/Xilinx/Vivado/2024.2/bin && $V/xvlog -sv tb_rtl.sv *.v > xvlog.out 2>&1 && $V/xelab -debug off tb_rtl -s tb_rtl > xelab.out 2>&1 || { cat xvlog.out xelab.out | tail -n 20; exit 1; }
  for mode in isolated stress; do
    args="-testplusarg vec=vectors.txt"; [ $mode = stress ] && args="-testplusarg stress -testplusarg seed=7 -testplusarg vec=vectors_stress.txt"
    rc=0; $P $V/xsim tb_rtl -R $args > xsim_$mode.out 2>&1 || rc=$?
    grep -E "MISMATCH|^PASS|^FAIL|^LAT" xsim_$mode.out | head -5 | sed "s/^/rtl $mode: /"
  done ) | tee $OUT/rtl.txt
rm -rf $D
(cd ../../sim && HW=../hls/strategy/$W $P sh run_t2t_probe.sh hls) > $OUT/t2t.txt 2>&1 || true
grep -E "^(T2T|PASS|FAIL|run_t2t)" $OUT/t2t.txt
