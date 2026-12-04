#!/bin/bash
# Mutant table for tr_strat_core: each MUT_* define against (a) tb_rtl.sv on seed-1 model vectors (isolated, and
# stress with +longbp), (b) tb_sbs.sv (side by side with the HLS core, n=2000 per phase, all 7 phases incl. the
# mid-stream resets and the log FIFO limit) and (c) a short tb_sbs +freeclk run (white-box now-latch check). A mutant is caught if
# either FAILs. Usage: rtl/mutants_hand.sh [MUT_A MUT_B ...]   (default: every MUT_* in tr_strat_core.v); J=jobs
cd "$(dirname "$0")/.."
B=/opt/Xilinx/Vitis/2024.2/bin; export LC_ALL=en_US.UTF-8
P="numactl --cpunodebind=${NODE:-0} --membind=${NODE:-0}"
D=$(mktemp -d ${TMPDIR:-/tmp}/mut.XXXXXX)
ST_N=20000 ST_SEED=1 ST_VEC=$D/v.iso $P $B/vitis-run --mode hls --csim --config hls_config.cfg --work_dir work_vec_mut > /dev/null 2>&1
ST_N=20000 ST_SEED=1 ST_BURST=1 ST_VEC=$D/v.str $P $B/vitis-run --mode hls --csim --config hls_config.cfg --work_dir work_vec_mut > /dev/null 2>&1
rm -rf work_vec_mut
MUTS=${*:-$(grep -o "MUT_[A-Z0-9_]*" ../../rtl/tr_strat_core.v | sort -u)}
one() {
  m=$1
  a=$(DEFS="-d $m" VEC=$D/v.iso VECS=$D/v.str XARGS="-testplusarg longbp" $P sh rtl/run_rtl_hand.sh 2>&1 | grep -E "^rtl (isolated|stress):" | sed 's/rtl //' | tr '\n' ' ')
  b=$(DEFS="-d $m" ARGS="-testplusarg n=2000" LINES=1000000 $P sh rtl/run_sbs.sh 2>&1 | grep -E "^(PASS|FAIL)" | cut -c1-40)
  # white-box checks on a free-running clock (the now latch: MUT_NOW_LATE is invisible with per-event time)
  c=$(DEFS="-d $m" ARGS="-testplusarg n=300 -testplusarg freeclk=6 -testplusarg ph=1" LINES=1000000 $P sh rtl/run_sbs.sh 2>&1 | grep -E "^(PASS|FAIL)" | cut -c1-12)
  b="$b / freeclk: $c"
  # a run that printed no result lines (compile error, crash, timeout) is ERROR, never CAUGHT / SURVIVED
  if ! echo "$a" | grep -q "isolated:" || ! echo "$a" | grep -q "stress:" || ! echo "$b" | grep -qE "^(PASS|FAIL).*freeclk: (PASS|FAIL)"; then v=ERROR
  else case "$a $b" in *FAIL*) v=CAUGHT ;; *) v=SURVIVED ;; esac; fi
  printf "%-18s %-8s tb_rtl: %s| sbs: %s\n" $m $v "$a" "$b"
}
export -f one; export D P
printf "%s\n" $MUTS | xargs -P ${J:-6} -I{} bash -c 'one {}' | sort
rm -rf $D
