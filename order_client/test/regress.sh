#!/bin/bash
# regress.sh - oec regression tests against oec-stub on localhost (no exchange needed).
# Usage: test/regress.sh [build dir]   (default: build next to this script's parent)
# Each case starts its own stub on its own port pair, so sessions never leak between cases. Ports
# come from a per-run base (REGRESS_PORT_BASE, default derived from the PID), and oec uses a per-run
# --src-port, so two copies of this script can run at the same time (e.g. author and reviewer).
# Exit code: number of failed cases.
B=${1:-$(cd "$(dirname "$0")/.." && pwd)/build}
OEC=$B/oec
STUB=$B/oec-stub
W=$(mktemp -d "${TMPDIR:-/tmp}/oec-regress.XXXXXX")
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$W"' EXIT
cd "$W" || exit 1
fails=0
BASE=${REGRESS_PORT_BASE:-$((20000 + ($$ % 400) * 100))}
port=$BASE
SRCP=$((BASE + 99))   # oec's source port for this run (9000 + user would collide across runs)

pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1: $2"; fails=$((fails + 1)); }

# start_stub ARGS...: starts a stub on a new port pair; sets OP (OE port), MP (MD port), SPID.
start_stub() {
  local try
  for try in 1 2 3 4 5 6 7 8; do
    port=$((port + 2))
    OP=$port
    MP=$((port + 1))
    "$STUB" --port "$OP" --md-port "$MP" "$@" > stub.out 2> stub.err &
    SPID=$!
    sleep 0.2
    kill -0 "$SPID" 2>/dev/null && return 0   # running: its bind worked
    echo "note: stub could not start on port $OP ($(head -1 stub.err)); trying the next pair" >&2
  done
  echo "FATAL: no free port pair for the stub" >&2
  exit 99
}
# stop_stub: stops the stub and sets REST to its resting order count. Must run in this shell, not
# in $(...): only the parent shell can wait for the stub, and without the wait stub.out may still be
# empty when it is read.
stop_stub() {
  kill -TERM "$SPID" 2>/dev/null
  wait "$SPID" 2>/dev/null
  REST=$(sed -n 's/^resting //p' stub.out)
}
# wait_ready FILE: until oec md has bound its socket (its "md: listening" line), max 5 s.
wait_ready() {
  local i
  for i in $(seq 1 100); do grep -q '^md: listening' "$1" 2>/dev/null && return 0; sleep 0.05; done
  echo "note: md did not report listening in $1" >&2
  return 1
}
oec() { timeout 30 "$OEC" --host 127.0.0.1 --port "$OP" --md-port "$MP" --src-port "$SRCP" --log "${LOG:-cl.log}" "$@"; }

# 1. Numbers are decimal: a leading zero is not octal (review MEDIUM 1).
start_stub
printf 'side,symbol,qty,price,tif\nB,0,010,010100,DAY\nS,0,3,0x2774,DAY\n' > oct.csv
out=$(oec batch oct.csv 2>&1)
if grep -q 'B DAY 10@10100(' <<< "$out" && grep -q 'S DAY 3@10100(' <<< "$out"; then pass "decimal parsing (010 = 10, 0x2774 = 10100)"
else fail "decimal parsing" "$(grep '^->' <<< "$out")"; fi
out=$(oec buy 0 010@010100 2>&1)
grep -q '10@10100(' <<< "$out" && pass "decimal parsing on the command line" || fail "decimal parsing CLI" "$out"
oec buy 0 1@1x2 > /dev/null 2>&1; [ $? -eq 2 ] && pass "trailing junk rejected" || fail "trailing junk" "accepted"
stop_stub > /dev/null

# 2. A late 'A' (after --timeout) is canceled at once; nothing rests after flow (MEDIUM 2, 3).
start_stub --delay-every 7 --delay-ms 400
out=$(oec flow --rate 300 --duration 2 --timeout 150 --seed 1 2>&1); rc=$?
stop_stub; rest=$REST
late=$(sed -n "s/^flow: \([0-9]*\) late 'A's.*/\1/p" <<< "$out")
if [ "$rc" = 0 ] && [ "$rest" = 0 ] && [ "${late:-0}" -gt 0 ]; then pass "late 'A' canceled on arrival ($late late, 0 resting)"
else fail "late 'A'" "rc $rc, resting $rest, late ${late:-0}; $(tail -3 <<< "$out")"; fi

# 3. Cleanup loops until nothing is open: orders sent but unacked when cleanup starts (MEDIUM 3).
start_stub --delay-every 2 --delay-ms 300
out=$(oec flow --rate 400 --duration 0.5 --timeout 1000 --seed 2 2>&1); rc=$?
stop_stub; rest=$REST
if [ "$rc" = 0 ] && [ "$rest" = 0 ] && grep -q 'cleanup: done, nothing open' <<< "$out"; then pass "cleanup covers orders acked during cleanup"
else fail "cleanup loop" "rc $rc, resting $rest; $(tail -3 <<< "$out")"; fi

