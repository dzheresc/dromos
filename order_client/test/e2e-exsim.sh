#!/bin/bash
# e2e-exsim.sh - oec end to end against exsim (ku5p_exchange/model) on localhost.
# Usage: test/e2e-exsim.sh EXSIM [OUT_DIR] [FLOW_SECONDS]
#   EXSIM: path to build/exsim; OUT_DIR keeps the logs (default: a new temp dir); FLOW_SECONDS: 60.
# Ports 29000 (OE) / 29100 (MD) by default, so it does not collide with a default exsim on 9000/9100;
# set OE_PORT / MD_PORT to run a second copy at the same time.
# Processes that run at the same time write separate logs (a shared log would interleave two
# log_seq streams, which log-dump reports as gaps).
# Exit code: number of failed checks.
EXSIM=${1:?usage: e2e-exsim.sh EXSIM [OUT_DIR] [FLOW_SECONDS]}
OUT=${2:-$(mktemp -d "${TMPDIR:-/tmp}/oec-e2e.XXXXXX")}
FLOW_S=${3:-60}
B=$(cd "$(dirname "$0")/.." && pwd)/build
OEC=$B/oec
mkdir -p "$OUT" && cd "$OUT" || exit 1
OP=${OE_PORT:-29000}
MP=${MD_PORT:-29100}
fails=0
trap '' PIPE   # the EXIT trap may write to the fifo after exsim has quit
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1: $2"; fails=$((fails + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1" "$3"; fi; }
oec() { timeout $((FLOW_S + 60)) "$OEC" --host 127.0.0.1 --port $OP --md-port $MP --log "${LOG:-cl.log}" "$@"; }

mkfifo ctl
"$EXSIM" --bind 127.0.0.1 --port $OP --md 127.0.0.1:$MP --log ex.log < ctl > exsim.out 2>&1 &
EXPID=$!
exec 3> ctl   # keeps exsim's stdin open; commands are written to fd 3
trap '{ echo quit >&3; } 2>/dev/null; sleep 0.3; kill $EXPID 2>/dev/null; kill $(jobs -p) 2>/dev/null' EXIT
sleep 0.3
"$OEC" --md-port $MP --log md.log md --check --quiet --duration $((FLOW_S + 25)) > md.out 2>&1 &
MDPID=$!
for i in $(seq 1 100); do grep -q '^md: listening' md.out && break; sleep 0.05; done

echo "== single orders"
o=$(oec buy 0 10@10100 2>&1); r=$?
ref1=$(sed -n 's/.*A accept.* ref \([0-9]*\) .*/\1/p' <<< "$o")
check "buy DAY rests (A, ref $ref1)" '[ $r = 0 ] && [ -n "$ref1" ]' "$o"
o=$(oec --user 3 sell 0 4@10100 --ioc 2>&1); r=$?
check "IOC fully filled: A + E removed 4@10100 leaves 0, no C" \
  '[ $r = 0 ] && grep -q "E exec.* 4@10100(101.00) removed.* leaves 0" <<< "$o" && ! grep -q "C cancel" <<< "$o"' "$o"
o=$(oec --user 3 sell 0 10@101.00 --ioc 2>&1); r=$?
check "IOC partial: E 6 leaves 4, then C I 4" \
  '[ $r = 0 ] && grep -q "E exec.* 6@10100(101.00) removed.* leaves 4" <<< "$o" && grep -q "C cancel  sym 0 qty 4 reason I" <<< "$o"' "$o"
o=$(oec buy 0 1@5 2>&1)
check "reject P (price band)" 'grep -q "reason P" <<< "$o"' "$o"
o=$(oec buy 7 1@10100 2>&1)
check "reject S (symbol)" 'grep -q "reason S" <<< "$o"' "$o"
o=$(oec buy 0 1048576@10100 2>&1)
check "reject Q (qty > 2^20-1)" 'grep -q "reason Q" <<< "$o"' "$o"

echo "== cancel"
o=$(oec buy 1 5@10050 2>&1)
ref2=$(sed -n 's/.*A accept.* ref \([0-9]*\) .*/\1/p' <<< "$o")
o=$(oec --user 4 cancel 1 "$ref2" 2>&1); r=$?
check "cancel by another user: J W" '[ $r = 1 ] && grep -q "reason W" <<< "$o"' "$o"
o=$(oec cancel 0 "$ref2" 2>&1); r=$?
check "cancel with the wrong symbol: J R" '[ $r = 1 ] && grep -q "reason R" <<< "$o"' "$o"
o=$(oec cancel 1 "$ref2" 2>&1); r=$?
check "cancel: C U qty 5" '[ $r = 0 ] && grep -q "C cancel  sym 1 qty 5 reason U" <<< "$o"' "$o"
o=$(oec cancel 1 "$ref2" 2>&1); r=$?
check "cancel again: J R" '[ $r = 1 ] && grep -q "reason R" <<< "$o"' "$o"

