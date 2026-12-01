#!/bin/sh
# GT + PCS latency bench (tb_gtlat.sv) with Vivado 2024.2 xsim and the GTYE4 simulation model.
# Needs the wizard IP from gen_ip.tcl (ip/<GT_MOD>/sim, hdl). Prints the per-direction latency and PASS / FAIL.
#   GT_MOD=gty10g_full (default) | any wizard with the same ports     PPM=0  NFR=200
#   GBX=1: the wizard uses the 64B66B sync gearbox (gty10g_ll from gen_gtlat_ip.tcl)
#   PCS=1: no GT, the PCS alone (serdes words wired across on one clock)
# Run natively on the VM, pinned:  numactl --cpunodebind=1 --membind=1 sh sim/run_gtlat.sh
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
GT_MOD=${GT_MOD:-gty10g_full}
W=gtlat_${GT_MOD}_${PCS:-0}_${PPM:-0}${GBX:+_gbx}
mkdir -p $W && cd $W
R=../../rtl; E=../../rtl/verilog-ethernet; I=../../ip/$GT_MOD; [ -d $I ] || I=../gtlat_ip/$GT_MOD
DEFS="${DBGD:-} ${GBX:+-d GBX} -d GT_MOD=$GT_MOD -d PPM=${PPM:-0} -d NFR=${NFR:-200}"
GTSRC="$I/sim/*.v $I/hdl/*.v"
if [ "${PCS:-0}" = 1 ]; then DEFS="$DEFS -d PCS_ONLY"; GTSRC=""; fi
$V/xvlog -sv $DEFS ../tb_gtlat.sv $R/qsfp10g.v $E/eth_phy_10g.v $E/eth_phy_10g_tx.v $E/eth_phy_10g_rx.v \
  $E/eth_phy_10g_tx_if.v $E/eth_phy_10g_rx_if.v $E/eth_phy_10g_rx_ber_mon.v $E/eth_phy_10g_rx_frame_sync.v \
  $E/eth_phy_10g_rx_watchdog.v $E/xgmii_baser_enc_64.v $E/xgmii_baser_dec_64.v $E/lfsr.v \
  $GTSRC $V/../data/verilog/src/glbl.v > xvlog.log 2>&1 || { tail -20 xvlog.log; exit 1; }
$V/xelab -debug off -L unisims_ver -L secureip tb_gtlat glbl -s snap > xelab.log 2>&1 || { tail -20 xelab.log; exit 1; }
$V/xsim snap -R > xsim.log 2>&1 || true
grep -E "block lock|->|ERR|PASS|FAIL" xsim.log | head -40
grep -q "^PASS" xsim.log
