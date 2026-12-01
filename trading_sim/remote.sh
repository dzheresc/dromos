#!/bin/bash
# remote.sh HOST [-c CONFIG] [-o LOCAL_OUT]: run trading_sim natively on a build-pool host (zlab: g++, no Xilinx).
# Copies only what the run needs to a fresh ~/build/tsim-XXXX, runs under nice, fetches the output back and removes
# the remote directory (also on Ctrl-C / a dropped connection: a trap kills the run's own process group, recorded in
# $R/pgid at start, and removes the directory; nothing is killed by name or pattern).
# It refuses to start if the host is busy (load > 2), if any bench process (oec, exsim, trsim, exlog, trlog) runs,
# or if a bench port (9000, 9100, 9001, 9002, 9200) or one of the sim's own ports (PORT_BASE, default 29000) is
# bound: the sim binds 127.0.0.1 on PORT_BASE ports only, but a live bench session must never be disturbed.
# OEC_DIR as for run.sh.
set -u
HOST=$1; shift
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/.." && pwd)
CONFIG=$HERE/configs/default.conf; OUT=""
while [ $# -gt 0 ]; do
  case $1 in -c) CONFIG=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); shift 2 ;; -o) OUT=$2; shift 2 ;;
             -s) CONFIG=$HERE/configs/scenarios/$2.conf; shift 2 ;;
             *) echo "usage: $0 HOST [-c CONFIG] [-o OUT]" >&2; exit 2 ;; esac
done
OEC_DIR=$(cd "${OEC_DIR:-$ROOT/order_client}" && pwd)
[ -n "$OUT" ] || OUT=$(mktemp -d /tmp/trading_sim.XXXXXX)
mkdir -p "$OUT"
PB=${PORT_BASE:-29000}
load=$(ssh -o BatchMode=yes "$HOST" 'cut -d" " -f1 /proc/loadavg') || exit 2
awk -v l="$load" 'BEGIN { exit !(l > 2) }' && { echo "remote.sh: $HOST is busy (load $load), not starting" >&2; exit 2; }
busy=$(ssh -o BatchMode=yes "$HOST" "pgrep -a -x 'oec|exsim|trsim|exlog|trlog'; \
  ss -Hlun | awk '{print \$4}' | grep -E ':(9000|9100|9001|9002|9200|$PB|$((PB + 2))|$((PB + 100))|$((PB + 101))|$((PB + 200)))\$'")
if [ -n "$busy" ]; then
  echo "remote.sh: $HOST has a bench (or another sim) running, not starting:" >&2
  echo "$busy" | sed 's/^/  /' >&2
  exit 2
fi
R=$(ssh -o BatchMode=yes "$HOST" 'mkdir -p ~/build && mktemp -d ~/build/tsim-XXXX') || exit 2
SSH_PID=""
cleanup() {
  [ -n "$SSH_PID" ] && kill "$SSH_PID" 2>/dev/null
  # Signal the run's process group only if $R/pgid still exists (a normal finish removes it, so a PGID that the
  # system may have reused is never signalled) and every member of that group really is this run: its cwd or argv
  # lies under $R. Then TERM, a short grace, KILL, and the directory.
  ssh -o BatchMode=yes "$HOST" bash -s -- "$R" < "$HERE/remote_cleanup.sh"
}
trap 'cleanup; exit 130' INT TERM
trap cleanup EXIT
echo "remote.sh: $HOST:$R (load $load)"
tar -C "$ROOT" -c --exclude='*/build' ku5p_exchange/model ku5p_exchange/include k7_trader/model k7_trader/include \
  trading_sim | ssh -o BatchMode=yes "$HOST" "tar -C $R -x"
tar -C "$(dirname "$OEC_DIR")" -c --exclude=build "$(basename "$OEC_DIR")" | ssh -o BatchMode=yes "$HOST" "mkdir -p $R/oec && tar -C $R/oec -x"
scp -q "$CONFIG" "$HOST:$R/run.conf"
[ -f "${CONFIG%.conf}.expect" ] && scp -q "${CONFIG%.conf}.expect" "$HOST:$R/run.expect"
# in the background + wait: bash runs a trap only after a foreground command returns, but `wait` is interruptible,
# so Ctrl-C / TERM cleans up at once instead of after the whole run
# setsid -w: the run is its own session and process group (PGID = the shell that writes it), and ssh still waits
# After a normal return the same ssh removes $R/pgid, so the EXIT trap has nothing to signal.
ssh -o BatchMode=yes "$HOST" "cd $R && setsid -w bash -c 'echo \$\$ > $R/pgid; exec env PORT_BASE=$PB OEC_DIR=$R/oec/$(basename "$OEC_DIR") ./trading_sim/run.sh --native -c $R/run.conf -o $R/out'; rc=\$?; rm -f $R/pgid; exit \$rc" &
SSH_PID=$!
wait $SSH_PID
RC=$?
SSH_PID=""
ssh -o BatchMode=yes "$HOST" "tar -C $R/out -c --exclude=build ." | tar -C "$OUT" -x
echo "remote.sh: output in $OUT, exit $RC"
exit $RC
