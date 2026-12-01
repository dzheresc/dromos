#!/bin/bash
# cosim synthesizes its own ap_ctrl_hs variant in work_cosim/ first.
# Usage: ./run.sh [csim|csynth|cosim|package|ooc|rtl|all|regress]   (env: ST_N, ST_SEED, ST_NOW0, ST_QLAT for the TB; NODE=0/1)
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
  regress) # the regression list: 3 seeds x 300k, a run at now ~2^60, co-sim 3k, latency co-sim
           for sd in 1 2 3; do ST_N=300000 ST_SEED=$sd step csim; done
           ST_N=300000 ST_SEED=7 ST_NOW0=0x1000000000000000 step csim
           ST_N=3000 step cosim
           ST_N=400 ST_QLAT=1 step cosim
           step csynth
           step rtl ;;
  ooc)     # Vivado out-of-context synth + P&R of work/hls/syn/verilog (run csynth first): post-route WNS
           (cd work && $N /opt/Xilinx/Vivado/2024.2/bin/vivado -mode batch -nojournal -log ooc.log -source ../ooc_impl.tcl) ;;
  rtl)     # deployed ap_ctrl_none RTL (run csynth first) vs the model: vectors from C-sim, xsim in Docker
           ST_N=${ST_N:-20000} ST_VEC=$PWD/rtl/vectors.txt step csim
           ST_N=${ST_N:-20000} ST_SEED=5 ST_BURST=1 ST_VEC=$PWD/rtl/vectors_stress.txt step csim
           docker run --rm --cpuset-cpus=${CPUS:-14-27} --cpuset-mems=${NODE:-1} -u $(id -u):$(id -g) -e HOME=/tmp \
             -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro -v /opt/Xilinx:/opt/Xilinx:ro \
             -v $PWD:/w -w /w/rtl node:22-bookworm sh -c \
             'mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 && LD_LIBRARY_PATH=/tmp/lib ./run_rtl.sh' ;;
  *) echo "unknown step $1"; exit 2 ;;
esac; }
if [ "${1:-all}" = all ]; then for s in csim csynth cosim package; do step $s; done; else step "$1"; fi
