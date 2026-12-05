#!/bin/sh
# ku5p_exchange simulations with Vivado 2024.2 xsim. Each prints PASS or FAIL.
#   tb_lfifo  ex_lfifo filled to full past a pointer wrap
#   tb_logdrop ex_rx drop records + ex_log under backpressure: LOG_DROPS == every refused push
#   tb_logrst ex_log across a core reset: records pushed right after it all logged, no seq gap, LOG_DROPS 0
#   tb_txorder ex_tx datagram order (MD per lane, OE per session) under random traffic + backpressure
#   tb_rxwd   rx_lock_wd (GT RX lock recovery): PHY requests, backstop, manual, Gray retry count
#   tb_logdma ex_log + ex_logdma (v2 log DMA, doc/logdma.md) against an RQ sink and a host model
#   tb_front  ex_rx x2 + ex_merge: OE validation, sessions, whole-datagram drops, CTRL, CLEAR hold
#   tb_rxrst  lane RX reset vs the cut-through RX crossing: no frame glued to one cut by the reset; a core
#             reset across a frame: ex_rx resumes only at an s_first
#   tb_rr     ex_rxcdc under 3000 random lane RX resets at +200 ppm (review-dromos): no headless/glued beat
#   tb_rrfull tb_rr with the core clock stopping at random (FIFO full): no hole in a frame
#   tb_rrraw  tb_rr with a source that ignores the lane reset (frames cut mid-way, tails after the release)
#   tb_cttx0..5 cut-through TX: writer -> lane FIFO -> ex_txgate -> MAC -> peer at 6 lane clocks (same, +-200 ppm,
#             gated 161.13 MHz, gated at +-200 ppm): frames exact, no aborts; a writer stall / core reset mid-frame -> /E/
#   tb_rxfull ex_rx with the buffer full (reader stopped, 129 count-0 then a count-1): nothing committed is touched
#   tb_exsbs0/1 ex_rx side by side with the base (ex_rx_base.v = 5b83bd2, before the FCS release trim), review-am:
#             one random stream; MODE 0 readers always ready (sequences equal, new <= base, held entries only after
#             a good last beat), MODE 1 one shared random reader. (MODE 2, a slow reader with drops, is not equal by
#             design: the earlier release frees buffer room earlier.)
#   tb_txw    ex_txw (128-bit lane TX crossing + half-select): 3000 frames at +200 ppm, every beat / keep / tlast exact
#   tb_cut    cut-through RX: bad FCS, truncated / abandoned frames, /E/, valid gaps (verif A1/A2/A8)
#   tb_mergeq ex_merge against the c29443f merge (sim/ex_merge_base.v) on one random stream (verif A6)
#   tb_ex     ex_core + the HLS match_engine RTL + real MACs per lane (see the TB header)
#   tb_model  ex_core against the C++ golden model (model_gen.cpp scenario, SEED / N env, default 1 / 300)
#   tb_pcie   gate 2: ku5p_pcie's tb.v against this BAR0 decode (spi_regs | ex_regs), DATA_W 256
#   tb_reboot gate 2: ku5p_pcie's tb_reboot.v on this design's fpga_reboot.v (IPROG sequence)
# Needs the HLS IP: (cd hls/match_engine && NODE=0 ./run.sh csynth && NODE=0 ./run.sh package).
# The build VM has no gcc: run it in Docker from the ku5p_exchange folder (node 0 shown):
#   docker run --rm --init --cpuset-cpus=0-13 --cpuset-mems=0 -u $(id -u):$(id -g) -e HOME=/tmp \
#     -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro -v /opt/Xilinx:/opt/Xilinx:ro \
#     -v $PWD:/w -w /w/sim node:22-bookworm sh -c \
#     'mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 && LD_LIBRARY_PATH=/tmp/lib ./run_sim.sh [tb_front|tb_ex]'
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
FILT="^#\|^INFO\|^Vivado\|^\*\*\*\|^Copyright\|^$\|Time resolution\|^source\|^ *$\|^ok "
judge() {  # judge <xsim log> <xsim exit code> <pass regex> <fail regex> <name>
  grep -v "$FILT" "$1" || true
  if [ "$2" -eq 0 ] && grep -q "$3" "$1" && ! grep -q "$4" "$1" && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" "$1"; then
    echo "run_sim: PASS $5"; return 0; fi
  echo "run_sim: FAIL $5 (xsim exit $2)"; return 1
}
R=../rtl; E=../rtl/verilog-ethernet; H=../hls/match_engine/work/hls/impl/ip/hdl/verilog
# NENG=2 (default; doc/symeng.md): ex_core with per-symbol engines e0_/e1_match_engine (packaged by
# ME_NENG=2 ME_ENG=0|1 ./run.sh csynth / package) + ex_disp + ex_earb. NENG=1: the single engine (work/).
NENG=${NENG:-2}
if [ "$NENG" = 1 ]; then HV="$H/*.v"; HD="$H"; ND="-d EX_NENG=1"
else H=../hls/match_engine/work_n2e0/hls/impl/ip/hdl/verilog; H1=../hls/match_engine/work_n2e1/hls/impl/ip/hdl/verilog
     HV="$H/*.v $H1/*.v $R/ex_disp.v $R/ex_earb.v"; HD="$H $H1"; ND="-d EX_NENG=2 -d EX_MULTI"; fi
