#!/bin/sh
# tr_rxcdc (the RX crossing, rx_clk -> tx_clk) bench: tb_rxcdc.sv over seeds and clock offsets.
#   XDEFS="-d MUT_RXQ_..." for a mutant; SEEDS / PPMS override the lists. Prints PASS / FAIL.
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
R=../../rtl
mkdir -p rxcdc_work && cd rxcdc_work
$V/xvlog -sv ${XDEFS:-} ../tb_rxcdc.sv $R/tr_rxcdc.v $R/verilog-ethernet/axis_async_fifo.v > xvlog.out 2>&1 || { cat xvlog.out; echo "run_rxcdc: FAIL (xvlog)"; exit 1; }
f=0
for p in ${PPMS:-150 -150 0}; do
  for s in ${SEEDS:-1 2 3}; do
    $V/xelab -debug off -generic_top "SEED=$s" -generic_top "PPM=$p" -generic_top "RDREG=${RDREG:-0}" tb_rxcdc -s t_$s > xelab.out 2>&1 || { cat xelab.out; echo "run_rxcdc: FAIL (xelab)"; exit 1; }
    rc=0; $V/xsim t_$s -R > xsim_${s}_${p}.out 2>&1 || rc=$?
    grep -E "^(FAIL|LAT|EMPTY|seed)" xsim_${s}_${p}.out | head -8
    if [ $rc -ne 0 ] || ! grep -q "^PASS rxcdc" xsim_${s}_${p}.out || grep -Eq "^(ERROR|FATAL|Fatal|Error)" xsim_${s}_${p}.out; then f=1; fi
  done
done
[ $f -eq 0 ] && echo "run_rxcdc: PASS" || { echo "run_rxcdc: FAIL"; exit 1; }
