#!/bin/bash
# test_exctl.sh - exctl against a fake BAR (no hardware). Usage: ./test_exctl.sh build/exctl
T=$(readlink -f "${1:?usage: test_exctl.sh build/exctl}")
W=$(mktemp -d "${TMPDIR:-/tmp}/exctl-test.XXXXXX"); trap 'rm -rf "$W"' EXIT; cd "$W" || exit 1
fails=0; pass() { echo "PASS  $1"; }; fail() { echo "FAIL  $1: $2"; fails=$((fails + 1)); }
# fake BAR0 with the exchange's reset values (ku5p_exchange/README.md)
python3 - <<'PY'
import struct
b = bytearray(4096)
struct.pack_into('<II', b, 0, 0x4B555043, 0x00100001)
struct.pack_into('<I', b, 0xE0C, 0x1FF); struct.pack_into('<I', b, 0xE14, 1)
struct.pack_into('<I', b, 0xE28, 0x45584348); struct.pack_into('<I', b, 0xE38, 1)
for s in range(4): struct.pack_into('<I', b, 0xE40 + 0x10 * s, 10000)
for l, ip, hi, lo in ((1, 0x0A140001, 0x8000024B, 0x3700006E), (2, 0x0A1E0002, 0x8000248A, 0x076E19B0)):
    struct.pack_into('<IIII', b, 0xE80 + 0x10 * l, ip, lo, hi, 9100)
for l in (0, 3): struct.pack_into('<I', b, 0xE8C + 0x10 * l, 9100)
open('bar', 'wb').write(b)
PY
reg() { python3 -c "import struct,sys; print(struct.unpack_from('<I', open('bar','rb').read(), int(sys.argv[1],0))[0])" "$1"; }
setreg() { python3 -c "import struct,sys; b=bytearray(open('bar','rb').read()); struct.pack_into('<I', b, int(sys.argv[1],0), int(sys.argv[2],0)); open('bar','wb').write(b)" "$1" "$2"; }
x() { timeout 10 "$T" --fake-bar bar "$@"; }

out=$(x show 2>&1); rc=$?
[ $rc = 0 ] && grep -qE '^ +1 +10000 +14095 +-$' <<< "$out" && grep -qE '^ +2 +on +10.30.0.2 +24:8A:07:6E:19:B0 +9100$' <<< "$out" \
  && pass "show: bands and MD destinations at reset" || fail "show" "$out"
cp bar bar0; out=$(x -n band 1 12000 2>&1); cmp -s bar bar0 && grep -q 'would write 0xE50 BAND_BASE\[1\]' <<< "$out" \
  && pass "-n: dry run prints the write and changes nothing" || fail "dry run" "$out"
out=$(x band 1 12000 2>&1); rc=$?
[ $rc = 0 ] && [ "$(reg 0xE50)" = 12000 ] && grep -qE 'set  0xE50 BAND_BASE\[1\] +10000 -> 12000' <<< "$out" \
  && pass "band 1 12000 applied and read back" || fail "band" "rc $rc: $out"
setreg 0xF14 5
out=$(x band 1 13000 2>&1); rc=$?
[ $rc = 1 ] && [ "$(reg 0xE50)" = 12000 ] && grep -q 'FAIL 0xE50 BAND_BASE\[1\].*not applied' <<< "$out" && grep -q '5 orders rest' <<< "$out" \
  && pass "band refused while orders rest: read-back FAIL, rc 1" || fail "band refused" "rc $rc: $out"