# 4. A 'J' (not 'R') to a cancel keeps the order tracked; it is retried and canceled (LOW).
#    The stub rejects the first cancel of every 3rd ref (a transient 'W').
start_stub --reject-first-cancel 3
out=$(oec flow --rate 300 --duration 1.5 --seed 3 2>&1); rc=$?
stop_stub; rest=$REST
rej=$("$OEC" log-dump cl.log 2>/dev/null | grep -c 'cancel-rejected')
if [ "$rc" = 0 ] && [ "$rest" = 0 ] && [ "$rej" -gt 0 ]; then pass "cancel 'J' 'W' keeps the order ($rej rejects, 0 resting)"
else fail "cancel J W" "rc $rc, resting $rest, rejects $rej; $(tail -3 <<< "$out")"; fi

# 4b. Cancels that always fail: bounded cleanup with a clear report and rc 1.
start_stub --reject-all-cancels
out=$(oec flow --rate 300 --duration 0.5 --seed 4 2>&1); rc=$?
stop_stub; rest=$REST
if [ "$rc" = 1 ] && grep -q 'cleanup incomplete' <<< "$out" && [ "$rest" -gt 0 ]; then pass "stuck cancels: bounded cleanup, reported, rc 1 ($rest rest)"
else fail "stuck cancels" "rc $rc, resting $rest; $(tail -2 <<< "$out")"; fi

# 5. The MD port is exclusive: a second listener fails loudly (LOW).
start_stub
oec md --duration 2 --quiet > md1.out 2>&1 &
M1=$!
wait_ready md1.out
out=$(oec md --duration 1 --quiet 2>&1); rc=$?
wait $M1
stop_stub > /dev/null
if [ "$rc" != 0 ] && grep -q 'in use' <<< "$out"; then pass "second md listener refused"
else fail "md port exclusive" "rc $rc: $out"; fi

