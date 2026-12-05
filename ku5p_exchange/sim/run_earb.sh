#!/bin/sh
# ex_earb / ex_disp unit benches (doc/symeng.md): tb_earb (output arbiter, stub engines) over seeds; XDEFS for mutants.
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
mkdir -p earb_work && cd earb_work
f=0
for tb in ${TBS:-tb_earb}; do
  case $tb in tb_earb) SRC="../tb_earb.sv ../../rtl/ex_earb.v" ;; tb_disp) SRC="../tb_disp.sv ../../rtl/ex_disp.v" ;; esac
  $V/xvlog -sv ${XDEFS:-} $SRC > xvlog_$tb.out 2>&1 || { grep ERROR xvlog_$tb.out | head; echo "run_earb: FAIL $tb (xvlog)"; exit 1; }
  for s in ${SEEDS:-1 2 3}; do
    $V/xelab -debug off -generic_top "SEED=$s" ${GEN:-} $tb -s ${tb}_$s > xelab.out 2>&1 || { grep ERROR xelab.out | head; echo "run_earb: FAIL (xelab)"; exit 1; }
    $V/xsim ${tb}_$s -R > ${tb}_$s.out 2>&1
    grep -E "^(FAIL|seed)" ${tb}_$s.out | head -5
    grep -q "^PASS" ${tb}_$s.out && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" ${tb}_$s.out || f=1
  done
done
[ $f -eq 0 ] && echo "run_earb: PASS" || { echo "run_earb: FAIL"; exit 1; }
