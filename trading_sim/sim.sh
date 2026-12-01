#!/bin/bash
# sim.sh - the inside of run.sh (needs g++): builds, runs, collects, checks. Env: ROOT, OEC_DIR, OUT, CONFIG.
set -u
B=$OUT/build
mkdir -p "$B" "$OUT/logs"
# config defaults, then the config file (bash syntax)
DURATION=10; SYMS=0,1; FLOW_ARGS="--rate 500 --seed 7"; TRADER_ARGS=""; SCHEDULE=""; EX_SCHEDULE=""; EXSIM_ARGS=""
MERGE=full; FLOW_MUST_PASS=1
# Every process binds 127.0.0.1 on ports off the bench's defaults, so a sim never collides with a live bench
# (9000/9100/9001/9002/9200): OE = PORT_BASE, oec md = +100, trader MD = +101, flow source = +2, trader source = +200.
PORT_BASE=${PORT_BASE:-29000}
source "$CONFIG"
cp "$CONFIG" "$OUT/config.conf"
P_OE=$PORT_BASE; P_MD_OEC=$((PORT_BASE + 100)); P_MD_TR=$((PORT_BASE + 101)); P_FLOW=$((PORT_BASE + 2)); P_TR=$((PORT_BASE + 200))
echo "== build"
cp -r "$OEC_DIR" "$B/order_client" && rm -rf "$B/order_client/build"
make -s -C "$B/order_client" build/oec > "$B/oec.build.log" 2>&1 || { cat "$B/oec.build.log"; exit 2; }
make -s -C "$ROOT/ku5p_exchange/model" OBJ="$B/ex" "$B/ex/exsim" > "$B/ex.build.log" 2>&1 || { cat "$B/ex.build.log"; exit 2; }
make -s -C "$ROOT/k7_trader/model" OBJ="$B/tr" "$B/tr/trsim" > "$B/tr.build.log" 2>&1 || { cat "$B/tr.build.log"; exit 2; }
g++ -std=c++17 -O2 -Wall -Wextra -Werror -o "$B/simcheck" "$ROOT/trading_sim/simcheck.cpp" || exit 2
OEC=$B/order_client/build/oec
L=$OUT/logs
echo "== run (${DURATION}s of flow)"
rm -f "$B/exctl" "$B/trctl"; mkfifo "$B/exctl" "$B/trctl"
# --fault-port: exsim's test-only faults (EXSIM_ARGS --drop-oe-every / --delay-oe-us) hit the trader's session
( "$B/ex/exsim" --bind 127.0.0.1 --port $P_OE --md-dest 127.0.0.1:$P_MD_OEC --md-dest 127.0.0.1:$P_MD_TR --fault-port $P_TR \
    --log "$L/exsim.log" $EXSIM_ARGS \
    < "$B/exctl" > "$OUT/exsim.out" 2>&1 ) &
exec 3>"$B/exctl"
sleep 0.3
# --foreground: timeout must not move oec into its own process group (remote.sh kills the run by its PGID)
timeout --foreground $((DURATION + 10)) "$OEC" --host 127.0.0.1 --port $P_OE --bind 127.0.0.1 --md-port $P_MD_OEC --log "$L/md.log" md --check \
  --duration $((DURATION + 4)) > "$OUT/md.out" 2>&1 &
MD_PID=$!
sleep 0.5   # md must be bound before the first MD message
T0=$(date +%s.%N)
timeout --foreground $((DURATION + 15)) "$OEC" --host 127.0.0.1 --port $P_OE --bind 127.0.0.1 --src-port $P_FLOW --log "$L/flow.log" flow --syms $SYMS --duration $DURATION $FLOW_ARGS \
  > "$OUT/flow.out" 2>&1 &
FLOW_PID=$!
sleep 1
( "$B/tr/trsim" --host 127.0.0.1 --port $P_OE --bind 127.0.0.1 --src-port $P_TR --md-bind 127.0.0.1:$P_MD_TR --log "$L/trsim.log" $TRADER_ARGS < "$B/trctl" > "$OUT/trsim.out" 2>&1 ) &
exec 4>"$B/trctl"
# schedules: "t_s:command; ..." relative to the flow start, for trsim (SCHEDULE) and exsim (EX_SCHEDULE)
play() {  # fd, schedule
  local fd=$1 IFS=';' e
  for e in $2; do
    local t=${e%%:*} c=${e#*:}
    t=${t// /}
    local now; now=$(date +%s.%N)
    local wait; wait=$(awk -v a="$T0" -v b="$now" -v t="$t" 'BEGIN { w = a + t - b; print (w > 0 ? w : 0) }')
    sleep "$wait"
    echo "$c" >&$fd
    echo "  t=${t}s -> $([ $fd = 3 ] && echo exsim || echo trsim): $c"
  done
}
play 4 "$SCHEDULE" &
P1=$!
play 3 "$EX_SCHEDULE" &
P2=$!
wait $FLOW_PID; FLOW_RC=$?
wait $P1 $P2 2>/dev/null
echo stats >&4; echo quit >&4; exec 4>&-
wait $MD_PID; MD_RC=$?
echo stats >&3; echo quit >&3; exec 3>&-
wait
echo "  flow exit $FLOW_RC, md exit $MD_RC"
echo "== merge ($MERGE)"
case $MERGE in   # full: merged.txt; gz: merged.txt.gz (long runs: ~7 MB/s of text uncompressed); off: none
  full) "$OEC" log-dump "$L/exsim.log" "$L/flow.log" "$L/md.log" "$L/trsim.log" > "$OUT/merged.txt" 2>&1 || echo "  log-dump failed"
        echo "  $(wc -l < "$OUT/merged.txt") lines -> merged.txt" ;;
  gz)   "$OEC" log-dump "$L/exsim.log" "$L/flow.log" "$L/md.log" "$L/trsim.log" 2>&1 | gzip -1 > "$OUT/merged.txt.gz"
        echo "  -> merged.txt.gz ($(du -h "$OUT/merged.txt.gz" | cut -f1))" ;;
  *)    echo "  skipped (decode later: oec log-dump logs/*.log)" ;;
esac
echo "== check"
EXP=""
if [ -s "${EXPECT:-/dev/null}" ]; then cp "$EXPECT" "$OUT/config.expect"; EXP="--expect $OUT/config.expect"; fi
"$B/simcheck" --trader-port $P_TR --json "$OUT/summary.json" $EXP "$L/exsim.log" "$L/trsim.log" "$L/flow.log" "$L/md.log" | tee "$OUT/summary.txt"
RC=${PIPESTATUS[0]}
if [ $FLOW_RC != 0 ]; then
  if [ "$FLOW_MUST_PASS" = 1 ]; then echo "FAIL: oec flow exited $FLOW_RC"; RC=1; else echo "note: oec flow exited $FLOW_RC (allowed by the scenario)"; fi
fi
exit $RC