out=$(x halt 2 on 2>&1); r1=$?; h1=$(reg 0xE64); x halt 2 off > /dev/null 2>&1; h0=$(reg 0xE64)
[ $r1 = 0 ] && [ "$h1" = 1 ] && [ "$h0" = 0 ] && pass "halt 2 on/off (reads the applied state)" || fail "halt" "$r1 $h1 $h0: $out"
out=$(timeout 10 "$T" --fake-bar bar --fake-apply-delay-us 3000 halt 3 on 2>&1); rc=$?
[ $rc = 0 ] && [ "$(reg 0xE74)" = 1 ] && pass "halt with a 3 ms apply lag: read-back polled" || fail "halt lag" "rc $rc: $out"
x halt 3 off > /dev/null 2>&1
out=$(x clear 2>&1); rc=$?
[ $rc = 2 ] && grep -q "exctl clear --yes" <<< "$out" && [ "$(reg 0xE38)" = 1 ] && pass "clear without --yes refused, nothing written" || fail "clear guard" "rc $rc: $out"
out=$(x clear --yes 2>&1); rc=$?
[ $rc = 0 ] && grep -q 'CLEAR done: epoch 1 -> 2, 5 resting orders canceled' <<< "$out" && [ "$(reg 0xE38)" = 2 ] && [ "$(reg 0xE10)" = 0 ] \
  && pass "clear --yes: CLR! written, epoch 1 -> 2" || fail "clear" "rc $rc: $out"
out=$(x -n md 2 ip=10.30.0.9 2>&1)
order=$(grep -o 'MD_DST_[A-Z_]*\[2\] *= 0x[0-9A-F]*' <<< "$out" | tr -s ' ' | tr '\n' ';')
[ "$order" = "MD_DST_MAC_HI[2] = 0x0000248A;MD_DST_IP[2] = 0x0A1E0009;MD_DST_MAC_HI[2] = 0x8000248A;" ] \
  && pass "md: an enabled lane is disabled first and re-enabled last" || fail "md order" "$order"
out=$(x md 0 ip=10.40.0.2 mac=02:AA:BB:CC:DD:EE port=9200 on 2>&1); rc=$?
[ $rc = 0 ] && [ "$(reg 0xE80)" = $((0x0A280002)) ] && [ "$(reg 0xE84)" = $((0xBBCCDDEE)) ] && [ "$(reg 0xE88)" = $((0x800002AA)) ] && [ "$(reg 0xE8C)" = 9200 ] \
  && pass "md 0: ip/mac/port written and enabled" || fail "md 0" "rc $rc: $out"
x snap-ms 2000 > /dev/null 2>&1; r1=$?; x snap-ms 5 > /dev/null 2>&1; r2=$?
[ $r1 = 2 ] && [ $r2 = 0 ] && [ "$(reg 0xE14)" = 5 ] && pass "snap-ms: 2000 refused, 5 applied" || fail "snap-ms" "$r1 $r2 $(reg 0xE14)"
x log-ctrl 0x01,0x05 > /dev/null 2>&1; [ "$(reg 0xE0C)" = 17 ] && pass "log-ctrl 0x01,0x05 -> 0x11" || fail "log-ctrl" "$(reg 0xE0C)"
# The lane-disable write fails: abort before writing any field (MD could go to a half-written dest).
setreg 0xFFC 1
out=$(x md 2 ip=10.30.0.77 2>&1); rc=$?
[ $rc = 1 ] && grep -q 'ABORT: lane 2 could not be disabled; no field written' <<< "$out" && [ "$(reg 0xEA0)" = $((0x0A1E0002)) ] && [ $(( $(reg 0xEA8) >> 31 )) = 1 ] \
  && pass "lane disable fails: md aborts, no field written, rc 1" || fail "lane abort" "rc $rc: $out"
# One writer per card: a second exctl is refused while clear --yes waits; show still runs.
timeout 10 "$T" --fake-bar bar --fake-apply-delay-us 3000000 clear --yes > /dev/null 2>&1 &
W1=$!; sleep 0.2
out=$(x halt 0 on 2>&1); r1=$?; x show > /dev/null 2>&1; r2=$?
wait $W1
[ $r1 = 2 ] && grep -q 'another exctl/trctl is writing to this card' <<< "$out" && [ $r2 = 0 ] && [ "$(reg 0xE44)" = 0 ] \
  && pass "writer lock: second writer refused, show still runs" || fail "writer lock" "$r1/$r2: $out"
setreg 0xE28 0x54524452; out=$(x show 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'is not ku5p_exchange' <<< "$out" && pass "wrong MAGIC (a trader) refused" || fail "identity" "rc $rc: $out"
echo "$fails failed"; exit $fails
