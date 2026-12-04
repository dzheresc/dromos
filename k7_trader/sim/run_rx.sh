#!/bin/sh
# tr_rx alone with Vivado 2024.2 xsim: tb_rx.sv (self-checking, see its header). Prints PASS or FAIL;
# exit code 0 only on PASS. Runs in its own work folder (rx_work/), so it can run next to run_sim.sh.
# The build VM has no gcc: run it in Docker as run_logdma.sh says.
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
R=../../rtl
mkdir -p rx_work && cd rx_work
$V/xvlog -sv ${XDEFS:-} -i $R ../tb_rx.sv $R/tr_rx.v > xvlog.out 2>&1 || { cat xvlog.out; echo "run_rx: FAIL (xvlog)"; exit 1; }
$V/xelab -debug off tb_rx -s tb_rx > xelab.out 2>&1 || { cat xelab.out; echo "run_rx: FAIL (xelab)"; exit 1; }
rc=0; $V/xsim tb_rx -R > xsim.out 2>&1 || rc=$?
grep -E "^(FAIL|PASS|[0-9]+ entries)" xsim.out || true
if [ $rc -eq 0 ] && grep -qx "PASS" xsim.out && ! grep -q "^FAIL" xsim.out && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" xsim.out; then
  echo "run_rx: PASS"
else
  echo "run_rx: FAIL (xsim exit $rc)"; exit 1
fi
