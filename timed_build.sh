#!/bin/bash
# Usage: timed_build.sh <project dir> <vivado ver> <numa node> <step>...
# Each <step> runs <step>.tcl from <project dir> in Vivado batch mode, in the order given, pinned to one NUMA node,
# and logs its wall time. Steps used in this repo: upgrade_ip (K7: 2017.4 .xci to 2024.2), gen_ip (KU5P: create the IP),
# build, plus a path for other scripts (../proj_build for project-mode folders, scripts/build for arty_blink).
# e.g. timed_build.sh k7_echo 2024.2 0 upgrade_ip build;  timed_build.sh ku5p_10g 2024.2 0 gen_ip build
set -e
cd "$(dirname "$0")/$1"; ver=$2; node=$3
source /opt/Xilinx/Vivado/$ver/settings64.sh
RUN="numactl --cpunodebind=$node --membind=$node"
step() { local t0=$(date +%s); echo "$(date -u +%T) start $1"; $RUN vivado -mode batch -nojournal -log build_$(basename $1).log -source $1.tcl > build_$(basename $1).out 2>&1 || { echo "$1 FAILED"; exit 1; }; echo "$(date -u +%T) end $1: $(( ($(date +%s)-t0)/60 )) min $(( ($(date +%s)-t0)%60 )) s"; }
T0=$(date +%s)
for s in "${@:4}"; do step $s; done
echo "TOTAL $(( ($(date +%s)-T0)/60 )) min"; grep -h "BUILD DONE" build_build.log || true
