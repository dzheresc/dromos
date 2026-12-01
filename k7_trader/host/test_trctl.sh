#!/bin/bash
# test_trctl.sh - trctl against a fake BAR (no hardware). Usage: ./test_trctl.sh build/trctl
T=$(readlink -f "${1:?usage: test_trctl.sh build/trctl}")
W=$(mktemp -d "${TMPDIR:-/tmp}/trctl-test.XXXXXX"); trap 'rm -rf "$W"' EXIT; cd "$W" || exit 1
fails=0; pass() { echo "PASS  $1"; }; fail() { echo "FAIL  $1: $2"; fails=$((fails + 1)); }
# fake BAR0 with the trader's reset values (k7_trader/README.md)
python3 - <<'PY'
import struct
b = bytearray(4096)
struct.pack_into('<II', b, 0, 0x4B375043, 0x00110001)
struct.pack_into('<I', b, 0xE0C, 0x1FF)
struct.pack_into('<IIIII', b, 0xE10, 0, 100, 1, 0x5500020 + 0x1, 0x024B)   # KILL, USER, RATE, EX_MAC_LO/HI
struct.pack_into('<I', b, 0xE1C, 0x55000201)
struct.pack_into('<I', b, 0xE28, 0x54524452); struct.pack_into('<I', b, 0xE2C, 1)
struct.pack_into('<II', b, 0xE38, 0x0A140002, 1000)
struct.pack_into('<IIII', b, 0xEF0, 21, 33, 6, 160); struct.pack_into('<I', b, 0xF00 + 4 * 6, 6)
open('bar', 'wb').write(b)
PY
reg() { python3 -c "import struct,sys; print(struct.unpack_from('<I', open('bar','rb').read(), int(sys.argv[1],0))[0])" "$1"; }
x() { timeout 10 "$T" --fake-bar bar "$@"; }

out=$(x show 2>&1); rc=$?
[ $rc = 0 ] && grep -q 'KILL off  USER 100  RATE 1/ms  ACK_TIMEOUT 1000 us' <<< "$out" && grep -q 'exchange 10.20.0.2  02:4B:55:00:02:01' <<< "$out" \
  && pass "show at reset" || fail "show" "$out"