# 6. batch is paced by default (10k msg/s) and gets every answer (LOW). Loopback UDP can still drop
#    under CPU load (net.core.rmem_max caps the socket buffers), so a lost answer only passes if a
#    socket drop counter (stub's OE socket or oec's) accounts for it. Both counters include drops after
#    the last datagram read (SO_MEMINFO at the end; SO_RXQ_OVFL alone missed those under load), and the
#    timeout is 2 s, so a slow answer on a loaded host is not mistaken for a lost one.
start_stub
python3 -c "
print('side,symbol,qty,price,tif')
for i in range(3000): print('B,%d,1,%d,DAY' % (i % 4, 10000 + i % 4096))" > big.csv
out=$(LOG=pace.log oec batch big.csv --quiet --timeout 2000 2>&1); rc=$?
stop_stub > /dev/null
# Pacing from oec's own send timestamps (OE-out header records), not the wall clock around the run:
# the schedule is absolute (from just before the first send), so the last send is >= 2999 gaps
# (299.9 ms) after it however loaded the host is, less any delay of the first send itself; the bound
# is 290 ms. Unpaced, 3000 sends take a few ms.
ms=$(python3 - pace.log <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
ts = [struct.unpack_from('<Q', d, i)[0] for i in range(0, len(d) - 63, 64)
      if d[i + 9] == 5 and struct.unpack_from('<H', d, i + 12)[0] == 2 and d[i + 34] > 0]  # header count (msg offset 2): not the session heartbeat
print(int((ts[-1] - ts[0]) / 1e6) if len(ts) > 1 else 0, len(ts))
PY
)
nd=${ms#* }; ms=${ms%% *}
sdrop=$(sed -n 's/^rx_dropped //p' stub.out)
odrop=$(sed -n 's/.*receive socket drops \([0-9]*\).*/\1/p' <<< "$out")
nA=$(sed -n 's/^responses: A \([0-9]*\) .*/\1/p' <<< "$out")
nT=$(sed -n 's/.*timeouts \([0-9]*\)$/\1/p' <<< "$out")
if [ "$nd" = 3000 ] && [ "$ms" -ge 290 ] && [ "$((nA + nT))" = 3000 ] && [ "$nT" = "$((sdrop + odrop))" ]; then
  pass "batch paced: 3000 orders sent over $ms ms (oec's send ts), $nA A, $nT lost = socket drops (stub $sdrop, oec $odrop)"
else fail "batch pacing" "$nd sends over $ms ms, A $nA timeouts $nT, socket drops stub $sdrop oec $odrop: $(tail -1 <<< "$out")"; fi

# 7. A snapshot between an event's L3 and its 'Q' is not a mismatch (LOW).
start_stub --split-md
oec md --check --duration 2.5 --quiet > md.out 2>&1 &
M1=$!
wait_ready md.out
oec flow --rate 300 --duration 1.5 --seed 5 --quiet > /dev/null 2>&1
wait $M1; mrc=$?
stop_stub > /dev/null
if [ "$mrc" = 0 ] && grep -q 'L3 mismatches 0' md.out; then pass "split MD around a snapshot: no false mismatch"
else fail "split MD" "rc $mrc: $(tail -1 md.out)"; fi

# 8. Basics still work: buy, IOC, cancel, reject.
start_stub
o1=$(oec buy 0 10@10100 2>&1); r1=$?
ref=$(sed -n 's/.*A accept.* ref \([0-9]*\) .*/\1/p' <<< "$o1")
o2=$(oec sell 1 5@10100 --ioc 2>&1); r2=$?
o3=$(oec cancel 0 "$ref" 2>&1); r3=$?
o4=$(oec cancel 0 "$ref" 2>&1); r4=$?
stop_stub > /dev/null
if [ "$r1$r2$r3$r4" = 0001 ] && grep -q 'reason I' <<< "$o2" && grep -q 'reason U' <<< "$o3" && grep -q 'reason R' <<< "$o4"; then
  pass "buy / IOC / cancel / cancel-unknown"
else fail "basics" "rc $r1$r2$r3$r4"; fi

# 9. --seed: the random draws (ladder prices after the mid walk, sizes, tokens) repeat. Flow reacts
#    to responses, so with responses the sequence is timing-dependent by design; with a silent stub
#    (--no-respond) every decision depends on the seed alone. Compare the first 40 orders.
seq_of() { "$OEC" log-dump "$1" --kind 2 2>/dev/null | grep 'OE-out  O' | sed 's/^[0-9]* //; s/ \[.*//' | cut -c24- | head -40; }
for k in 1 2; do
  start_stub --no-respond
  LOG=s$k.log oec flow --syms 0,1,2,3 --rate 200 --duration 0.5 --timeout 60000 --no-cleanup --seed 42 --quiet > /dev/null 2>&1
  stop_stub > /dev/null
done
n1=$(seq_of s1.log | wc -l)
if [ "$n1" = 40 ] && diff <(seq_of s1.log) <(seq_of s2.log) > /dev/null; then pass "--seed 42 twice (silent stub): first 40 orders identical (prices, sizes, tokens)"
else fail "seed determinism" "$n1 orders, diff: $(diff <(seq_of s1.log) <(seq_of s2.log) | head -2)"; fi

# 10. The first response carries the request latency in aux (log-dump "lat N ns").
start_stub
LOG=lat.log oec buy 0 1@10100 > /dev/null 2>&1
stop_stub > /dev/null
if "$OEC" log-dump lat.log 2>/dev/null | grep -q 'A accept.* lat [0-9]* ns'; then pass "aux latency on the first response"
else fail "aux latency" "$("$OEC" log-dump lat.log 2>/dev/null | grep 'OE-in' | head -1)"; fi

# 11. A sequenced MD datagram with count = 0 (not a snapshot): no out-of-bounds read, no seq change.
#     Run with OEC_MD=build/oec-asan (inside hw-cxx:1) to have ASan check the read.
start_stub
MDBIN=${OEC_MD:-$OEC}
timeout 10 "$MDBIN" --md-port "$((BASE + 90))" --log md0.log md --check --duration 1.2 > md0.out 2>&1 &
M1=$!
wait_ready md0.out
python3 - "$((BASE + 90))" <<'PY'
import socket, struct, sys, time
port = int(sys.argv[1])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
def dg(seq, msgs, flags=0):
    ts = time.time_ns() & ((1 << 48) - 1)
    h = struct.pack('<HBBIBB', 0x444D, len(msgs), 2, seq, 1, flags) + ts.to_bytes(6, 'little')
    s.sendto(h + b''.join(msgs), ('127.0.0.1', port))
def q(sym):  # empty top of book
    return struct.pack('<BBHHHIIIIQ', ord('Q'), 0, 0, sym, 0, 0, 0, 0, 0, 0)
dg(1, [q(0)]); dg(2, []); dg(2, [q(1)]); dg(3, [])
PY
wait $M1; mrc=$?
stop_stub > /dev/null
if [ "$mrc" = 0 ] && grep -q '2 messages.* 0 gaps.* 0 backwards' md0.out && ! grep -q 'ERROR: AddressSanitizer\|runtime error' md0.out; then
  pass "count=0 sequenced MD datagram ($( [ -n "$OEC_MD" ] && echo ASan || echo plain))"
else fail "count=0 MD" "rc $mrc: $(grep -m2 -E 'md:|Sanitizer|runtime error' md0.out)"; fi

# 12. log-dump decodes the FPGA register-write record (kind 0x20 code 0x0100) of exlog/trlog logs.
python3 - <<'PY'
import struct
rec = struct.pack('<QBBBBHHIIHHI', 5, 1, 0x20, 0, 0, 0x0100, 0, 1, 0xE0C, 0, 0, 0x800001FF) + bytes(32)
open('regw.log', 'wb').write(rec)
PY
"$OEC" log-dump regw.log 2>/dev/null | grep -q 'EX .*STATE  reg write 0xE0C = 0x800001FF$' && pass "log-dump: register write record" \
  || fail "log-dump reg write" "$("$OEC" log-dump regw.log 2>&1)"

# 13. md joining mid-stream: the first datagram is not seq 1, so the L3 check is turned off instead
#     of reporting false mismatches for orders it never saw (verif's E2E finding).
start_stub
oec buy 0 5@10100 > /dev/null 2>&1     # MD seq 1-2 go out before md listens
oec md --check --duration 1.5 --quiet > mj.out 2>&1 &
M1=$!
wait_ready mj.out
ref=$("$OEC" log-dump cl.log 2>/dev/null | sed -n 's/.*A accept  sym 0 B DAY 5@10100.* ref \([0-9]*\) .*/\1/p' | tail -1)
oec cancel 0 "$ref" > /dev/null 2>&1   # MD 'X' for an order md never saw
wait $M1; mrc=$?
stop_stub > /dev/null
if grep -q 'joined mid-stream at seq 3' mj.out && grep -q 'L3 mismatches 0' mj.out && [ "$mrc" = 0 ]; then pass "md joined mid-stream: L3 check off, no false mismatch"
else fail "md mid-stream" "rc $mrc: $(cat mj.out | head -3)"; fi

# 14. Duplicate OE response datagrams (seq behind the expected one) are dropped and logged; a gap is
#     logged and still processed.
start_stub --dup-every 3
python3 -c "
print('side,symbol,qty,price,tif')
for i in range(30): print('B,%d,1,%d,IOC' % (i % 4, 10000 + i))" > dup.csv
out=$(oec batch dup.csv --quiet 2>&1); rc=$?
stop_stub > /dev/null
nd=$(sed -n 's/.*duplicate responses dropped \([0-9]*\),.*/\1/p' <<< "$out")
logged=$("$OEC" log-dump cl.log 2>/dev/null | grep -c 'oe-duplicate-dropped')
if [ $rc = 0 ] && grep -q 'responses: A 30 E 0 C 30 J 0, filled qty 0, unmatched 0, timeouts 0' <<< "$out" && [ "${nd:-0}" -ge 9 ] && [ "$logged" -ge "$nd" ]; then
  pass "duplicate response datagrams dropped ($nd) and logged; each order answered once"
else fail "duplicates" "rc $rc, dropped ${nd:-?}, logged $logged: $(grep -E 'responses|batch' <<< "$out")"; fi

# 15. Response numbering restart (more than 1024 behind, same epoch): logged, resynced, processed.
#     The stub starts the session at seq 5000 and restarts at 1 with the 10th response datagram.
start_stub --seq-start 5000 --seq-restart-at 10
out=$(oec batch dup.csv --quiet 2>&1); rc=$?
stop_stub > /dev/null
nr=$(sed -n 's/.*seq restarts \([0-9]*\)$/\1/p' <<< "$out")
if [ $rc = 0 ] && grep -q 'responses: A 30 E 0 C 30 J 0, filled qty 0, unmatched 0, timeouts 0' <<< "$out" && [ "$nr" = 1 ] \
   && grep -q 'duplicate responses dropped 0' <<< "$out" && "$OEC" log-dump cl.log 2>/dev/null | grep -q 'oe-seq-restart'; then
  pass "seq 1 after seq 5000: restart logged, resynced, all 30 orders answered"
else fail "seq restart" "rc $rc, restarts ${nr:-?}: $(grep -E 'responses|batch|restart' <<< "$out" | head -3)"; fi

# 16. Early restart: seq 1 while only a few messages had been numbered (behind by < 1024) is a restart,
#     not a duplicate. The stub restarts at 1 with the 5th response datagram of a fresh session.
start_stub --seq-restart-at 5
out=$(oec batch dup.csv --quiet 2>&1); rc=$?
stop_stub > /dev/null
if [ $rc = 0 ] && grep -q 'responses: A 30 E 0 C 30 J 0, filled qty 0, unmatched 0, timeouts 0' <<< "$out" && grep -q 'seq restarts 1$' <<< "$out" \
   && grep -q 'duplicate responses dropped 0' <<< "$out"; then pass "early restart (seq 1, few messages behind): resynced, not dropped"
else fail "early restart" "rc $rc: $(grep -E 'responses|batch' <<< "$out")"; fi

# 17. A duplicate of the seq-1 datagram (same header ts48) is a duplicate, not a restart: with every
#     response datagram sent twice, each order is answered once and no restart is logged. (Case 16
#     covers the other outcome: a new seq-1 datagram with a different ts48 is a restart.)
start_stub --dup-every 1
out=$(oec batch dup.csv --quiet 2>&1); rc=$?
stop_stub > /dev/null
nd=$(sed -n 's/.*duplicate responses dropped \([0-9]*\),.*/\1/p' <<< "$out")
if [ $rc = 0 ] && grep -q 'responses: A 30 E 0 C 30 J 0, filled qty 0, unmatched 0, timeouts 0' <<< "$out" && grep -q 'seq restarts 0$' <<< "$out" && [ "${nd:-0}" -ge 30 ]; then
  pass "duplicate of the seq-1 datagram (same ts48): dropped, no restart ($nd duplicates)"
else fail "seq-1 duplicate" "rc $rc: $(grep -E 'responses|batch' <<< "$out")"; fi

# 18. Option drift: every option the source parses is in `oec --help` or some `oec CMD --help`, and
#     in README.md; `oec CMD --help` prints without running the command (no log, no socket).
SRC=$(cd "$(dirname "$OEC")/../src" && pwd)
parsed=$(grep -ohE '(flag|str|u32|i64|dbl)\("--?[a-z0-9-]+"' "$SRC"/*.cpp | sed -E 's/.*\("//; s/"$//';
         grep -ohE 's == "--[a-z-]+"' "$SRC"/logdump.cpp | sed -E 's/.*"(--[a-z-]+)"/\1/')
mkdir -p helpdir; cd helpdir || exit 1
helps=$("$OEC" --help 2>&1; for c in buy sell cancel batch flow md log-dump; do timeout 2 "$OEC" $c --help 2>&1; echo "rc=$?"; done)
cd ..
missing=""; for o in $(sort -u <<< "$parsed"); do grep -qe "$o\b" <<< "$helps" || missing="$missing $o"; done
undoc=""; for o in $(sort -u <<< "$parsed"); do grep -qe "$o\b" "$SRC/../README.md" || undoc="$undoc $o"; done
if [ -z "$missing" ] && [ -z "$undoc" ] && [ "$(grep -c '^rc=0$' <<< "$helps")" = 7 ] && [ -z "$(ls helpdir)" ]; then
  pass "every parsed option ($(sort -u <<< "$parsed" | wc -l)) is in --help and README; CMD --help runs nothing"
else fail "option drift" "not in --help:${missing:- -} not in README:${undoc:- -} helpdir: $(ls helpdir | tr '\n' ' ')"; fi

# 19. Sending commands need an explicit target (--host / --host default / OEC_HOST); without one they
#     refuse before opening a log or socket. md only listens and says how to stop.
mkdir -p tgt; cd tgt || exit 1
out=$(env -u OEC_HOST "$OEC" --port "$OP" buy 0 1@10100 2>&1); r1=$?
out2=$(env -u OEC_HOST timeout 5 "$OEC" flow --duration 0.2 2>&1); r2=$?
cd ..
start_stub
out3=$(cd tgt && OEC_HOST=127.0.0.1 timeout 10 "$OEC" --port "$OP" --src-port "$SRCP" --log ../tg.log buy 0 1@10100 2>&1); r3=$?
stop_stub > /dev/null
start_stub
out5=$(OEC_HOST=127.0.0.1 timeout 10 "$OEC" -q --port "$OP" --src-port "$SRCP" --no-log buy 0 1@10100 2>&1)
stop_stub > /dev/null
out4=$(timeout 1 "$OEC" --md-port "$((BASE + 91))" --no-log md --quiet 2>&1)
if [ $r1 = 2 ] && [ $r2 = 2 ] && grep -q 'no target exchange' <<< "$out" && grep -q 'Nothing was sent' <<< "$out2" && [ -z "$(ls tgt)" ] \
   && [ $r3 = 0 ] && grep -q 'target 127.0.0.1:[0-9]* (OEC_HOST)' <<< "$out3" && grep -q 'A accept' <<< "$out3" \
   && grep -q 'md: listening on 0.0.0.0:[0-9]* (Ctrl-C to stop)' <<< "$out4" && grep -q 'target 127.0.0.1:[0-9]* (OEC_HOST)' <<< "$out5"; then
  pass "no target: buy/flow refuse (nothing sent, no log); OEC_HOST works; the target line prints even with -q; md says Ctrl-C to stop"
else fail "explicit target" "$r1/$r2/$r3: $out | $out2 | $out3 | $out4 | -q: $out5 | $(ls tgt)"; fi

# 20. The log ring never drops and never hands out a slot before its record is written (review of
#     #69, mutants L1/L4): flow logs into a FIFO whose reader starts 2.5 s late, through a 256-record
#     ring (OEC_LOG_RING), so the ring is full for over a second. Every log_seq 1..N must arrive once,
#     in order, N = the count oec reports, and the records must show the stall (a gap >= 0.5 s).
start_stub
mkfifo ring.fifo
( sleep 2.5; cat ) < ring.fifo > ring.log &
RD=$!
out=$(OEC_LOG_RING=256 LOG=ring.fifo oec flow --syms 0,1 --rate 5000 --duration 3 --timeout 60000 --seed 3 2>&1); rc=$?
wait $RD
stop_stub > /dev/null
n=$(sed -n 's/^log: \([0-9]*\) records.*/\1/p' <<< "$out")
chk=$(python3 - ring.log "${n:-0}" <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
n = len(d) // 64
seqs = [struct.unpack_from('<I', d, i * 64 + 16)[0] for i in range(n)]
ts = [struct.unpack_from('<Q', d, i * 64)[0] for i in range(n)]
gap = max((b - a for a, b in zip(ts, ts[1:])), default=0) / 1e9
ok = len(d) % 64 == 0 and seqs == list(range(1, n + 1)) and n == int(sys.argv[2]) and gap >= 0.5
print('ok' if ok else 'bad', n, 'records, seq in order:', seqs == list(range(1, n + 1)), 'max gap %.2f s' % gap)
PY
)
if [ $rc = 0 ] && [ "${chk%% *}" = ok ]; then pass "log ring full for > 1 s (late FIFO reader): ${chk#ok }"
else fail "log ring" "rc $rc, reported ${n:-?}: $chk"; fi

# 21. md logs kernel socket drops (0x30 code 12; review of #69, mutant M3; review of #72, D1/D2/D4).
#     Three rounds: md is stopped (SIGSTOP) while a burst larger than its receive buffer arrives, and
#     continued. Rounds 1 and 2 then get a few more datagrams (the drop count rides on the next
#     datagram queued after the loss); round 3 gets nothing more, so only the end-of-run check
#     (SO_MEMINFO) sees its drops. Each round must give its own record (>= 3), and the records must
#     add up to the summary's count (each carries the new drops, not the running total).
MP2=$((BASE + 92))
"$OEC" --md-port "$MP2" --bind 127.0.0.1 --log mdd.log md --quiet --duration 6 > mdd.out 2>&1 &
MDP=$!   # md itself (not under timeout: SIGSTOP must reach it); --duration ends it
wait_ready mdd.out
kill -STOP $MDP
burst() { python3 - "$MP2" "$1" <<'PY'
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 23)   # what md asks for; the kernel caps it the same way
n = int(sys.argv[2]) or 4 * s.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF) // 256
for i in range(n): s.sendto(bytes(48), ('127.0.0.1', int(sys.argv[1])))
PY
}
for round in 1 2 3; do
  [ $round = 1 ] || kill -STOP $MDP
  burst 0
  kill -CONT $MDP
  sleep 0.3
  [ $round = 3 ] || { burst 5; sleep 0.2; }
