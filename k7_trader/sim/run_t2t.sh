#!/bin/sh
# Tick-to-trade table (tb_t2t.sv: tr_shell alone, MD datagram shapes, cycles per order), with the strategy
# stub and with the HLS core (generated Verilog from hls/strategy/run.sh csynth). Vivado 2024.2 xsim.
#   numactl --cpunodebind=1 --membind=1 sh k7_trader/sim/run_t2t.sh [stub|hls]
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
R=../rtl; E=$R/verilog-ethernet; H=../hls/strategy/work/hls/syn/verilog
D=${T2T_DEFINES:---define SPEC}
f=0
for mode in ${1:-stub hls rtl}; do
  echo "== $mode"
  HV=""; G=0
  if [ $mode = hls ]; then
    if ! ls $H/*.v >/dev/null 2>&1; then echo "run_t2t: FAIL hls (no $H: run hls/strategy/run.sh csynth)"; f=1; continue; fi
    HV="$H/*.v $R/tr_strat_hls.v"; G=1
  fi
  if [ $mode = rtl ]; then HV="$R/tr_strat_rtl.v $R/tr_strat_core.v"; G=2; fi
  rm -rf xsim.dir
  $V/xvlog -sv $D -i $R tb_t2t.sv $R/tr_shell.v $R/tr_rx.v $R/tr_tx.v $R/tr_log.v $R/tr_lfifo.v $R/tr_t2t.v \
    $(ls $R/tr_spec.v 2>/dev/null) $R/tr_strat_stub.v $E/axis_async_fifo.v $HV \
    /opt/Xilinx/Vivado/2024.2/data/verilog/src/glbl.v > xvlog_t2t.out 2>&1 || { cat xvlog_t2t.out; echo "run_t2t: FAIL $mode (xvlog)"; f=1; continue; }
  $V/xelab -debug off -L xpm -generic_top "HLS=$G" tb_t2t glbl -s tb_t2t > xelab_t2t.out 2>&1 || { cat xelab_t2t.out; echo "run_t2t: FAIL $mode (xelab)"; f=1; continue; }
  rc=0; $V/xsim tb_t2t -R > xsim_t2t_$mode.out 2>&1 || rc=$?
  grep -E "^(T2T|FAIL|TEST|RESET log)" xsim_t2t_$mode.out
  if [ $rc -eq 0 ] && grep -q "TEST PASSED" xsim_t2t_$mode.out && ! grep -Eq "^(ERROR|FATAL|Fatal|Error|FAIL)" xsim_t2t_$mode.out; then
    echo "run_t2t: PASS $mode"
  else
    echo "run_t2t: FAIL $mode (xsim exit $rc)"; f=1
  fi
done
[ $f -eq 0 ] && echo PASS || echo FAIL
exit $f