out=$(x enable 1 on 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'fv, clip and max_pos must all be > 0' <<< "$out" && [ "$(reg 0xE70)" = 0 ] && pass "enable refused while clip/max_pos are 0" || fail "enable guard" "rc $rc: $out"
out=$(x set 1 fv=12050 edge=2 clip=5 max_pos=50 2>&1); rc=$?
[ $rc = 0 ] && [ "$(reg 0xE60)" = 12050 ] && [ "$(reg 0xE64)" = 2 ] && [ "$(reg 0xE68)" = 5 ] && [ "$(reg 0xE6C)" = 50 ] && [ "$(reg 0xE70)" = 0 ] \
  && pass "set 1: four parameters read back, stays disabled" || fail "set" "rc $rc: $out"
out=$(x enable 1 on 2>&1); rc=$?; [ $rc = 0 ] && [ "$(reg 0xE70)" = 1 ] && pass "enable 1 on" || fail "enable" "rc $rc: $out"
out=$(x -n set 1 edge=3 2>&1)
order=$(grep -o '[A-Z_]*\[1\] *= 0x[0-9A-F]*' <<< "$out" | tr -s ' ' | tr '\n' ';')
[ "$order" = "ENABLE[1] = 0x00000000;EDGE[1] = 0x00000003;ENABLE[1] = 0x00000001;" ] && [ "$(reg 0xE64)" = 2 ] \
  && pass "set on an enabled symbol: disable first, enable last (dry run, nothing written)" || fail "set order" "$order / $out"
out=$(x set 1 edge=3 2>&1); rc=$?
[ $rc = 0 ] && [ "$(reg 0xE64)" = 3 ] && [ "$(reg 0xE70)" = 1 ] && pass "set edge=3 while enabled: applied, re-enabled" || fail "set enabled" "rc $rc: $out"
out=$(x set 1 clip=0 2>&1); rc=$?
[ "$(reg 0xE70)" = 0 ] && grep -q 'left symbol 1 DISABLED: fv, clip or max_pos is 0' <<< "$out" && pass "clip=0 leaves the symbol disabled" || fail "clip=0" "$out"
x kill on > /dev/null 2>&1; k1=$(reg 0xE10); x kill off > /dev/null 2>&1; k0=$(reg 0xE10)
[ "$k1" = 1 ] && [ "$k0" = 0 ] && pass "kill on/off" || fail "kill" "$k1 $k0"
x user 70000 > /dev/null 2>&1; r1=$?; x rate 0 > /dev/null 2>&1; r2=$?; x user 101 > /dev/null 2>&1; r3=$?; x rate 20 > /dev/null 2>&1; r4=$?
[ $r1 = 2 ] && [ $r2 = 2 ] && [ $r3 = 0 ] && [ $r4 = 0 ] && [ "$(reg 0xE14)" = 101 ] && [ "$(reg 0xE18)" = 20 ] \
  && pass "user/rate validated (70000 and 0 refused), 101 and 20 applied" || fail "user/rate" "$r1 $r2 $r3 $r4"
x ex-ip 10.20.0.7 > /dev/null 2>&1; x ex-mac 02:4B:55:00:02:07 > /dev/null 2>&1; rc=$?
[ $rc = 0 ] && [ "$(reg 0xE38)" = $((0x0A140007)) ] && [ "$(reg 0xE1C)" = $((0x55000207)) ] && [ "$(reg 0xE20)" = $((0x024B)) ] \
  && pass "ex-ip / ex-mac" || fail "ex-ip/mac" "rc $rc"
out=$(x t2t-clear 2>&1); rc=$?
[ $rc = 0 ] && [ "$(reg 0xEF8)" = 0 ] && [ "$(reg 0xEF0)" = 4294967295 ] && [ "$(reg 0xF18)" = 0 ] && pass "t2t-clear: count 0, min 0xFFFFFFFF, histogram zeroed" || fail "t2t-clear" "rc $rc: $out"
setreg() { python3 -c "import struct,sys; b=bytearray(open('bar','rb').read()); struct.pack_into('<I', b, int(sys.argv[1],0), int(sys.argv[2],0)); open('bar','wb').write(b)" "$1" "$2"; }
# Read-back lag: writes apply 2 ms after they are issued (fake); trctl polls up to 10 ms.
out=$(timeout 10 "$T" --fake-bar bar --fake-apply-delay-us 2000 set 2 fv=12040 edge=1 clip=3 max_pos=20 2>&1); rc=$?
out2=$(timeout 10 "$T" --fake-bar bar --fake-apply-delay-us 2000 kill on 2>&1); r2=$?; k1=$(reg 0xE10)
out3=$(timeout 10 "$T" --fake-bar bar --fake-apply-delay-us 2000 kill off 2>&1); r3=$?; k0=$(reg 0xE10)
[ $rc = 0 ] && [ "$(reg 0xE80)" = 12040 ] && [ "$(reg 0xE8C)" = 20 ] && [ $r2 = 0 ] && [ "$k1" = 1 ] && [ $r3 = 0 ] && [ "$k0" = 0 ] \
  && pass "2 ms apply lag: read-back polled until applied (set, kill on, kill release)" || fail "lag" "rc $rc/$r2/$r3: $out $out3"
out=$(timeout 10 "$T" --fake-bar bar --fake-apply-delay-us 30000 rate 40 2>&1); rc=$?
[ $rc = 1 ] && grep -q 'FAIL 0xE18 RATE.*not applied' <<< "$out" && pass "30 ms lag (> 10 ms bound): FAIL not applied, rc 1" || fail "lag bound" "rc $rc: $out"
setreg 0xFFC 1   # fake: the next write is lost (write queue full)
out=$(x rate 30 2>&1); rc=$?
[ $rc = 1 ] && grep -q 'FAIL 0xE18 RATE.*write LOST' <<< "$out" && [ "$(reg 0xE18)" = 20 ] && [ "$(reg 0xFD0)" = 1 ] && [ $(( $(reg 0xE2C) & 2 )) = 2 ] \
  && pass "lost write (WR_LOST grew): reported, rc 1" || fail "write lost" "rc $rc: $out"
out=$(x show 2>&1)
grep -q "warning: STATUS says a register write was lost earlier (WR_LOST 1)" <<< "$out" && grep -q 'write lost)  WR_LOST 1' <<< "$out" \
  && pass "sticky STATUS bit 1 warned on the next run" || fail "sticky" "$out"
setreg 0xFFC 1
out=$(timeout 10 "$T" --fake-bar bar --fake-apply-delay-us 2000 user 105 2>&1); rc=$?
[ $rc = 1 ] && grep -q 'FAIL 0xE14 USER.*write LOST' <<< "$out" && [ "$(reg 0xFD0)" = 2 ] && pass "lost write found while polling a lagging read-back" || fail "lost + lag" "rc $rc: $out"
# fv must be > 0 to enable: fv = 0 (reset) with a small edge would sell down to -max_pos.
x set 3 clip=5 max_pos=10 > /dev/null 2>&1
out=$(x enable 3 on 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'fv, clip and max_pos must all be > 0' <<< "$out" && [ "$(reg 0xEB0)" = 0 ] && pass "enable refused while fv is 0" || fail "fv=0 enable" "rc $rc: $out"
x set 0 fv=100 clip=5 max_pos=10 > /dev/null 2>&1; x enable 0 on > /dev/null 2>&1
out=$(x set 0 fv=0 2>&1)
[ "$(reg 0xE50)" = 0 ] && grep -q 'left symbol 0 DISABLED: fv, clip or max_pos is 0' <<< "$out" && pass "set fv=0 on an enabled symbol leaves it disabled" || fail "fv=0 set" "$out"
# The disabling write is lost: abort before writing any parameter (the symbol may still trade).
x set 0 fv=100 > /dev/null 2>&1; x enable 0 on > /dev/null 2>&1; e0=$(reg 0xE44); setreg 0xFFC 1
out=$(x set 0 edge=9 2>&1); rc=$?
[ $rc = 1 ] && grep -q 'ABORT: symbol 0 could not be disabled; no parameter written' <<< "$out" && [ "$(reg 0xE44)" = "$e0" ] && [ "$(reg 0xE50)" = 1 ] \
  && pass "disable lost: set aborts, no parameter written, rc 1" || fail "disable lost" "rc $rc: $out"
# t2t-clear: the clear applies later than the write; the count is polled for ~100 ms.
python3 -c "import struct; b=bytearray(open('bar','rb').read()); struct.pack_into('<I', b, 0xEF8, 6); open('bar','wb').write(b)"
out=$(timeout 10 "$T" --fake-bar bar --fake-apply-delay-us 50000 t2t-clear 2>&1); rc=$?
[ $rc = 0 ] && [ "$(reg 0xEF8)" = 0 ] && pass "t2t-clear with a 50 ms lag: count polled to 0" || fail "t2t lag" "rc $rc: $out"
# One writer per card: a second trctl is refused while one writes; show and drainers are not locked.
python3 -c "import struct; b=bytearray(open('bar','rb').read()); struct.pack_into('<I', b, 0xEF8, 6); open('bar','wb').write(b)"
timeout 10 "$T" --fake-bar bar --fake-apply-delay-us 400000 t2t-clear > /dev/null 2>&1 &
W1=$!; sleep 0.03
out=$(x kill on 2>&1); r1=$?; out2=$(x show 2>&1); r2=$?
wait $W1
[ $r1 = 2 ] && grep -q 'another exctl/trctl is writing to this card' <<< "$out" && [ $r2 = 0 ] && pass "writer lock: second writer refused, show still runs" || fail "writer lock" "$r1/$r2: $out"
out=$(timeout 10 "$T" --fake-bar bar --expect-major 0x0005 show 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'is not k7_trader' <<< "$out" && pass "wrong VERSION family refused" || fail "identity" "rc $rc: $out"
echo "$fails failed"; exit $fails