done
wait $MDP
nd=$(sed -n 's/.*socket drops \([0-9]*\).*/\1/p' mdd.out)
recs=$("$OEC" log-dump mdd.log 2>/dev/null | sed -n 's/.*socket-drop w20 \([0-9]*\) .*/\1/p')
logged=$(awk '{ s += $1 } END { if (NR) print s }' <<< "$recs")
nrec=$(grep -c . <<< "$recs")
if [ "${nd:-0}" -gt 0 ] && [ "$nrec" -ge 3 ] && [ "${logged:-0}" = "$nd" ]; then
  pass "md socket drops logged: $nd in the summary, $nd in $nrec 0x30/12 records (incl. the end-of-run check)"
else fail "md drop records" "summary ${nd:-?}, logged ${logged:-none} in $nrec records: $(tail -1 mdd.out)"; fi

# 22. Flow's decisions for a seed, against a stub that answers at once, at a rate slow enough that
#     every answer is in before the next slot (review of #69: catches ladder and live-order index
#     mutants F2/F3, which the other cases miss). The sequence of decision records (0x10; log_seq
#     and ts stripped) must equal test/flow-seed11.dec. When flow's decision logic changes on
#     purpose, regenerate that file with the command below and review the diff.
start_stub
LOG=dec.log oec flow --syms 0,1 --rate 100 --duration 3 --walk-hz 20 --seed 11 --quiet > /dev/null 2>&1; rc=$?
stop_stub > /dev/null
dec_of() { "$OEC" log-dump "$1" --kind 16 2>/dev/null | sed -n 's/.* DECIDE /DECIDE /p'; }
DEC=$(cd "$(dirname "$OEC")/../test" && pwd)/flow-seed11.dec
if [ $rc = 0 ] && diff <(dec_of dec.log) "$DEC" > dec.diff; then pass "seeded flow decisions = test/flow-seed11.dec ($(wc -l < "$DEC") records)"
else fail "seeded flow decisions" "rc $rc, first differences: $(head -4 dec.diff | tr '\n' ' ')"; fi

