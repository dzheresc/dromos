#!/bin/sh
# GT RX lock recovery (rtl/rx_lock_wd.v) simulations with Vivado 2024.2 xsim. Each prints PASS or FAIL.
#   tb_rxwd      rx_lock_wd alone: data_valid, PHY requests, 150 us windows, backstop, restart and retry counts
#   tb_rxwd_fsm  rx_lock_wd + the real GT wizard RX startup FSM + eth_phy_10g's RX watchdog on a channel
#                model, next to the same FSM without the watchdog (see the TB header)
# tb_rxwd_fsm needs the generated gtx10g IP; without it, it runs gen_gtx10g.tcl first (Vivado batch, ~1 min).
# Run from anywhere on the build VM, pinned to one NUMA node, e.g.
#   numactl --cpunodebind=1 --membind=1 sh k7_trader/sim/run_rxwd.sh [tb_rxwd|tb_rxwd_fsm]
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
R=../rtl; E=../rtl/verilog-ethernet; G=../ip/gtx10g/gtx10g/example_design
FILT="^#\|^INFO\|^Vivado\|^\*\*\*\|^Copyright\|^$\|Time resolution\|^source\|^ *$\|^  \*\*"
f=0
for tb in ${1:-tb_rxwd tb_rxwd_fsm}; do
  echo "== $tb"
  case $tb in
    tb_rxwd) SRC="tb_rxwd.sv $R/rx_lock_wd.v"; PASS="PASS rxwd" ;;
    tb_rxwd_fsm)
      if [ ! -f $G/gtx10g_rx_startup_fsm.v ]; then
        $V/vivado -mode batch -nojournal -nolog -source gen_gtx10g.tcl > gen_gtx10g.out 2>&1 || true
      fi
      [ -f $G/gtx10g_rx_startup_fsm.v ] || { echo "run_rxwd: FAIL $tb (no $G: see gen_gtx10g.out)"; f=1; continue; }
      SRC="tb_rxwd_fsm.sv $R/rx_lock_wd.v $E/eth_phy_10g_rx_watchdog.v $G/gtx10g_rx_startup_fsm.v $G/gtx10g_sync_block.v"
      PASS="PASS rxwd_fsm" ;;
    *) echo "run_rxwd: unknown $tb"; f=1; continue ;;
  esac
  rm -rf xsim.dir
  $V/xvlog -sv $SRC /opt/Xilinx/Vivado/2024.2/data/verilog/src/glbl.v > xvlog_$tb.out 2>&1 || { cat xvlog_$tb.out; echo "run_rxwd: FAIL $tb (xvlog)"; f=1; continue; }
  $V/xelab -debug off -L unisims_ver $tb glbl -s $tb > xelab_$tb.out 2>&1 || { cat xelab_$tb.out; echo "run_rxwd: FAIL $tb (xelab)"; f=1; continue; }
  rc=0; $V/xsim $tb -R > xsim_$tb.out 2>&1 || rc=$?
  grep -v "$FILT" xsim_$tb.out || true
  # PASS needs: xsim exit 0, the TB's own PASS line, and no FAIL or simulator error line
  if [ $rc -eq 0 ] && grep -q "^$PASS" xsim_$tb.out && ! grep -q "^FAIL" xsim_$tb.out \
     && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" xsim_$tb.out; then
    echo "run_rxwd: PASS $tb"
  else
    echo "run_rxwd: FAIL $tb (xsim exit $rc)"; f=1
  fi
done
[ $f -eq 0 ] && echo PASS || echo FAIL
exit $f
