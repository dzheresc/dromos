#!/bin/bash
# cosim synthesizes its own ap_ctrl_hs variant in work_cosim/ first.
# Usage: ./run.sh [csim|csynth|cosim|package|all|regress]   (env: ME_N, ME_SEED for the TB; NODE=0/1)
# Runs natively on the agentic VM (bundled clang for C-sim, xsim for co-sim), pinned to one node.
set -e
cd "$(dirname "$0")"
export LC_ALL=en_US.UTF-8
B=/opt/Xilinx/Vitis/2024.2/bin
N="numactl --cpunodebind=${NODE:-1} --membind=${NODE:-1}"
C="--config hls_config.cfg --work_dir work"
step() { case $1 in
  csim)    $N $B/vitis-run --mode hls --csim    $C ;;
  csynth)  $N $B/v++ -c --mode hls              $C ;;
  cosim)   CC="--config hls_config_cosim.cfg --work_dir work_cosim"
           $N $B/v++ -c --mode hls $CC && $N $B/vitis-run --mode hls --cosim $CC ;;
  package) $N $B/vitis-run --mode hls --package $C ;;
  regress) # the regression list: 3 seeds x 300k, the generation-wrap run, co-sim 3k
           for sd in 1 2 3; do ME_N=300000 ME_SEED=$sd step csim; done
           ME_N=100000 ME_SEED=7 ME_GENWRAP=1 step csim
           ME_N=3000 step cosim ;;
  *) echo "unknown step $1"; exit 2 ;;
esac; }
if [ "${1:-all}" = all ]; then for s in csim csynth cosim package; do step $s; done; else step "$1"; fi
