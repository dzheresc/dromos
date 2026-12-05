#!/bin/bash
# cosim synthesizes its own ap_ctrl_hs variant in work_cosim/ first.
# Usage: ./run.sh [csim|csynth|cosim|package|all|regress]   (env: ME_N, ME_SEED for the TB; NODE=0/1;
#        ME_NENG / ME_ENG for a per-symbol engine, see below)
# Runs natively on the agentic VM (bundled clang for C-sim, xsim for co-sim), pinned to one node.
set -e
cd "$(dirname "$0")"
export LC_ALL=en_US.UTF-8
B=/opt/Xilinx/Vitis/2024.2/bin
N="numactl --cpunodebind=${NODE:-1} --membind=${NODE:-1}"
C="--config hls_config.cfg --work_dir work"
# Per-symbol engines (doc/symeng.md): ME_NENG=2 ME_ENG=0|1 builds engine ENG of NENG (config copy with -DNENG/-DENG
# for the core and the TB, own work dirs work_n<N>e<E> / work_cosim_n<N>e<E>). Unset or ME_NENG=1: the single engine.
CC_CFG=hls_config_cosim.cfg; CC_WD=work_cosim
if [ "${ME_NENG:-1}" != 1 ]; then
  D="-DNENG=$ME_NENG -DENG=${ME_ENG:-0}"; T=n${ME_NENG}e${ME_ENG:-0}
  for f in hls_config.cfg hls_config_cosim.cfg; do
    if grep -q '^syn.cflags=' $f; then S="s/^syn.cflags=\\(.*\\)/syn.cflags=\\1 $D/"; else S="/^syn.file=/a syn.cflags=$D"; fi
    # written only when it changes, and atomically: parallel runs of one variant must not see a half-written file
    # each engine's RTL gets its own module prefix and IP name, so two engines can sit in one design / sim
    sed -e "s/^tb.cflags=\\(.*\\)/tb.cflags=\\1 $D/" -e "$S" \
        -e "/^syn.top=/a syn.rtl.module_prefix=e${ME_ENG:-0}_" -e "/^package.output.format=/a package.ip.name=match_engine_e${ME_ENG:-0}" \
        $f > ${f%.cfg}_$T.cfg.$$
    if cmp -s ${f%.cfg}_$T.cfg.$$ ${f%.cfg}_$T.cfg; then rm -f ${f%.cfg}_$T.cfg.$$; else mv -f ${f%.cfg}_$T.cfg.$$ ${f%.cfg}_$T.cfg; fi
  done
  C="--config hls_config_$T.cfg --work_dir work_$T"; CC_CFG=hls_config_cosim_$T.cfg; CC_WD=work_cosim_$T
fi
step() { case $1 in
  csim)    $N $B/vitis-run --mode hls --csim    $C ;;
  csynth)  $N $B/v++ -c --mode hls              $C ;;
  cosim)   CC="--config $CC_CFG --work_dir $CC_WD"
           $N $B/v++ -c --mode hls $CC && $N $B/vitis-run --mode hls --cosim $CC ;;
  package) $N $B/vitis-run --mode hls --package $C ;;
  regress) # the regression list: 3 seeds x 300k, the generation-wrap run, co-sim 3k
           for sd in 1 2 3; do ME_N=300000 ME_SEED=$sd step csim; done
           ME_N=100000 ME_SEED=7 ME_GENWRAP=1 step csim
           ME_N=3000 step cosim ;;
  *) echo "unknown step $1"; exit 2 ;;
esac; }
if [ "${1:-all}" = all ]; then for s in csim csynth cosim package; do step $s; done; else step "$1"; fi
