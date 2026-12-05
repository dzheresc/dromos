#!/bin/sh
# MAC-side latency (tb_macpath.sv: eth_mac_10g TX/RX + the RX CDC FIFO as trader_port.v has them), xsim 2024.2.
#   numactl --cpunodebind=1 --membind=1 sh k7_trader/sim/run_macpath.sh     [NFR=200 PPM=37]
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
E=../../rtl/verilog-ethernet
mkdir -p macpath && cd macpath
$V/xvlog -sv -d NFR=${NFR:-200} -d PPM=${PPM:-37} ../tb_macpath.sv $E/eth_mac_10g.v $E/axis_xgmii_tx_64.v $E/axis_xgmii_rx_64.v \
  $E/lfsr.v $E/axis_async_fifo.v ../../rtl/tr_rxcdc.v > xvlog.log 2>&1 || { grep -E 'ERROR' xvlog.log | head; exit 1; }
$V/xelab -debug off tb_macpath -s snap > xelab.log 2>&1 || { grep -E 'ERROR' xelab.log | head; exit 1; }
$V/xsim snap -R > xsim.log 2>&1 || true
grep -E "^MAC|DONE|ERROR|FAIL" xsim.log
grep -q "^DONE" xsim.log
