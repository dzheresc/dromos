#!/bin/bash
# run.sh - system-level software sim: exsim + oec flow + trsim + oec md, then log-dump merge and simcheck.
#   trading_sim/run.sh [-c CONFIG | -s SCENARIO] [-o OUTDIR] [--native] [--node 0|1]
# -s NAME = -c configs/scenarios/NAME.conf. If CONFIG has a sibling NAME.expect, simcheck checks it (--expect).
# CONFIG defaults to trading_sim/configs/default.conf. OUTDIR (default: a new mktemp dir) gets every log, the
# merged decode, summary.txt and summary.json. Exit code: 0 = all invariants hold, 1 = a violation, 2 = setup error.
# On the build VM (no g++) the run happens inside the hw-cxx:1 container pinned to --node (default 1); on a host with
# g++ (zlab), pass --native (it runs under nice). OEC_DIR overrides where order_client comes from (default
# ../order_client; main has only a stub until oec is merged).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
CONFIG=$HERE/configs/default.conf
OUT=""
NATIVE=0
NODE=1
while [ $# -gt 0 ]; do
  case $1 in
    -c) CONFIG=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;;
    -s) CONFIG=$HERE/configs/scenarios/$2.conf; shift 2 ;;
    -o) OUT=$2; shift 2 ;;
    --native) NATIVE=1; shift ;;
    --node) NODE=$2; shift 2 ;;
    *) echo "usage: $0 [-c CONFIG] [-o OUTDIR] [--native] [--node 0|1]" >&2; exit 2 ;;
  esac
done
[ -f "$CONFIG" ] || { echo "run.sh: no config $CONFIG" >&2; exit 2; }
EXPECT=${CONFIG%.conf}.expect
[ -f "$EXPECT" ] || EXPECT=/dev/null
OEC_DIR=$(cd "${OEC_DIR:-$ROOT/order_client}" && pwd)
[ -f "$OEC_DIR/Makefile" ] || { echo "run.sh: $OEC_DIR has no oec (set OEC_DIR to an order_client with a Makefile)" >&2; exit 2; }
[ -n "$OUT" ] || OUT=$(mktemp -d /tmp/trading_sim.XXXXXX)
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
echo "trading_sim: config $CONFIG, output $OUT"
if [ $NATIVE = 1 ]; then
  exec nice -n 10 env ROOT="$ROOT" OEC_DIR="$OEC_DIR" OUT="$OUT" CONFIG="$CONFIG" EXPECT="$EXPECT" bash "$HERE/sim.sh"
fi
case $NODE in 0) CPUS=0-13 ;; 1) CPUS=14-27 ;; *) echo "run.sh: --node 0|1" >&2; exit 2 ;; esac
exec docker run --rm --cpuset-cpus=$CPUS --cpuset-mems=$NODE -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -v "$ROOT:/x:ro" -v "$OEC_DIR:/oec:ro" -v "$OUT:/out" -v "$CONFIG:/config.conf:ro" -v "$EXPECT:/config.expect:ro" \
  -e ROOT=/x -e OEC_DIR=/oec -e OUT=/out -e CONFIG=/config.conf -e EXPECT=/config.expect -e PORT_BASE="${PORT_BASE:-29000}" \
  hw-cxx:1 bash /x/trading_sim/sim.sh
