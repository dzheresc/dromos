#!/bin/bash
# Regression of the hand-written RTL core against the model's vectors (tb_rtl.sv): seeds 1..5, now ~2^60, every
# 'Q' fires (ST_QLAT), each in isolated + stress (30 % random backpressure) + stress with +longbp (orders / log
# TREADY low for 50..800 cycles). Vectors from the C TB (bundled clang). Usage: [DEFS=-d MUT_X] rtl/regress_hand.sh
cd "$(dirname "$0")/.."
B=/opt/Xilinx/Vitis/2024.2/bin; export LC_ALL=en_US.UTF-8
P="numactl --cpunodebind=${NODE:-0} --membind=${NODE:-0}"
D=$(mktemp -d ${TMPDIR:-/tmp}/rhreg.XXXXXX)
vec() {  # vec NAME env...
  env "${@:2}" ST_N=${N:-20000} ST_VEC=$D/$1.iso $P $B/vitis-run --mode hls --csim --config hls_config.cfg --work_dir work_vec_$1 > $D/$1.csim1 2>&1
  env "${@:2}" ST_N=${N:-20000} ST_BURST=1 ST_VEC=$D/$1.str $P $B/vitis-run --mode hls --csim --config hls_config.cfg --work_dir work_vec_$1 > $D/$1.csim2 2>&1
}
fail=0
for c in "s1 ST_SEED=1" "s2 ST_SEED=2" "s3 ST_SEED=3" "s4 ST_SEED=4" "s5 ST_SEED=5" "now60 ST_SEED=7 ST_NOW0=0x1000000000000000" "qlat ST_SEED=9 ST_QLAT=1" "tokwrap ST_SEED=11 ST_QLAT=1 ST_TOK0=0xFFFFFFFE"; do
  set -- $c; n=$1; shift
  [ -f $D/$n.iso ] || vec $n "$@"
  for x in "" "-testplusarg longbp"; do
    r=$(VEC=$D/$n.iso VECS=$D/$n.str XARGS="$x" SEED=$((RANDOM % 1000 + 1)) $P sh rtl/run_rtl_hand.sh 2>&1)
    l=$(echo "$r" | grep -E '^rtl (isolated|stress):' | tr '\n' ' ')
    # both result lines must be there: a missing one (compile error, crash) is ERROR, not a silent FAIL
    if [ $(echo "$r" | grep -cE '^rtl (isolated|stress):') -ne 2 ]; then l="ERROR: result lines missing"; fi
    echo "$n ${x:+longbp }: $l"
    echo "$r" | grep -q "rtl-hand: PASS" || fail=1
  done
done
rm -rf $D work_vec_*
[ $fail -eq 0 ] && echo "regress_hand: PASS" || echo "regress_hand: FAIL (see ERROR / FAIL lines)"