# 23. md's records about a datagram carry its receive ts (review of #72, mutants E1/E2/E3). The
#     stimulus is injected directly and deterministically: 2000 sequenced MD datagrams (one 'Q'
#     each) at ~1300/s, with one seq skipped every 40 datagrams, so md must see exactly 50 gaps. Every
#     gap record (0x30 code 3) must have exactly the ts of the header record of the datagram that
#     showed the gap, and no record (stats included) may be stamped later than a record that follows
#     it by more than 1 ms. If the stimulus does not arrive intact (md saw socket drops or not exactly
#     50 gaps: an overloaded host), the case says so and retries, up to 3 attempts, then FAILS with
#     "stimulus not delivered": it never passes on a stream it didn't get.
MP4=$((BASE + 94))
ts_res=""
for attempt in 1 2 3; do
  "$OEC" --md-port "$MP4" --bind 127.0.0.1 --log mdts$attempt.log md --quiet --duration 3.5 > mdts.out 2>&1 &
  M1=$!
  wait_ready mdts.out
  python3 - "$MP4" <<'PY'
import socket, struct, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
seq, t0 = 1, time.time()
for i in range(2000):
    hdr = struct.pack('<HBBIBB6s', 0x444D, 1, 2, seq, 1, 0, bytes(6))   # MD, count 1, version 2, epoch 1
    s.sendto(hdr + b'Q' + bytes(31), ('127.0.0.1', int(sys.argv[1])))
    seq += 2 if i % 40 == 19 else 1                                    # 50 skipped seqs, each followed
    while time.time() < t0 + (i + 1) / 1300: time.sleep(0.0002)
