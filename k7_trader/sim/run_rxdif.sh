#!/bin/sh
# tr_rx differential bench (tb_rxdif.sv): two tr_rx copies on one random datagram stream, X with random
# 1..5-beat cut frames between the datagrams, Y with idle cycles instead; entries and events must match
# every cycle. Usage: run_rxdif.sh [seeds] [datagrams per seed] (default "1 2 3", 5000). Docker as run_rx.sh.
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
R=../../../rtl
f=0
for s in ${1:-1 2 3}; do
  mkdir -p rxdif_work/s$s && cd rxdif_work/s$s
  $V/xvlog -sv -d SEED=$s -d N=${2:-5000} -i $R ../../tb_rxdif.sv $R/tr_rx.v > xvlog.out 2>&1 || { cat xvlog.out; echo "run_rxdif: FAIL (xvlog)"; exit 1; }
  $V/xelab -debug off tb_rxdif -s tb_rxdif > xelab.out 2>&1 || { cat xelab.out; echo "run_rxdif: FAIL (xelab)"; exit 1; }
  rc=0; $V/xsim tb_rxdif -R > xsim.out 2>&1 || rc=$?
  grep -E "^(DIF|DIFF|FAIL|PASS)" xsim.out || true
  if [ $rc -ne 0 ] || ! grep -qx "PASS" xsim.out; then f=1; fi
  cd ../..
done
[ $f -eq 0 ] && echo "run_rxdif: PASS" || { echo "run_rxdif: FAIL"; exit 1; }
