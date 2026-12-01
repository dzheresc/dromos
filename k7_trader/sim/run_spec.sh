#!/bin/sh
# FCS speculation, directed (tb_spec.sv: tr_shell alone; bad FCS, truncation at every beat, back-to-back,
# late verdict, stalled frame), with the strategy stub and with the HLS core (hls/strategy/run.sh csynth). xsim 2024.2.
#   numactl --cpunodebind=1 --membind=1 sh k7_trader/sim/run_spec.sh [stub|hls]
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
R=../rtl; E=$R/verilog-ethernet; H=../hls/strategy/work/hls/syn/verilog
D=${SPEC_DEFINES:-}
f=0
for mode in ${1:-stub hls}; do
  echo "== $mode"
  HV=""; G=0
  if [ $mode = hls ]; then
    if ! ls $H/*.v >/dev/null 2>&1; then echo "run_spec: FAIL hls (no $H: run hls/strategy/run.sh csynth)"; f=1; continue; fi
    HV="$H/*.v $R/tr_strat_hls.v"; G=1
  fi
  rm -rf xsim.dir
  $V/xvlog -sv $D -i $R tb_spec.sv $R/tr_shell.v $R/tr_rx.v $R/tr_tx.v $R/tr_log.v $R/tr_lfifo.v $R/tr_t2t.v \
    $(ls $R/tr_spec.v 2>/dev/null) $R/tr_strat_stub.v $E/axis_async_fifo.v $HV \
    /opt/Xilinx/Vivado/2024.2/data/verilog/src/glbl.v > xvlog_spec.out 2>&1 || { cat xvlog_spec.out; echo "run_spec: FAIL $mode (xvlog)"; f=1; continue; }
  $V/xelab -debug off -L xpm -generic_top "HLS=$G" tb_spec glbl -s tb_spec > xelab_spec.out 2>&1 || { cat xelab_spec.out; echo "run_spec: FAIL $mode (xelab)"; f=1; continue; }
  rc=0; $V/xsim tb_spec -R > xsim_spec_$mode.out 2>&1 || rc=$?
  grep -E "^(log:|orders:|FAIL|TEST)" xsim_spec_$mode.out
  if [ $rc -eq 0 ] && grep -q "TEST PASSED" xsim_spec_$mode.out && ! grep -Eq "^(ERROR|FATAL|Fatal|Error|FAIL)" xsim_spec_$mode.out; then
    echo "run_spec: PASS $mode"
  else
    echo "run_spec: FAIL $mode (xsim exit $rc)"; f=1
  fi
done
[ $f -eq 0 ] && echo PASS || echo FAIL
exit $f
