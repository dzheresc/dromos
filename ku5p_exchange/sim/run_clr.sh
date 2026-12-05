#!/bin/sh
# CLEAR / snapshot with live traffic on the real engines (doc/symeng.md): tb_clr per scenario (SCENS, default 0 1 2:
# CLEAR mid-traffic, engine 1's book empty at the CLEAR, CLEAR just before a snapshot) with NENG=1 (reference dumps,
# made once: clr_n1_s<N>.txt; CLR_REDO_N1=1 remakes them) and NENG=2 (clr_n2_s<N>.txt, XDEFS for mutants), then
# clr_compare.py per scenario. Prints run_clr: PASS / FAIL.
cd "$(dirname "$0")"
f=0
for sc in ${SCENS:-0 1 2}; do
  echo "== scenario $sc"
  if [ ! -s clr_n1_s$sc.txt ] || [ -n "$CLR_REDO_N1" ]; then
    NENG=1 CLR_DUMP=$PWD/clr_n1_s$sc.txt XDEFS= XSIM_ARGS="-testplusarg SCEN=$sc" sh ./run_sim.sh tb_clr > clr_n1_s$sc.log 2>&1 \
      || { tail -3 clr_n1_s$sc.log; grep -E "^FAIL" tb_clr.xsim.out | head -3; echo "run_clr: FAIL (NENG=1 run, scenario $sc)"; exit 1; }
  fi
  NENG=2 CLR_DUMP=$PWD/clr_n2_s$sc.txt XSIM_ARGS="-testplusarg SCEN=$sc" sh ./run_sim.sh tb_clr > clr_n2_s$sc.log 2>&1 || f=1
  grep -E "^(scenario|CLEAR-done record|FAIL)" tb_clr.xsim.out | head -5
  python3 clr_compare.py clr_n1_s$sc.txt clr_n2_s$sc.txt || f=1
done
[ $f -eq 0 ] && echo "run_clr: PASS" || { echo "run_clr: FAIL"; exit 1; }
