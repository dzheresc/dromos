#!/bin/sh
# CLEAR / snapshot with live traffic on the real engines (doc/symeng.md): tb_clr with NENG=1 (the reference dump,
# made once: clr_n1.txt) and NENG=2 (clr_n2.txt, XDEFS for mutants), then clr_compare.py. Prints run_clr: PASS / FAIL.
cd "$(dirname "$0")"
f=0
if [ ! -s clr_n1.txt ] || [ -n "$CLR_REDO_N1" ]; then
  NENG=1 CLR_DUMP=$PWD/clr_n1.txt XDEFS= sh ./run_sim.sh tb_clr > clr_n1.log 2>&1 || { tail -3 clr_n1.log; echo "run_clr: FAIL (NENG=1 run)"; exit 1; }
fi
NENG=2 CLR_DUMP=$PWD/clr_n2.txt sh ./run_sim.sh tb_clr > clr_n2.log 2>&1 || f=1
grep -E "^(CLEAR-done|FAIL)" tb_clr.xsim.out | head -4
python3 clr_compare.py clr_n1.txt clr_n2.txt || f=1
[ $f -eq 0 ] && echo "run_clr: PASS" || { echo "run_clr: FAIL"; exit 1; }