PY
  wait $M1
  drops=$(sed -n 's/.*socket drops \([0-9]*\).*/\1/p' mdts.out)
  ngap=$(sed -n 's/.* \([0-9]*\) gaps (.*/\1/p' mdts.out)
  if [ "${drops:-x}" = 0 ] && [ "${ngap:-x}" = 50 ]; then
    ts_res=$(python3 - mdts$attempt.log <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
recs = [(struct.unpack_from('<Q', d, i)[0], d[i + 9], struct.unpack_from('<H', d, i + 12)[0]) for i in range(0, len(d) - 63, 64)]
gaps = bad = 0; hdr = None; run = 0; late = 0; stats = 0
for ts, kind, code in recs:
    if kind == 0x05: hdr = ts
    if kind == 0x30 and code == 3:
        gaps += 1; bad += hdr is None or ts != hdr
    if kind == 0x40: stats += 1
    if run - ts > 1000000: late += 1
    run = max(run, ts)
ok = gaps == 50 and bad == 0 and late == 0 and stats >= 2
print('ok' if ok else 'bad', '%d gap records, %d not at their datagram ts, %d records > 1 ms out of order, %d stats records' % (gaps, bad, late, stats))
PY
)
    break
  fi
  echo "note: case 23 attempt $attempt: stimulus not delivered intact (md: ${ngap:-?} gaps, ${drops:-?} socket drops; want 50, 0): retrying" >&2
