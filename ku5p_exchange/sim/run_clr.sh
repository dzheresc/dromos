#!/bin/sh
# CLEAR / snapshot on the real engines (doc/symeng.md), NENG=1 against NENG=2 on the same stimulus (tb_clr), per mode
# and scenario, then clr_compare.py:
#   MODES (default "quiet live"):
#     quiet: inputs held around the CLEAR (until its backlog has drained) and each snapshot; byte-for-byte compare;
#     live: traffic through the CLEAR; hard checks (CLEAR datagrams, per-token epoch membership, counts, seqs), per-symbol
#       MD only where the input order matches (clr_compare --live);
#   SCENS (default "0 1 2"): CLEAR mid-traffic, engine 1's book empty at the CLEAR, CLEAR just before a snapshot.
# Each (mode, scenario) runs in its own copy (../clrrun_<mode>_<s>/, beside sim/: sim files + its dumps), in parallel.
# XDEFS applies to the NENG=2 runs only (mutants). Prints run_clr: PASS / FAIL.
cd "$(dirname "$0")"

pids=""
for md in ${MODES:-quiet live}; do
  for sc in ${SCENS:-0 1 2}; do
    d=../clrrun_${md}_$sc; rm -rf $d; mkdir -p $d
    cp *.sv *.v *.sh *.cpp *.py $d/ 2>/dev/null
    Q=""; [ $md = quiet ] && Q="-testplusarg QUIET"; L=""; [ $md = live ] && L="--live"
    ( cd $d
      NENG=1 CLR_DUMP=$PWD/n1.txt XSIM_ARGS="-testplusarg SCEN=$sc $Q" XDEFS= sh ./run_sim.sh tb_clr > n1.log 2>&1; cp tb_clr.xsim.out n1.xsim.out
      NENG=2 CLR_DUMP=$PWD/n2.txt XSIM_ARGS="-testplusarg SCEN=$sc $Q" sh ./run_sim.sh tb_clr > n2.log 2>&1; cp tb_clr.xsim.out n2.xsim.out
      python3 clr_compare.py $L n1.txt n2.txt > cmp.log 2>&1
      r=PASS
      grep -q "run_sim: PASS" n1.log && grep -q "run_sim: PASS" n2.log && grep -q "^PASS clr_compare" cmp.log || r=FAIL
      echo "$r" > result ) &
    pids="$pids $!"
  done
done
wait $pids
f=0
for md in ${MODES:-quiet live}; do
  for sc in ${SCENS:-0 1 2}; do
    d=../clrrun_${md}_$sc
    echo "== $md scenario $sc: $(cat $d/result 2>/dev/null || echo FAIL)"
    grep -hE "^(quiesced|live) scenario|^CLEAR-done record|^FAIL" $d/n1.xsim.out $d/n2.xsim.out 2>/dev/null | head -6
    grep -E "^(mode|CLEAR MD|OE 'C'|per-symbol|snapshots|FAIL|PASS)|input order differs" $d/cmp.log | head -12
    [ "$(cat $d/result 2>/dev/null)" = PASS ] || f=1
  done
done
[ $f -eq 0 ] && echo "run_clr: PASS" || { echo "run_clr: FAIL"; exit 1; }
