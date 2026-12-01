#!/bin/bash
# run_latbench.sh - sim latency A/B bench for the 10G latency work: the same per-message-type table on any
# dromos worktree, so a branch can be compared with main (README.md in this folder).
#   trading_sim/latbench/run_latbench.sh [-r ROOT] [-o OUT] [-n NREP] [tr|tr_stub|ex|all]
# ROOT: the worktree whose RTL is measured (default: the one this script is in). The benches
# (tb_lat_tr.sv, tb_lat_ex.sv) always come from this folder, so every branch runs the same stimulus.
# OUT: work + result dir (default: a new mktemp dir); nothing is written into ROOT.
# HLS cores (generated, not in git): ROOT's own k7_trader/hls/strategy/work/hls/syn/verilog and
# ku5p_exchange/hls/match_engine/work/hls/impl/ip/hdl/verilog, or HLS_TR=DIR / HLS_EX=DIR (e.g. main's,
# when the branch doesn't touch the HLS sources). Generate with (cd k7_trader/hls/strategy && NODE=0 ./run.sh
# csynth) and (cd ku5p_exchange/hls/match_engine && NODE=0 ./run.sh csynth && NODE=0 ./run.sh package).
# Every RTL file in ROOT's k7_trader/rtl (ku5p_exchange/rtl) is compiled, so new files on a branch are picked up;
# only the bench's top is elaborated. Run it pinned, e.g. numactl --cpunodebind=0 --membind=0 run_latbench.sh.
# Prints the table (also OUT/latbench.txt); exit 0 only if every bench printed LATBENCH PASS.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd); OUT=""; NREP=""
while getopts "r:o:n:" o; do
  case $o in r) ROOT=$(cd "$OPTARG" && pwd) ;; o) OUT=$OPTARG ;; n) NREP=$OPTARG ;; *) sed -n 2,15p "$0"; exit 2 ;; esac
done
shift $((OPTIND - 1))
WHAT=${1:-all}
[ -n "$OUT" ] || OUT=$(mktemp -d "${TMPDIR:-/tmp}/latbench.XXXXXX")
mkdir -p "$OUT" && OUT=$(cd "$OUT" && pwd)
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
GLBL=$V/../data/verilog/src/glbl.v
HLS_TR=${HLS_TR:-$ROOT/k7_trader/hls/strategy/work/hls/syn/verilog}
HLS_EX=${HLS_EX:-$ROOT/ku5p_exchange/hls/match_engine/work/hls/impl/ip/hdl/verilog}
REV=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)$(git -C "$ROOT" diff --quiet 2>/dev/null || echo "+dirty")
f=0
res=$OUT/latbench.txt
echo "latbench: ROOT $ROOT ($(git -C "$ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null) $REV), bench $(git -C "$HERE" rev-parse --short HEAD 2>/dev/null)" > "$res"

run() {  # run <name> <top> <generics> <files...>
  local name=$1 top=$2 gen=$3; shift 3
  local d=$OUT/$name; mkdir -p "$d"
  ( cd "$d" &&
    $V/xvlog -sv "$@" > xvlog.out 2>&1 || { echo "latbench: FAIL $name (xvlog, $d/xvlog.out)"; grep -m5 ERROR xvlog.out; exit 1; }
    $V/xelab -debug off -L xpm -L unisims_ver $gen $top glbl -s $top > xelab.out 2>&1 ||
      { echo "latbench: FAIL $name (xelab, $d/xelab.out)"; grep -m5 ERROR xelab.out; exit 1; }
    $V/xsim $top -R > xsim.out 2>&1; rc=$?
    grep -E "^(LATROW|LATCFG|FAIL)" xsim.out
    if [ $rc -eq 0 ] && grep -q "^LATBENCH PASS" xsim.out && ! grep -Eq "^(ERROR|FATAL|Fatal)" xsim.out; then
      echo "latbench: PASS $name"; else echo "latbench: FAIL $name (xsim exit $rc, $d/xsim.out)"; exit 1; fi
  ) | tee -a "$res.raw"
  return "${PIPESTATUS[0]}"
}
: > "$res.raw"
TR=$ROOT/k7_trader/rtl; TE=$TR/verilog-ethernet
TRF="$TR/*.v $TE/eth_mac_10g.v $TE/axis_xgmii_rx_64.v $TE/axis_xgmii_tx_64.v $TE/lfsr.v $TE/axis_fifo.v $TE/axis_async_fifo.v $GLBL"
XR=$ROOT/ku5p_exchange/rtl; XE=$XR/verilog-ethernet
XRF="$XR/*.v $XE/eth_mac_10g_fifo.v $XE/eth_mac_10g.v $XE/axis_xgmii_rx_64.v $XE/axis_xgmii_tx_64.v $XE/lfsr.v $XE/axis_fifo.v
     $XE/axis_async_fifo.v $XE/axis_async_fifo_adapter.v $XE/axis_adapter.v $XE/ptp_clock_cdc.v $GLBL"
for w in $( [ "$WHAT" = all ] && echo "tr ex" || echo "$WHAT"); do
  case $w in
    tr|tr_stub)
      G="-generic_top HLS=$([ $w = tr ] && echo 1 || echo 0)${NREP:+ -generic_top NREP=$NREP}"
      H=""; if [ $w = tr ]; then
        ls "$HLS_TR"/*.v > /dev/null 2>&1 || { echo "latbench: FAIL tr (no HLS core in $HLS_TR)" | tee -a "$res.raw"; f=1; continue; }
        H="$HLS_TR/*.v"; fi
      # shellcheck disable=SC2086
      run $w tb_lat_tr "$G" -i $TR "$HERE/tb_lat_tr.sv" $TRF $H || f=1 ;;
    ex)
      ls "$HLS_EX"/*.v > /dev/null 2>&1 || { echo "latbench: FAIL ex (no HLS IP in $HLS_EX)" | tee -a "$res.raw"; f=1; continue; }
      mkdir -p "$OUT/ex"; cp "$HLS_EX"/*.dat "$OUT/ex/" 2>/dev/null
      # shellcheck disable=SC2086
      run ex tb_lat_ex "${NREP:+-generic_top NREP=$NREP}" -i $XR "$HERE/tb_lat_ex.sv" $XRF "$HLS_EX"/*.v || f=1 ;;
    *) echo "unknown bench $w"; exit 2 ;;
  esac
done
# the table: one row per measured path
{
  echo
  printf '%-34s %5s  %-33s  %s\n' "path" "n" "wire /S/->/S/ ns: min p50 p99 max" "cycles (t2t | aux): min p50 p99 max"
  grep "^LATROW" "$res.raw" | awk '{printf "%-34s %5s  %7s %7s %7s %7s  %5s %5s %5s %5s\n", $2, $4, $6, $7, $8, $9, $11, $12, $13, $14}'
  grep "^LATCFG" "$res.raw"
  grep "^latbench:" "$res.raw"
} >> "$res"
cat "$res"
exit $f