done
if [ -z "$ts_res" ]; then fail "md event ts" "stimulus not delivered: 3 attempts, md never got the 2000-datagram stream intact ($(tail -1 mdts.out))"
elif [ "${ts_res%% *}" = ok ]; then pass "md event ts = receive ts: ${ts_res#ok } (attempt $attempt)"
else fail "md event ts" "$ts_res"; fi

# 24. A log that can't be written fails loudly (review of #72, mutants W1/W3/W4): with --log
#     /dev/full, buy (sync log) and flow (writer thread) must exit 1 and report every record as not
#     written (the same N as their "log: N records" line).
start_stub
full_ok=""
for cmd in "buy 0 1@10100" "flow --rate 100 --duration 0.3 --seed 9"; do
  o=$(LOG=/dev/full oec $cmd 2>&1); r=$?
  n=$(sed -n 's/^log: \([0-9]*\) records.*/\1/p' <<< "$o")
  lost=$(sed -n 's/.*: \([0-9]*\) records not written$/\1/p' <<< "$o")
  if [ $r = 1 ] && [ -n "$n" ] && [ "$n" -gt 0 ] && [ "$lost" = "$n" ] && grep -q 'records are being lost' <<< "$o"; then full_ok="$full_ok ${cmd%% *}:$n"
  else full_ok="$full_ok ${cmd%% *}:FAIL(rc $r, log $n, lost ${lost:-none})"; fi
done
stop_stub > /dev/null
if ! grep -q FAIL <<< "$full_ok"; then pass "log on /dev/full: exit 1, every record reported lost ($full_ok )"
else fail "log write errors" "$full_ok"; fi

# 25. batch counts the drops after its last read (review of #72, mutant D3): a fake exchange takes
#     oec's first datagram, stops oec (SIGSTOP), floods its socket past the receive buffer,
#     continues it, and sends nothing more. The batch summary must count drops (> 0, from the
#     end-of-run SO_MEMINFO check) and the 0x30/12 records must add up to them.
OP3=$((BASE + 93))
printf 'side,symbol,qty,price,tif\nB,0,1,10100,DAY\n' > one.csv
python3 - "$OP3" <<'PY' > fake.out 2>&1 &
import os, signal, socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(('127.0.0.1', int(sys.argv[1])))
s.settimeout(10)
_, peer = s.recvfrom(2048)                      # oec's session heartbeat (or its order)
for _ in range(200):
    if os.path.exists('bpid') and open('bpid').read().strip(): break
    time.sleep(0.01)
pid = int(open('bpid').read())
os.kill(pid, signal.SIGSTOP)
r = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 22)   # what oec asks for; capped the same way
n = 4 * r.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF) // 256
for i in range(n): s.sendto(bytes(48), peer)
os.kill(pid, signal.SIGCONT)
print('sent', n)
PY
FK=$!
sleep 0.3
rm -f bpid
"$OEC" --host 127.0.0.1 --port "$OP3" --src-port "$SRCP" --log bd.log batch one.csv --quiet --timeout 1000 > bd.out 2>&1 &
echo $! > bpid
wait $!
wait $FK
nd=$(sed -n 's/.*receive socket drops \([0-9]*\),.*/\1/p' bd.out)
logged=$("$OEC" log-dump bd.log 2>/dev/null | sed -n 's/.*socket-drop w20 \([0-9]*\) .*/\1/p' | awk '{ s += $1 } END { if (NR) print s }')
if [ "${nd:-0}" -gt 0 ] && [ "${logged:-0}" = "$nd" ]; then pass "batch end-of-run drops: $nd in the summary, $nd in 0x30/12 records ($(cat fake.out))"
else fail "batch end-of-run drops" "summary ${nd:-?}, logged ${logged:-none}: $(cat fake.out) | $(grep batch: bd.out)"; fi

# 26. flow counts the drops after its last read too (review of #76, mutant D5: both sync_drops()
#     calls in flow.cpp removed). As case 25, but for flow: a fake exchange takes flow's first
#     datagram, stops flow, floods its socket past the receive buffer, continues it and never answers.
#     Every flood datagram must be accounted for: read (a malformed record, 0x30 code 4) or dropped
#     (0x30 code 12 records, which only the end-of-run SO_MEMINFO check can produce here).
OP5=$((BASE + 95))
python3 - "$OP5" <<'PY' > fakef.out 2>&1 &
import os, signal, socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(('127.0.0.1', int(sys.argv[1])))
s.settimeout(10)
_, peer = s.recvfrom(2048)
for _ in range(200):
    if os.path.exists('fpid') and open('fpid').read().strip(): break
    time.sleep(0.01)
