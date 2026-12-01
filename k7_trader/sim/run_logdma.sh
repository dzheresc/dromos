#!/bin/sh
# Behavioural sim of the log DMA (tr_log + tr_logdma, ku5p_exchange/doc/logdma.md) with Vivado
# 2024.2 xsim: tb_logdma.sv. Prints PASS or FAIL; exit code 0 only on PASS.
# The build VM has no gcc: run it in Docker (see run_sim.sh / k7_cap/sim/run_sim.sh), e.g.
#   docker run --rm --cpuset-cpus=14-27 --cpuset-mems=1 -u $(id -u):$(id -g) -e HOME=/tmp \
#     -v /usr/lib/locale/locale-archive:/usr/lib/locale/locale-archive:ro \
#     -v /opt/Xilinx:/opt/Xilinx:ro -v $PWD:/w -w /w/sim node:22-bookworm sh -c \
#     'mkdir -p /tmp/lib && ln -sf /usr/lib/x86_64-linux-gnu/libtinfo.so.6 /tmp/lib/libtinfo.so.5 && LD_LIBRARY_PATH=/tmp/lib ./run_logdma.sh'
set -e
cd "$(dirname "$0")"
V=${VIVADO_BIN:-/opt/Xilinx/Vivado/2024.2/bin}
R=../rtl
# (shares xsim.dir with run_sim.sh: don't run both at once in one checkout)
rm -rf xsim.dir
$V/xvlog -sv -i $R tb_logdma.sv $R/tr_log.v $R/tr_lfifo.v $R/tr_logdma.v $R/afifo.v \
  /opt/Xilinx/Vivado/2024.2/data/verilog/src/glbl.v > xvlog_logdma.out 2>&1 || { cat xvlog_logdma.out; echo "run_logdma: FAIL (xvlog)"; exit 1; }
$V/xelab -debug off -L xpm tb_logdma glbl -s tb_logdma > xelab_logdma.out 2>&1 || { cat xelab_logdma.out; echo "run_logdma: FAIL (xelab)"; exit 1; }
rc=0; $V/xsim tb_logdma -R > xsim_logdma.out 2>&1 || rc=$?
grep -v "^#\|^INFO\|^Vivado\|^\*\*\*\|^Copyright\|^$\|Time resolution\|^source\|^ *$\|^  \*\*" xsim_logdma.out || true
if [ $rc -eq 0 ] && grep -qx "PASS" xsim_logdma.out && ! grep -q "^FAIL" xsim_logdma.out \
   && ! grep -Eq "^(ERROR|FATAL|Fatal|Error)" xsim_logdma.out; then
  echo "run_logdma: PASS"
else
  echo "run_logdma: FAIL (xsim exit $rc)"; exit 1
fi
