#!/bin/bash
# hls-profile experiment: exp.sh NAME "-DME_X_A -DME_X_B" [csim N]
# Builds exp_NAME.cfg (hls_config.cfg + syn.cflags), C-sim (ME_N, default 30000, seed 1, golden model + ref_lite),
# csynth, then the engine-only latency bench on the result. Pinned to NODE (default 0).
set -e
cd "$(dirname "$0")/.."
NAME=$1; DEFS=$2; N=${3:-30000}
B=/opt/Xilinx/Vitis/2024.2/bin
P="numactl --cpunodebind=${NODE:-0} --membind=${NODE:-0}"
export LC_ALL=en_US.UTF-8
CFG=exp_$NAME.cfg
{ sed '/^syn.cflags/d' hls_config.cfg; echo "syn.cflags=$DEFS"; } > $CFG
# syn.cflags must sit in [hls]: append works because [hls] is the last section
OUT=lat/out_$NAME; mkdir -p $OUT
if [ "$N" != 0 ]; then
  ME_N=$N ME_SEED=1 $P $B/vitis-run --mode hls --csim --config $CFG --work_dir work_exp_$NAME > $OUT/csim.log 2>&1 && echo "$NAME csim: PASS" || { echo "$NAME csim: FAIL"; tail -n 30 $OUT/csim.log; exit 1; }
  grep -E "PASS|FAIL|mismatch" $OUT/csim.log | grep -v "^INFO" | tail -n 3
fi
$P $B/v++ -c --mode hls --config $CFG --work_dir work_exp_$NAME > $OUT/csynth.log 2>&1 || { echo "$NAME csynth: FAIL"; tail -n 30 $OUT/csynth.log; exit 1; }
grep -E "Estimated Fmax" $OUT/csynth.log
sed -n '/+ match_engine  /p' work_exp_$NAME/hls/syn/report/csynth.rpt | head -1
XD="$XD" WORK=../work_exp_$NAME TMPDIR=${TMPDIR:-/tmp} XA="-testplusarg TRACE" sh lat/run_lat.sh > $OUT/lat.txt
grep -E "^(LAT|BURST)" $OUT/lat.txt