echo "== halt / resume"
echo "halt 2" >&3; sleep 0.2
o=$(oec buy 2 1@10100 2>&1)
check "halted symbol: J H" 'grep -q "reason H" <<< "$o"' "$o"
echo "resume 2" >&3; sleep 0.2
o=$(oec buy 2 1@10100 2>&1)
check "resumed: A" 'grep -q "A accept" <<< "$o"' "$o"

echo "== batch"
cat > b.csv <<'EOF'
side,symbol,qty,price,tif,user,token
B,3,5,10000,DAY
S,3,5,10010,DAY
B,3,2,10010,IOC
S,3,1,9999,DAY
B,3,0,10000,DAY
S,3,3,100.05,DAY,5,4242
EOF
o=$(oec batch b.csv --pack 3 2>&1); r=$?
check "batch: 4 A, IOC fills 2@10010, J P, J Q, in 2 datagrams" \
  'grep -q "responses: A 4 " <<< "$o" && grep -q "J 2," <<< "$o" && grep -q "E exec    sym 3 B 2@10010" <<< "$o" && grep -q "reason P" <<< "$o" && grep -q "reason Q" <<< "$o" && grep -q "6 orders in 2 datagrams" <<< "$o"' "$(tail -3 <<< "$o")"

echo "== replay"
o=$(oec flow --replay "$B/../test/replay-example.csv" --cleanup 2>&1); r=$?
check "replay example: 4 orders, 2 cancels by #line (C U), cleanup, rc 0" \
  '[ $r = 0 ] && grep -q "sent O 4 X [2-9]" <<< "$o" && ! grep -q "skipped" <<< "$o" && grep -q "cleanup: done" <<< "$o"' "$(tail -4 <<< "$o")"

echo "== CLEAR while an order rests (C K to its session, MD epoch change)"
( sleep 0.5; echo clear >&3 ) &
o=$(oec --wait 1500 buy 1 7@10020 2>&1)
check "CLEAR: C K 7 arrives on the live session" 'grep -q "C cancel  sym 1 qty 7 reason K" <<< "$o"' "$o"
sleep 0.3

echo "== flow ${FLOW_S}s at 1000 msg/s + IOC taker (user 3, 20/s)"
python3 - "$FLOW_S" > taker.csv <<'PY'
import random, sys
random.seed(11)
n = int(sys.argv[1]) * 20
print("side,symbol,qty,price,tif")
for i in range(n):
    s = random.choice("BS")
    sym = random.randrange(4)
    px = 12048 + (3 if s == "B" else -3) + random.randrange(-2, 3)
    print("%s,%d,%d,%d,IOC" % (s, sym, random.randrange(1, 20), px))
PY
LOG=tk.log oec --user 3 batch taker.csv --rate 20 --quiet > taker.out 2>&1 &
TK=$!
LOG=flow.log oec flow --syms 0,1,2,3 --rate 1000 --duration "$FLOW_S" --seed 2026 --stats-ms 10000 > flow.out 2>&1; frc=$?
wait $TK; trc=$?
tail -4 flow.out
tail -2 taker.out
fills=$(sed -n 's/.*E \([0-9]*\) C .*/\1/p' flow.out | tail -1)
check "flow rc 0, cleanup left nothing open, 0 timeouts" \
  '[ $frc = 0 ] && grep -q "cleanup: done, nothing open" flow.out && grep -q "final .*open 0 | timeouts 0" flow.out' "rc $frc"
check "flow got fills from the taker (E $fills)" '[ "${fills:-0}" -gt 0 ]' "no fills"
check "taker: every IOC answered (rc 0)" '[ $trc = 0 ]' "$(tail -1 taker.out)"
rate=$(sed -n 's/^final .*(\([0-9]*\) msg\/s).*/\1/p' flow.out)
check "flow rate ~1000 msg/s (got $rate)" '[ "${rate:-0}" -ge 900 ]' "$rate"

echo "stats" >&3; sleep 0.3
wait $MDPID; mrc=$?
cat md.out | tail -1
check "md --check: 0 gaps, 0 L3 mismatches, epoch change seen" \
  'grep -q " 0 gaps" md.out && grep -q "L3 mismatches 0" md.out && grep -q "1 resets" md.out' "$(tail -1 md.out)"

{ echo quit >&3; } 2>/dev/null; sleep 0.5
echo "== log-dump: client logs (commands, flow, taker, md) + exsim merged"
"$OEC" log-dump cl.log flow.log tk.log md.log ex.log > merged.txt 2> merged.err
cat merged.err
check "log-dump: both files decode, no log_seq gaps" '! grep -q WARNING merged.err && [ $(wc -l < merged.txt) -gt 1000 ]' "$(cat merged.err)"
check "merged log interleaves client and exchange records" \
  'grep -q "^\[1\].* CL " merged.txt && grep -q "^\[4\].* EX " merged.txt' "missing a component"
echo "merged lines: $(wc -l < merged.txt)"
echo "logs in $OUT"
echo "$fails failed"
exit $fails