pid = int(open('fpid').read())
os.kill(pid, signal.SIGSTOP)
r = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 22)   # what oec asks for; capped the same way
n = 4 * r.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF) // 256
for i in range(n): s.sendto(bytes(48), peer)
os.kill(pid, signal.SIGCONT)
print(n)
PY
FK=$!
sleep 0.3
rm -f fpid
"$OEC" --host 127.0.0.1 --port "$OP5" --src-port "$SRCP" --log fd.log flow --rate 50 --duration 0.5 --timeout 300 --no-cleanup --seed 4 --quiet > fd.out 2>&1 &
echo $! > fpid
wait $!
wait $FK
sent=$(cat fakef.out)
read nmal ndrop nrec <<< "$("$OEC" log-dump fd.log 2>/dev/null | awk '/ERROR  code 4 /{m++} /socket-drop w20/{for(i=1;i<NF;i++) if($i=="w20") d+=$(i+1); r++} END {print m+0, d+0, r+0}')"
if [ "$nrec" -ge 1 ] && [ "$ndrop" -gt 0 ] && [ "$((nmal + ndrop))" = "${sent:-x}" ]; then
  pass "flow end-of-run drops: $sent sent = $nmal read + $ndrop dropped ($nrec 0x30/12 record)"
else fail "flow end-of-run drops" "sent ${sent:-?}, read $nmal, dropped $ndrop in $nrec records: $(grep -E 'dropped|final' fd.out | head -2)"; fi

# 27. md's stats record ts (review-2 of #76: its mutants "always now", "3 ms early" and "no look at
#     the queue in the stats branch" passed every case). A stats record must not be stamped earlier
#     than a record before it or later than the record after it (50 us slack). The stimulus makes
#     md's main thread stall where that matters: md --top writes its screen into a FIFO with a 4 KB
#     pipe whose reader reads nothing for 3.5 s, so from ~1.3 s on md blocks in a draw while MD
#     datagrams (500/s, injected directly) queue up behind it. md was idle when that draw began, so
#     the stats record that fell due at 2 s (written when the draw returns) must take the first
#     queued datagram's receive ts, not "now". Precondition, asserted: at least one stats record was
#     stamped from the queue (ts = the next record's ts); if none was (the pipe didn't shrink, the
#     stall missed the 1 s marks), the case says so and retries, up to 3 attempts, then FAILS with
#     "stimulus not delivered".
MP6=$((BASE + 96))
st_res=""
for attempt in 1 2 3; do
  mkfifo top$attempt.fifo
  python3 - top$attempt.fifo <<'PY' &
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDONLY)
try: fcntl.fcntl(fd, 1031, 4096)   # F_SETPIPE_SZ: a 4 KB pipe, so md's draws block
except OSError: pass
time.sleep(3.5)                    # md's draws fill the pipe in ~1.3 s and then block until here
while os.read(fd, 65536): pass
PY
  RDR=$!
  "$OEC" --md-port "$MP6" --bind 127.0.0.1 --log mdst$attempt.log md --top --duration 5 > top$attempt.fifo 2> mdst.err &
  M1=$!
  wait_ready mdst.err
  python3 - "$MP6" <<'PY'
import socket, struct, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
t0 = time.time()
for i in range(1800):
    hdr = struct.pack('<HBBIBB6s', 0x444D, 1, 2, i + 1, 1, 0, bytes(6))   # MD, count 1, version 2, epoch 1
    s.sendto(hdr + b'Q' + bytes(31), ('127.0.0.1', int(sys.argv[1])))
    while time.time() < t0 + (i + 1) / 500: time.sleep(0.0005)
PY
  wait $M1
  wait $RDR
  st_res=$(python3 - mdst$attempt.log <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
recs = [(struct.unpack_from('<Q', d, i)[0], d[i + 9], struct.unpack_from('<H', d, i + 12)[0],
         struct.unpack_from('<H', d, i + 24)[0]) for i in range(0, len(d) - 63, 64)]
slack = 50000
stats = bad = queued = 0
for j, (ts, kind, code, w24) in enumerate(recs):
    if kind != 0x40 or code != 2 or w24 != 0 or j == 0 or j + 1 >= len(recs): continue   # periodic md stats only
    stats += 1
    if recs[j - 1][0] > ts + slack or ts > recs[j + 1][0] + slack: bad += 1
    if ts == recs[j + 1][0]: queued += 1
print('bad' if bad or not stats else 'ok' if queued else 'nostim',
      '%d stats records, %d out of order (> 50 us), %d stamped from the queue' % (stats, bad, queued))
PY
)
  [ "${st_res%% *}" = nostim ] || break
  echo "note: case 27 attempt $attempt: stimulus not delivered (no stats record fell in a stalled draw: ${st_res#nostim }): retrying" >&2
done
case "${st_res%% *}" in
  ok) pass "md stats ts: ${st_res#ok } (attempt $attempt)" ;;
  nostim) fail "md stats ts" "stimulus not delivered: 3 attempts, ${st_res#nostim }" ;;
  *) fail "md stats ts" "${st_res#bad }" ;;
esac

echo "$fails failed"
exit $fails