f=0
for tb in ${1:-tb_lfifo tb_txorder tb_rxwd tb_logdrop tb_logrst tb_logdma tb_front tb_rxfull tb_exsbs0 tb_exsbs1 tb_cut tb_rxrst tb_rr tb_rrfull tb_rrraw tb_mergeq tb_pcie tb_reboot tb_cttx0 tb_cttx1 tb_cttx2 tb_cttx3 tb_cttx4 tb_cttx5 tb_txw tb_ex tb_model}; do
  echo "== $tb"
  DEFS="$ND ${XDEFS:-}"; XA=""; XE=""; src=$tb   # XDEFS: extra defines for every bench (mutants)
  case $tb in
    tb_cttx[0-5]) XA="-testplusarg MODE=${tb#tb_cttx}"; src=tb_cttx ;;
    tb_rrfull) XA="-testplusarg STALL -testplusarg NRST=1000"; src=tb_rr ;;
    tb_rrraw) XA="-testplusarg RAW"; src=tb_rr ;;
    tb_exsbs[01]) XE="-generic_top MODE=${tb#tb_exsbs}"; src=tb_exsbs ;;
  esac
  case $src in
    tb_lfifo) SRC="tb_lfifo.sv $R/ex_lfifo.v" ;;
    tb_logdrop) SRC="tb_logdrop.sv $R/ex_rx.v $R/ex_log.v $R/ex_lfifo.v $V/../data/verilog/src/glbl.v" ;;
    tb_logrst) SRC="tb_logrst.sv $R/ex_log.v $R/ex_lfifo.v $V/../data/verilog/src/glbl.v" ;;
    tb_txorder) SRC="tb_txorder.sv $R/ex_tx.v" ;;
    tb_rxwd) SRC="tb_rxwd.sv $R/rx_lock_wd.v" ;;
    tb_txw)  SRC="tb_txw.sv $R/ex_txw.v $E/axis_async_fifo.v" ;;
    tb_logdma) SRC="tb_logdma.sv $R/ex_log.v $R/ex_logdma.v $R/ex_lfifo.v $V/../data/verilog/src/glbl.v" ;;
    tb_front) SRC="tb_front.sv $R/ex_rx.v $R/ex_merge.v" ;;
    tb_rxfull) SRC="tb_rxfull.sv $R/ex_rx.v" ;;
    tb_exsbs) SRC="tb_exsbs.sv ex_rx_base.v $R/ex_rx.v" ;;
    tb_rxrst) SRC="tb_rxrst.sv $R/ex_rxcdc.v $R/ex_rx.v $V/../data/verilog/src/glbl.v" ;;
    tb_rr)    SRC="tb_rr.sv $R/ex_rxcdc.v $V/../data/verilog/src/glbl.v" ;;
    tb_cttx)  SRC="tb_cttx.sv $R/ex_txgate.v $R/ex_txw.v $R/link_port.v $R/echo_core.v $E/eth_mac_10g_fifo.v $E/eth_mac_10g.v
           $E/axis_xgmii_rx_64.v $E/axis_xgmii_tx_64.v $E/lfsr.v $E/axis_fifo.v $E/axis_async_fifo.v
           $E/axis_async_fifo_adapter.v $E/axis_adapter.v $E/ptp_clock_cdc.v $V/../data/verilog/src/glbl.v" ;;
    tb_p90)   # not in the default list (long): trader-order latency sweeps with limits + OE dgram-id checks
      [ -d "$H" ] || { echo "run_sim: FAIL tb_p90 (no HLS IP in $H)"; f=1; continue; }
      for d in $HD; do cp $d/*.dat . 2>/dev/null || true; done
      DEFS="$ND ${P90DEFS--d CT} ${XDEFS:-}"
      SRC="tb_p90.sv $R/ex_core.v $R/ex_rxcdc.v $R/ex_txgate.v $R/ex_txw.v $R/ex_rx.v $R/ex_merge.v $R/ex_tap.v $R/ex_tx.v $R/ex_log.v $R/ex_regs.v $R/ex_lfifo.v
           $R/link_port.v $R/echo_core.v $E/eth_mac_10g_fifo.v $E/eth_mac_10g.v $E/axis_xgmii_rx_64.v $E/axis_xgmii_tx_64.v
           $E/lfsr.v $E/axis_fifo.v $E/axis_async_fifo.v $E/axis_async_fifo_adapter.v $E/axis_adapter.v $E/ptp_clock_cdc.v
           $HV $V/../data/verilog/src/glbl.v" ;;
    tb_cut) SRC="tb_cut.sv $R/ex_rx.v $R/ex_merge.v" ;;
    tb_mergeq) SRC="tb_mergeq.sv ex_merge_base.v $R/ex_merge.v" ;;
    tb_ex)
      [ -d "$H" ] || { echo "run_sim: FAIL tb_ex (no HLS IP in $H)"; f=1; continue; }
      for d in $HD; do cp $d/*.dat . 2>/dev/null || true; done
      SRC="tb_ex.sv $R/ex_core.v $R/ex_rxcdc.v $R/ex_txgate.v $R/ex_txw.v $R/ex_rx.v $R/ex_merge.v $R/ex_tap.v $R/ex_tx.v $R/ex_log.v $R/ex_regs.v $R/ex_lfifo.v
           $R/link_port.v $R/echo_core.v $E/eth_mac_10g_fifo.v $E/eth_mac_10g.v $E/axis_xgmii_rx_64.v $E/axis_xgmii_tx_64.v
           $E/lfsr.v $E/axis_fifo.v $E/axis_async_fifo.v $E/axis_async_fifo_adapter.v $E/axis_adapter.v $E/ptp_clock_cdc.v
           $HV $V/../data/verilog/src/glbl.v" ;;
    tb_clr)   # CLEAR / snapshot with live traffic, frames dumped to $CLR_DUMP (see run_clr.sh, not in the default list)
      [ -d "$H" ] || { echo "run_sim: FAIL tb_clr (no HLS IP in $H)"; f=1; continue; }
      for d in $HD; do cp $d/*.dat . 2>/dev/null || true; done
      XA="-testplusarg CLR_DUMP=${CLR_DUMP:-clr_dump.txt}"
      SRC="tb_clr.sv $R/ex_core.v $R/ex_rxcdc.v $R/ex_txgate.v $R/ex_txw.v $R/ex_rx.v $R/ex_merge.v $R/ex_tap.v $R/ex_tx.v $R/ex_log.v $R/ex_regs.v $R/ex_lfifo.v
           $R/link_port.v $R/echo_core.v $E/eth_mac_10g_fifo.v $E/eth_mac_10g.v $E/axis_xgmii_rx_64.v $E/axis_xgmii_tx_64.v
           $E/lfsr.v $E/axis_fifo.v $E/axis_async_fifo.v $E/axis_async_fifo_adapter.v $E/axis_adapter.v $E/ptp_clock_cdc.v
           $HV $V/../data/verilog/src/glbl.v" ;;
    tb_model)
      [ -d "$H" ] || { echo "run_sim: FAIL tb_model (no HLS IP in $H)"; f=1; continue; }
      for d in $HD; do cp $d/*.dat . 2>/dev/null || true; done
      mkdir -p model_run
      g++ -std=c++17 -O2 -o model_run/model_gen model_gen.cpp ../model/match_engine.cpp || exit 1
      NENG=$NENG model_run/model_gen ${SEED:-1} ${N:-300} model_run   # the model as the same N engines
      [ "$NENG" -gt 1 ] && DEFS="$DEFS -d MD_PER_SYM"   # N engines: MD interleaves across symbols
      SRC="tb_model.sv $R/ex_core.v $R/ex_rxcdc.v $R/ex_txgate.v $R/ex_txw.v $R/ex_rx.v $R/ex_merge.v $R/ex_tap.v $R/ex_tx.v $R/ex_log.v $R/ex_regs.v $R/ex_lfifo.v
           $R/link_port.v $R/echo_core.v $E/eth_mac_10g_fifo.v $E/eth_mac_10g.v $E/axis_xgmii_rx_64.v $E/axis_xgmii_tx_64.v
           $E/lfsr.v $E/axis_fifo.v $E/axis_async_fifo.v $E/axis_async_fifo_adapter.v $E/axis_adapter.v $E/ptp_clock_cdc.v
           $HV $V/../data/verilog/src/glbl.v" ;;
    tb_pcie)  SRC="-d DW=256 tb_pcie.v $R/pcie_cq_pio.v $R/spi_regs.v $R/ex_regs.v $R/ex_logdma.v $R/ex_lfifo.v $V/../data/verilog/src/glbl.v" ;;
    tb_reboot) SRC="tb_reboot.v $R/fpga_reboot.v" ;;
    *) echo "unknown $tb"; exit 2 ;;
  esac
  SV=-sv; [ $tb = tb_reboot ] && SV=""                      # as in ku5p_pcie: plain Verilog
  $V/xvlog $SV $DEFS -i $R $SRC > xvlog.out 2>&1 || { grep -E "ERROR" xvlog.out | head; exit 1; }
  top=$src; [ $tb = tb_pcie ] && top=tb
  G=""; [ $src = tb_rr -o $src = tb_cttx -o $tb = tb_rxrst -o $tb = tb_p90 -o $tb = tb_clr -o $tb = tb_ex -o $tb = tb_pcie -o $tb = tb_model -o $tb = tb_logdrop -o $tb = tb_logrst -o $tb = tb_logdma ] && G=glbl
  L="-L unisims_ver -L xpm"; [ $tb = tb_reboot ] && L=""     # tb_reboot has its own ICAPE3 stub
  $V/xelab -debug off $L $XE $top $G -s $tb > xelab.out 2>&1 || { grep -E "ERROR" xelab.out | head; exit 1; }
  rc=0; $V/xsim $tb -R $XA ${XSIM_ARGS:-} > xsim.out 2>&1 || rc=$?
  cp xsim.out $tb.xsim.out
  judge xsim.out $rc "^PASS" "^FAIL" $tb || f=1
done
exit $f
