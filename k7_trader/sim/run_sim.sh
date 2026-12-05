#!/bin/sh
# Behavioural sim of the k7_trader shell (trader_port + tr_shell) against a peer 10G MAC, with
# Vivado 2024.2 xsim, run twice: with the strategy stub and with the HLS strategy core (generated
# Verilog from hls/strategy/run.sh csynth; that run is skipped with a FAIL if it is missing).
# Prints PASS or FAIL per run; exit code 0 only if both pass.
# Run from anywhere on the build VM, pinned to one NUMA node, e.g.
#   numactl --cpunodebind=1 --membind=1 sh k7_trader/sim/run_sim.sh [stub|hls]
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
R=../rtl
E=$R/verilog-ethernet
H=../hls/strategy/work/hls/syn/verilog
FILT="^#\|^INFO\|^Vivado\|^\*\*\*\|^Copyright\|^$\|Time resolution\|^source\|^ *$\|^  \*\*"
f=0
for mode in ${1:-stub hls rtl}; do
  echo "== $mode"
  HV=""; G=0
  if [ $mode = hls ]; then
    if ! ls $H/*.v >/dev/null 2>&1; then echo "run_sim: FAIL hls (no $H: run hls/strategy/run.sh csynth)"; f=1; continue; fi
    HV="$H/*.v $R/tr_strat_hls.v"; G=1
  fi
  if [ $mode = rtl ]; then HV="$R/tr_strat_rtl.v $R/tr_strat_core.v"; G=2; fi
  rm -rf xsim.dir
  $V/xvlog -sv -i $R tb_trader.sv $R/trader_port.v $R/tr_shell.v $R/tr_rx.v $R/tr_tx.v $R/tr_log.v \
    $R/tr_lfifo.v $R/tr_t2t.v $R/tr_spec.v $R/tr_strat_stub.v $R/tr_rxcdc.v $R/echo_core.v $E/eth_mac_10g.v $E/axis_xgmii_rx_64.v \
    $E/axis_xgmii_tx_64.v $E/lfsr.v $E/axis_fifo.v $E/axis_async_fifo.v $HV \
    /opt/Xilinx/Vivado/2024.2/data/verilog/src/glbl.v > xvlog.out 2>&1 || { cat xvlog.out; echo "run_sim: FAIL $mode (xvlog)"; f=1; continue; }
  $V/xelab -debug off -L xpm -generic_top "HLS=$G" tb_trader glbl -s tb_trader > xelab.out 2>&1 || { cat xelab.out; echo "run_sim: FAIL $mode (xelab)"; f=1; continue; }
  rc=0; $V/xsim tb_trader -R > xsim_$mode.out 2>&1 || rc=$?
  grep -v "$FILT" xsim_$mode.out || true
  # PASS needs: xsim exit 0, the TB's own TEST PASSED line, and no failure or simulator error line
  if [ $rc -eq 0 ] && grep -q "TEST PASSED" xsim_$mode.out && ! grep -q "TEST FAILED" xsim_$mode.out \
     && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" xsim_$mode.out; then
    echo "run_sim: PASS $mode"
  else
    echo "run_sim: FAIL $mode (xsim exit $rc)"; f=1
  fi
done
[ $f -eq 0 ] && echo PASS || echo FAIL
exit $f
