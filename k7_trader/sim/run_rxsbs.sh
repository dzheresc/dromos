#!/bin/sh
# tr_rx side by side (review-am, k7-fcsrel): tb_rxsbs.sv runs the base tr_rx (tr_rx_base.v = f3efb3c, before the FCS
# release trim) and ../rtl/tr_rx.v on one random stream (tb_rxrand's generator + back-to-back frames, frames ending on
# the header beats, bad FCS on 1-message frames, rst mid-frame). MODE 0: both readers always ready: entry sequences
# equal, every new entry no later than the base's, every held entry visible only after its frame's good last beat;
# MODE 1: one shared random reader; MODE 2: a slow, bursty reader (buffer full). Default: MODE 0 / 1, SPEC 1 / 0, seeds
# 1..3. MODE 2 (CFGS="2:1 2:0") is equal to the base only for SPEC = 1 with OUTREG = 1 (review-am; SPEC = 0 still
# differs, e.g. at entry 15432: the earlier release frees buffer room earlier); with OUTREG = 0 (the default) the
# buffer also holds one entry fewer before the read side, so a full buffer drops one entry earlier.
#   numactl --cpunodebind=1 --membind=1 sh k7_trader/sim/run_rxsbs.sh      [XDEFS="-d MUT_X"] [SEEDS="1 2 3"]
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
S=$PWD; R=$S/../rtl
T=$(mktemp -d ${TMPDIR:-/tmp}/rxsbs.XXXXXX); cd $T
$V/xvlog -sv ${XDEFS:-} -i $R $S/tb_rxsbs.sv $S/tr_rx_base.v $R/tr_rx.v > xvlog.out 2>&1 || { tail -5 xvlog.out; echo "run_rxsbs: FAIL (xvlog)"; exit 1; }
f=0
for cfg in ${CFGS:-0:1 1:1 0:0 1:0}; do m=${cfg%:*}; sp=${cfg#*:}
  for s in ${SEEDS:-1 2 3}; do
    $V/xelab -debug off -generic_top "SEED=$s" -generic_top "MODE=$m" -generic_top "SPEC=$sp" tb_rxsbs -s t_${s}_${m}_${sp} > xelab.out 2>&1 || { tail -5 xelab.out; echo "run_rxsbs: FAIL (xelab)"; exit 1; }
    rc=0; $V/xsim t_${s}_${m}_${sp} -R > x.out 2>&1 || rc=$?
    if [ $rc -eq 0 ] && grep -q "^TEST PASSED" x.out && ! grep -q "^FAIL\|^TEST FAILED" x.out; then echo "seed $s mode $m spec $sp: PASS"
    else echo "seed $s mode $m spec $sp: FAIL"; grep -m3 "^FAIL" x.out; f=1; fi
  done
done
cd /; rm -rf $T
[ $f -eq 0 ] && echo "run_rxsbs: PASS" || { echo "run_rxsbs: FAIL"; exit 1; }
