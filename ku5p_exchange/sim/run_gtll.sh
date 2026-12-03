#!/bin/sh
# tb_gtll (the production gt_lane on the GTYE4 model, see the TB header) with xsim 2024.2. Needs gen_ip.tcl's
# gty10g_full / gty10g_ch. Env: LANES PPM NWD NALL NPULL PULL_US (defines of the same name); NAME names the run dir.
# Pinned:  numactl --cpunodebind=1 --membind=1 sh ku5p_exchange/sim/run_gtll.sh
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
W=gtll_${NAME:-run}
mkdir -p $W && cd $W
R=../../rtl; E=../../rtl/verilog-ethernet; I=../../ip
DEFS="-d LANES=${LANES:-2} -d PPM=${PPM:-0} -d NWD=${NWD:-0} -d NALL=${NALL:-0} -d NPULL=${NPULL:-0} -d PULL_US=${PULL_US:-150} -d FLEN=${FLEN:-8} -d GAP=${GAP:-40} -d GTLL_MASK=${GTLL_MASK:-2} -d EVLANE=${EVLANE:-1} ${TRACE:+-d TRACE=$TRACE}"
$V/xvlog -sv $DEFS ../tb_gtll.sv $R/qsfp10g.v $R/rx_lock_wd.v $E/eth_phy_10g.v $E/eth_phy_10g_tx.v $E/eth_phy_10g_rx.v \
  $E/eth_phy_10g_tx_if.v $E/eth_phy_10g_rx_if.v $E/eth_phy_10g_rx_ber_mon.v $E/eth_phy_10g_rx_frame_sync.v \
  $E/eth_phy_10g_rx_watchdog.v $E/xgmii_baser_enc_64.v $E/xgmii_baser_dec_64.v $E/lfsr.v \
  $I/gty10g_full/hdl/*.v $I/gty10g_full/sim/*.v $I/gty10g_ch/sim/gty10g_ch*.v $I/gty10g_ll_ch/sim/gty10g_ll_ch*.v \
  /opt/Xilinx/Vivado/2024.2/data/ip/xpm/xpm_cdc/hdl/xpm_cdc.sv \
  /opt/Xilinx/Vivado/2024.2/data/ip/xpm/xpm_fifo/hdl/xpm_fifo.sv /opt/Xilinx/Vivado/2024.2/data/ip/xpm/xpm_memory/hdl/xpm_memory.sv \
  $V/../data/verilog/src/glbl.v > xvlog.log 2>&1 || { tail -20 xvlog.log; exit 1; }
$V/xelab -debug off -L unisims_ver -L secureip tb_gtll glbl -s snap > xelab.log 2>&1 || { tail -20 xelab.log; exit 1; }
$V/xsim snap -R > xsim.log 2>&1 || true
grep -E "locked|lane |episode|ERR|TX gate|cut-through|user-clock|phase|PCS reset|PASS|FAIL" xsim.log | head -60
grep -q "^PASS" xsim.log
