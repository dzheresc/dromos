#!/bin/bash
# test_fake.sh - tests exlog / trlog against a fake BAR (no hardware). Byte-identical copies in
# ku5p_exchange/host/ and k7_trader/host/.
# Usage: ./test_fake.sh build/exlog|build/trlog [REAL_LOG]
#   REAL_LOG (optional): a real log of this component (e.g. exsim's ex.log) to push through the fake
#   FIFO as well. Exit code: number of failed checks.
TOOL=$(readlink -f "${1:?usage: test_fake.sh build/TOOL [REAL_LOG]}")
REAL=${2:-}
case "$(basename "$TOOL")" in
  exlog) ID=0x4B555043; MAJOR=0x0010; MAGIC=0x45584348; COMP=1 ;;
  trlog) ID=0x4B375043; MAJOR=0x0011; MAGIC=0x54524452; COMP=2 ;;
  *) echo "unknown tool $TOOL"; exit 1 ;;
esac
W=$(mktemp -d "${TMPDIR:-/tmp}/fpgalog-test.XXXXXX")
trap 'rm -rf "$W"' EXIT
cd "$W" || exit 1
fails=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1: $2"; fails=$((fails + 1)); }

# mkbar FILE ID VERSION [MAGIC [DROPS]]: a 4 KB fake BAR0 (LOG_CTRL = 0x1ff).
mkbar() {
  python3 - "$@" "$MAGIC" <<'PY'
import struct, sys
f, ident, ver = sys.argv[1], int(sys.argv[2], 0), int(sys.argv[3], 0)
magic = int(sys.argv[4], 0)
drops = int(sys.argv[5], 0) if len(sys.argv) > 6 else 0
b = bytearray(4096)
struct.pack_into('<II', b, 0, ident, ver)
struct.pack_into('<II', b, 0xE08, drops, 0x1FF)
struct.pack_into('<I', b, 0xE28, magic)
open(f, 'wb').write(b)
PY
}
reg() { python3 -c "import struct,sys; print(hex(struct.unpack_from('<I', open(sys.argv[1],'rb').read(), int(sys.argv[2],0))[0]))" "$@"; }
# mkrecs FILE N COMP: N records, log_seq 1..N, a mix of OE 'O' copies, headers and stats.
mkrecs() {
  python3 - "$@" <<'PY'
import struct, sys
f, n, comp = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
out = bytearray()
for i in range(1, n + 1):
    kind = (1, 5, 2, 0x40)[i % 4]
    msg = bytearray(32)
    # Requests ('O') travel OE-in on the exchange and OE-out elsewhere; responses ('A') the other way.
    request = (kind == 1) == (comp == 1)
    if kind in (1, 2) and request:  # 'O': side B, DAY, sym i%4, user 7, token i, price 10000+i%4096, qty 1+i%9
        struct.pack_into('<BBBBHHIII', msg, 0, ord('O'), ord('B'), 0, 0, i % 4, 7, i, 10000 + i % 4096, 1 + i % 9)
    elif kind in (1, 2):            # 'A' for the same order, ref = i
        struct.pack_into('<BBBBHHIIIIQ', msg, 0, ord('A'), ord('B'), 0, 0, i % 4, 7, i, 10000 + i % 4096,
                         1 + i % 9, i, 0)
    elif kind == 5:
        struct.pack_into('<HBBIBB', msg, 0, 0x454F, 1, 2, i, 1, 0)
    rec = struct.pack('<QBBBBHHIIHHI', 1000 * i, comp, kind, 2, 0, 1 if kind == 5 else 0, i % 65536, i,
                      0x0A1E0002, 9001, 0, 7 if kind == 2 else 0) + bytes(msg)
    assert len(rec) == 64
    out += rec
open(f, 'wb').write(out)
PY
}
run() { timeout 30 "$TOOL" --fake-bar bar "$@"; }

N=20000
mkbar bar $ID $(printf '0x%04x0003' $MAJOR)
mkrecs recs $N $COMP

# 1. Identification: wrong ID, wrong VERSION family and an all-ones BAR are refused before any
#    LOG_DATA read; --expect-major overrides the family.
mkbar badid 0x12345678 $(printf '0x%04x0003' $MAJOR)
out=$(timeout 10 "$TOOL" --fake-bar badid --fake-fifo recs -o x 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'is not' <<< "$out" && [ ! -s x ] && pass "wrong ID refused" || fail "wrong ID" "rc $rc: $out"
mkbar badver $ID 0x00050001
out=$(timeout 10 "$TOOL" --fake-bar badver --fake-fifo recs -o x 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'VERSION 0x00050001 .*is not' <<< "$out" && pass "wrong VERSION family refused" || fail "wrong VERSION" "rc $rc: $out"
out=$(timeout 10 "$TOOL" --fake-bar badver --fake-fifo recs --expect-major 0x0005 -o x2 2>&1); rc=$?
[ $rc = 0 ] && [ "$(stat -c %s x2)" = $((N * 64)) ] && pass "--expect-major 0x0005 accepted" || fail "--expect-major" "rc $rc: $out"
mkbar badmagic $ID $(printf '0x%04x0003' $MAJOR) 0x11111111
out=$(timeout 10 "$TOOL" --fake-bar badmagic --fake-fifo recs -o x3 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'MAGIC 0x11111111 is not' <<< "$out" && [ ! -s x3 ] && pass "wrong MAGIC refused" || fail "wrong MAGIC" "rc $rc: $out"
mkbar ones 0xFFFFFFFF 0xFFFFFFFF
out=$(timeout 10 "$TOOL" --fake-bar ones 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'all-ones' <<< "$out" && pass "all-ones BAR refused (link down)" || fail "all-ones" "rc $rc: $out"

# 2. Drain once: raw output is byte-identical, decode has one line per record, rc 0.
out=$(run --fake-fifo recs -o raw1 --decode 2> err1 > dec1); rc=$?
if [ $rc = 0 ] && cmp -s recs raw1 && [ "$(wc -l < dec1)" = $N ] && grep -q "$N records.*gaps 0" err1; then pass "drain: $N records byte-identical, $N decoded lines"
else fail "drain" "rc $rc, $(cat err1 | tail -1)"; fi
# record 4 is OE-in, record 2 OE-out (kind = (1, 5, 2, 0x40)[i % 4])
if [ $COMP = 1 ]; then IN='O enter   sym 0 B DAY 5@10004 user 7 tok 4'; OUTM='A accept  sym 2 B DAY 3@10002 user 7 tok 2 ref 2'
else IN='A accept  sym 0 B DAY 5@10004 user 7 tok 4 ref 4'; OUTM='O enter   sym 2 B DAY 3@10002 user 7 tok 2'; fi
! grep -q ' ? ' dec1 && grep -q "OE-in  $IN \[10.30.0.2:9001\]" dec1 \
  && grep -q "OE-out $OUTM \[10.30.0.2:9001\] lat 7 cyc" dec1 \
  && grep -q 'HDR    in  OE(454f) v2 count 1 seq 1 epoch 1' dec1 \
  && pass "decode: OE copies, peer, aux latency, header" || fail "decode" "$(sed -n 1,4p dec1)"

# 3. Records trickle in (7 per LOG_COUNT read) while --follow polls: nothing lost or duplicated.
out=$(run --fake-fifo recs --fake-visible 7 --follow --duration 1.5 --interval-us 10 -o raw2 2>&1); rc=$?
cmp -s recs raw2 && [ $rc = 0 ] && pass "trickle (7/read) with --follow: byte-identical" || fail "trickle" "rc $rc: $(tail -1 <<< "$out")"

# 4. FIFO full: every 100th record dropped. Warning, rc 1, and the output is exactly the surviving
#    records. LOG_DROPS counts all N/100 drops; log_seq shows one gap fewer, because the drop of the
#    very last record has no later record to reveal it: LOG_SEQ (last assigned) shows it.
out=$(run --fake-fifo recs --fake-drop-every 100 --fake-visible 50 --follow --duration 1.5 --interval-us 10 -o raw3 2>&1); rc=$?
python3 - <<'PY' > expect3
import sys
d = open('recs', 'rb').read()
sys.stdout.buffer.write(b''.join(d[i*64:(i+1)*64] for i in range(len(d)//64) if (i + 1) % 100 != 0))
PY
want=$((N / 100))
if [ $rc = 1 ] && cmp -s expect3 raw3 && grep -q "gaps $((want - 1)) ($((want - 1)) lost), LOG_CLEAR gaps 0, lost after the last record 1 (LOG_SEQ $N), LOG_DROPS 0 -> $want (+$want)" <<< "$out" && grep -q 'WARNING log_seq gap' <<< "$out"; then
  pass "drops: LOG_DROPS +$want = $((want - 1)) log_seq gaps + 1 tail drop seen via LOG_SEQ, rc 1, survivors byte-identical"
else fail "drops" "rc $rc: $(tail -1 <<< "$out")"; fi

# 4b. An idle backlog: every record already numbered when the drainer starts (all preloaded), every
#     100th dropped before it ran. Those gaps (and the tail drop) are pre-start: reported on their
#     own line with LOG_DROPS at start, no WARNING, rc 0. With DMA the same.
mkbar bar4b $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 30 "$TOOL" --fake-bar bar4b --fake-fifo recs --fake-drop-every 100 --fake-preload $N -o raw4b 2>&1); rc=$?
mkbar dbar4b $ID $(printf '0x%04x0003' $MAJOR)
out2=$(timeout 30 "$TOOL" --fake-bar dbar4b --fake-dma --fake-fifo recs --fake-drop-every 100 --fake-preload $N -o draw4b 2>&1); rc2=$?
if [ $rc = 0 ] && [ $rc2 = 0 ] && cmp -s expect3 raw4b && cmp -s expect3 draw4b \
   && grep -q "$((N / 100)) records were dropped before this drainer started (idle backlog: FIFO full; LOG_DROPS $((N / 100)) at start)" <<< "$out" \
   && grep -q "gaps 0 (0 lost), LOG_CLEAR gaps 0, lost after the last record 0" <<< "$out" && ! grep -q WARNING <<< "$out" \
   && grep -q "$((N / 100)) records were dropped before this drainer started" <<< "$out2" && ! grep -q WARNING <<< "$out2"; then
  pass "pre-start backlog drops ($((N / 100))): own line, LOG_DROPS at start, rc 0 (PIO and DMA)"
else fail "pre-start gaps" "rc $rc/$rc2: $(tail -2 <<< "$out") | $(tail -2 <<< "$out2")"; fi
# --strict: the same backlog counts as loss (rc 1), for scripts that look at the exit code only
mkbar bar4s $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 30 "$TOOL" --fake-bar bar4s --fake-fifo recs --fake-drop-every 100 --fake-preload $N --strict -o raw4s 2>&1); rc=$?
if [ $rc = 1 ] && cmp -s expect3 raw4s && grep -q "$((N / 100)) records were dropped before this drainer started.*counted as loss (--strict)" <<< "$out"; then
  pass "--strict: pre-start drops count as loss (rc 1)"
else fail "--strict" "rc $rc: $(grep -E 'before this|records in' <<< "$out")"; fi
# a backlog with drops, and more drops while draining: the pre-start part is still not loss, the rest is (rc 1)
mkbar bar4c $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 30 "$TOOL" --fake-bar bar4c --fake-fifo recs --fake-drop-every 100 --fake-preload 5000 --fake-visible 50 --follow --duration 1.5 --interval-us 10 -o raw4c 2>&1); rc=$?
if [ $rc = 1 ] && cmp -s expect3 raw4c && grep -q "50 records were dropped before this drainer started" <<< "$out" \
   && grep -q "gaps 149 (149 lost), LOG_CLEAR gaps 0, lost after the last record 1 (LOG_SEQ $N), LOG_DROPS 50 -> 200 (+150)" <<< "$out"; then
  pass "pre-start 50 + 150 while draining: 50 reported apart, 150 = gaps 149 + tail 1 = LOG_DROPS +150, rc 1"
else fail "pre-start + during" "rc $rc: $(grep -E 'before this|records in' <<< "$out")"; fi

# 4d. The boundary: the first record numbered after the start (LOG_SEQ at start + 1) dropped while
#     draining is loss, not backlog. 99 records waiting, then every 100th dropped as the rest arrive.
mkbar bar4d $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 30 "$TOOL" --fake-bar bar4d --fake-fifo recs --fake-drop-every 100 --fake-preload 99 --fake-visible 50 --follow --duration 1.5 --interval-us 10 -o raw4d 2>&1); rc=$?
if [ $rc = 1 ] && cmp -s expect3 raw4d && ! grep -q 'dropped before this drainer started' <<< "$out" \
   && grep -q "gaps 199 (199 lost), LOG_CLEAR gaps 0, lost after the last record 1 (LOG_SEQ $N), LOG_DROPS 0 -> 200 (+200)" <<< "$out"; then
  pass "pre-start boundary: LOG_SEQ at start 99, seq 100 dropped while draining = loss (rc 1, nothing pre-start)"
else fail "pre-start boundary" "rc $rc: $(grep -E 'before this|records in' <<< "$out")"; fi

# 4e. The start-up window: records that arrive between the tool's start and EN (--fake-arrive-at-en)
#     and are dropped there (FIFO still full) are reported apart, like the backlog: rc 0, rc 1 with
#     --strict. Drops after EN are loss (rc 1).
python3 - <<'PY'
d = open('recs', 'rb').read()
open('r100', 'wb').write(d[:64 * 100])
open('e100', 'wb').write(b''.join(d[64 * i:64 * (i + 1)] for i in range(100) if (i + 1) % 10 != 0))
PY
mkbar wbar1 $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 10 "$TOOL" --fake-bar wbar1 --fake-dma --fake-fifo r100 --fake-drop-every 10 --fake-arrive-at-en 100 -o w1 2>&1); rc=$?
mkbar wbar2 $ID $(printf '0x%04x0003' $MAJOR)
out2=$(timeout 10 "$TOOL" --fake-bar wbar2 --fake-dma --fake-fifo r100 --fake-drop-every 10 --fake-arrive-at-en 100 --strict -o /dev/null 2>&1); rc2=$?
mkbar wbar3 $ID $(printf '0x%04x0003' $MAJOR)
out3=$(timeout 10 "$TOOL" --fake-bar wbar3 --fake-dma --fake-fifo r100 --fake-drop-every 10 --fake-arrive-at-en 50 --fake-visible 10 --follow --duration 0.5 -o w3 2>&1); rc3=$?
# both kinds at once: 50 records waiting at the start (5 dropped: backlog), 50 more arriving at EN
# (5 dropped: window). Each total on its own line; the window's 5 must not be in the backlog's.
mkbar wbar4 $ID $(printf '0x%04x0003' $MAJOR)
out4=$(timeout 10 "$TOOL" --fake-bar wbar4 --fake-dma --fake-fifo r100 --fake-drop-every 10 --fake-preload 50 --fake-arrive-at-en 50 -o w4 2>&1); rc4=$?
if [ $rc = 0 ] && cmp -s e100 w1 && grep -q '10 records were dropped in the start-up window, before the log DMA was on (LOG_DROPS 0 -> 10): not counted' <<< "$out" \
   && ! grep -q 'WARNING' <<< "$out" && ! grep -q 'dropped before this drainer started' <<< "$out" \
   && [ $rc4 = 0 ] && cmp -s e100 w4 && grep -q '^.*: 5 records were dropped before this drainer started (idle backlog: FIFO full; LOG_DROPS 5 at start)' <<< "$out4" \
   && grep -q '5 records were dropped in the start-up window, before the log DMA was on (LOG_DROPS 5 -> 10)' <<< "$out4" \
   && [ $rc2 = 1 ] && grep -q 'start-up window.*counted as loss (--strict)' <<< "$out2" \
   && [ $rc3 = 1 ] && cmp -s e100 w3 && grep -q '5 records were dropped in the start-up window' <<< "$out3" \
   && grep -q 'gaps 4 (4 lost), LOG_CLEAR gaps 0, lost after the last record 1 (LOG_SEQ 100), LOG_DROPS 0 -> 10 (+5)' <<< "$out3"; then
  pass "start-up window drops: reported apart from the backlog (5 + 5 on two lines), rc 0; rc 1 with --strict; drops after EN still loss"
else fail "start-up window" "rc $rc/$rc2/$rc3/$rc4: $(grep -E 'window|before this|records in' <<< "$out$out3$out4" | head -6)"; fi

# 5. --batch 1 (one record per LOG_COUNT read).
run --fake-fifo recs --batch 1 -o raw4 > /dev/null 2>&1
cmp -s recs raw4 && pass "--batch 1: byte-identical" || fail "--batch 1" "differs"

# 6. Records of another component are flagged.
mkrecs other 100 3
out=$(run --fake-fifo other -o raw5 2>&1)
grep -q 'records of another component' <<< "$out" && pass "foreign component flagged" || fail "foreign component" "$out"

# 7. --clear: records already waiting are discarded, LOG_DROPS is zeroed, LOG_CLEAR self-clears.
#    The clear is logged (0x20/0x0100, E0C = 0x800001ff) as the next log_seq; later records follow it.
mkbar bar2 $ID $(printf '0x%04x0003' $MAJOR) $MAGIC 5
out=$(timeout 30 "$TOOL" --fake-bar bar2 --fake-fifo recs --fake-preload 1000 --clear -o raw7 2>&1); rc=$?
python3 - $COMP <<'PY' > expect7
import struct, sys
comp = int(sys.argv[1])
d = open('recs', 'rb').read()
out = bytearray(struct.pack('<QBBBBHHIIHHI', 0, comp, 0x20, 0, 0, 0x0100, 0, 1001, 0xE0C, 0, 0, 0x800001FF) + bytes(32))
for i in range(1000, len(d) // 64):
    r = bytearray(d[i*64:(i+1)*64])
    struct.pack_into('<I', r, 16, struct.unpack_from('<I', r, 16)[0] + 1)  # renumbered after the clear record
    out += r
sys.stdout.buffer.write(out)
PY
if [ $rc = 0 ] && cmp -s expect7 raw7 && grep -q 'LOG_CTRL <- 0x800001ff (LOG_CLEAR)' <<< "$out" && grep -q 'LOG_DROPS 0,' <<< "$out" && [ "$(reg bar2 0xE0C)" = 0x1ff ]; then
  pass "--clear: 1000 waiting records discarded, LOG_DROPS 5 -> 0, bit 31 self-clears, clear logged"
else fail "--clear" "rc $rc, LOG_CTRL $(reg bar2 0xE0C): $(head -3 <<< "$out"); $(cmp expect7 raw7 2>&1)"; fi

# 7b. A gap that ends at a LOG_CLEAR record is explained (rc 0); the same gap without it is loss.
python3 - $COMP <<'PY'
import struct, sys
comp = int(sys.argv[1])
def rec(seq, kind=0x40, code=0, ip=0, aux=0):
    return struct.pack('<QBBBBHHIIHHI', seq, comp, kind, 0, 0, code, 0, seq, ip, 0, 0, aux) + bytes(32)
a = b''.join(rec(s) for s in range(1, 11))
z = b''.join(rec(s) for s in range(21, 31))
open('cleargap', 'wb').write(a + rec(20, 0x20, 0x0100, 0xE0C, 0x800001FF) + z)
open('lossgap', 'wb').write(a + rec(20, 0x20, 0x0100, 0xE10, 0x1) + z)
PY
mkbar bar5 $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 10 "$TOOL" --fake-bar bar5 -o /dev/null --fake-fifo cleargap 2>&1); rc=$?
out2=$(timeout 10 "$TOOL" --fake-bar bar5 -o /dev/null --fake-fifo lossgap 2>&1); rc2=$?
if [ $rc = 0 ] && grep -q 'gap 10 -> 20 explained by LOG_CLEAR (9 records cleared)' <<< "$out" && grep -q 'gaps 0 (0 lost), LOG_CLEAR gaps 1' <<< "$out" && [ $rc2 = 1 ] && grep -q 'gaps 1 (9 lost)' <<< "$out2"; then
  pass "gap ending at a LOG_CLEAR record: explained (rc 0); other gap: loss (rc 1)"
else fail "LOG_CLEAR gap" "rc $rc/$rc2: $(tail -1 <<< "$out") | $(tail -1 <<< "$out2")"; fi

# 7c. --enable without 0x20 together with --clear: the LOG_CLEAR write is still logged (register
#     writes are logged whatever LOG_CTRL says), so the FPGA's gap stays explainable.
mkbar bar6 $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 30 "$TOOL" --fake-bar bar6 --fake-fifo recs --fake-preload 500 --enable 0x01 --clear --decode 2>&1 > dec7c); rc=$?
first=$(head -1 dec7c)
if [ $rc = 0 ] && grep -q 'reg write 0xE0C LOG_CTRL = 0x80000001 (LOG_CLEAR)' <<< "$first" && [ "$(awk '{print $6}' dec7c | sort -u | tr '\n' ' ')" = "OE-in STATE " ]; then
  pass "--enable 0x01 --clear: clear record logged although 0x20 is disabled, then only OE-in"
else fail "--enable 0x01 --clear" "rc $rc, first: $first; $(tail -1 <<< "$out")"; fi

# 7d. One drainer per card: a second exlog/trlog on the same device is refused while the first runs.
mkbar bar7 $ID $(printf '0x%04x0003' $MAJOR)
timeout 10 "$TOOL" --fake-bar bar7 --fake-fifo recs --fake-visible 1 --follow --duration 2 -o /dev/null > /dev/null 2>&1 &
D1=$!
sleep 0.3
out=$(timeout 10 "$TOOL" --fake-bar bar7 --fake-fifo recs -o /dev/null 2>&1); rc=$?
wait $D1
out2=$(timeout 10 "$TOOL" --fake-bar bar7 --fake-fifo recs -o /dev/null 2>&1); rc2=$?
if [ $rc = 2 ] && grep -q 'another drainer' <<< "$out" && [ $rc2 = 0 ]; then pass "second drainer refused while the first runs; free again afterwards"
else fail "drainer lock" "rc $rc/$rc2: $out"; fi

# 7e. --stats reads no FIFO register, so it runs while a drainer holds the lock.
mkbar bar8 $ID $(printf '0x%04x0003' $MAJOR)
timeout 10 "$TOOL" --fake-bar bar8 --fake-fifo recs --fake-visible 1 --follow --duration 2 -o /dev/null > /dev/null 2>&1 &
D1=$!
sleep 0.3
out=$(timeout 10 "$TOOL" --fake-bar bar8 --stats 2>&1); rc=$?
out2=$(timeout 10 "$TOOL" --fake-bar bar8 --clear 2>&1); rc2=$?
wait $D1
if [ $rc = 0 ] && ! grep -q 'another drainer' <<< "$out" && [ $rc2 = 2 ] && grep -q 'another drainer' <<< "$out2"; then
  pass "--stats runs next to a drainer; --clear (a FIFO operation) is still refused"
else fail "--stats lock" "rc $rc/$rc2: $out | $out2"; fi

# 8. --enable: only the enabled kinds are logged (0x01 OE in = bit 0, 0x05 hdr = bit 4), plus the
#    LOG_CTRL write itself (register writes are always logged), first.
mkbar bar3 $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 30 "$TOOL" --fake-bar bar3 --fake-fifo recs --enable 0x01,0x05 --decode 2>&1 > dec8); rc=$?
kinds=$(awk '{print $6}' dec8 | sort -u | tr '\n' ' ')
if [ "$(reg bar3 0xE0C)" = 0x11 ] && [ "$kinds" = "HDR OE-in STATE " ] && [ "$(wc -l < dec8)" = $((N / 2 + 1)) ] && [ $rc = 0 ] \
   && head -1 dec8 | grep -q 'reg write 0xE0C LOG_CTRL = 0x11$' && ! grep -q 'WARNING log_seq gap' <<< "$out"; then
  pass "--enable 0x01,0x05: LOG_CTRL 0x11 logged, then only OE-in and HDR records ($((N / 2))), no false gaps"
else fail "--enable" "rc $rc, LOG_CTRL $(reg bar3 0xE0C), kinds '$kinds', $(wc -l < dec8) lines: $(tail -1 <<< "$out")"; fi
"$TOOL" --fake-bar bar3 --enable 0x07 > /dev/null 2>&1; [ $? = 2 ] && pass "--enable rejects a non-kind" || fail "--enable 0x07" "accepted"

# 9. Register-write records (kind 0x20 code 0x0100) decode with the design's register names.
python3 - $COMP <<'PY'
import struct, sys
comp = int(sys.argv[1])
def rec(seq, off, v):
    return struct.pack('<QBBBBHHIIHHI', seq, comp, 0x20, 0, 0, 0x0100, 0, seq, off, 0, 0, v) + bytes(32)
if comp == 1:
    regs = [(0xE10, 0x434C5221), (0xE44 + 0x10 * 3, 1), (0xE88 + 0x10 * 2, 0x8000024B), (0xE0C, 0x800001FF)]
else:
    regs = [(0xE10, 1), (0xE40 + 0x20 * 2 + 8, 25), (0xE3C, 1000), (0xE0C, 0x800001FF)]
open('regw', 'wb').write(b''.join(rec(i + 1, o, v) for i, (o, v) in enumerate(regs)))
PY
"$TOOL" --fake-bar bar3 --enable all > /dev/null 2>&1
out=$(timeout 10 "$TOOL" --fake-bar bar3 --fake-fifo regw 2>/dev/null)
if [ $COMP = 1 ]; then want='reg write 0xE10 CLEAR = 0x434C5221|reg write 0xE74 HALT\[3\] = 0x1|reg write 0xEA8 MD_DST_MAC_HI\[2\] = 0x8000024B'
else want='reg write 0xE10 KILL = 0x1|reg write 0xE88 CLIP\[2\] = 0x19|reg write 0xE3C ACK_TIMEOUT = 0x3E8'; fi
if [ "$(grep -cE "$want" <<< "$out")" = 3 ] && grep -q 'reg write 0xE0C LOG_CTRL = 0x800001FF (LOG_CLEAR)' <<< "$out"; then
  pass "register writes decoded with names"
else fail "reg write decode" "$out"; fi

# 9b. Trader event codes (k7_trader/README.md): OE duplicate / restart, MD gap, stats records.
if [ $COMP = 2 ]; then
  python3 - <<'PY'
import struct
def rec(seq, kind, code, ip=0, port=0, aux=0, words=(0,) * 8):
    return struct.pack('<QBBBBHHIIHHI', seq, 2, kind, 0, 0, code, 0, seq, ip, port, 0, aux) + struct.pack('<8I', *words)
open('trev', 'wb').write(rec(1, 0x30, 0x0119, 41, 42, 42) + rec(2, 0x30, 0x011F, 1, 5000, 5000) +
                         rec(3, 0x30, 0x0118, 77, 70, 7) +
                         rec(4, 0x40, 1, 10, 2, 9, (8, 3, 30, 1, 0, 1, 0, 500)) +
                         rec(5, 0x40, 2, 1, 0, 0, (5, 100, 2, 0, 3, 0, 0, 4)) +
                         rec(6, 0x10, 1, 12050, (ord('B') << 8) | 2, 5) + rec(7, 0x10, 2, 12048, 3, 0) +
                         rec(8, 0x20, 3, 0xFFFFFFF9, 1, 5) +
                         rec(9, 0x30, 0x0120, 0xE48, 0, 7, (3, 0, 0, 0, 0, 0, 0, 0)))
PY
  out=$(timeout 10 "$TOOL" --fake-bar bar3 --fake-fifo trev 2>/dev/null)
  n=$(grep -c -e 'oe-duplicate-dropped got 41 expected 42$' -e 'oe-seq-restart got 1 expected 5000 (resynced)$' \
      -e 'md-seq-gap got 77 expected(lo16) 70 lost 7$' -e 'stats oe-dgrams-in 10 rx-drops 2 order-dgrams-out 9 | orders 8 fills 3 filled-qty 30 rejects 1 md-gaps 0 epoch-changes 1 timeouts 0 md-dgrams 500$' \
      -e 'evals late 1 unmatched 0 | fired 5 edge-not-met 100 position-limit 2 rate-limit 0 order-outstanding 3 kill 0 disabled 0 top-unknown 4$' \
      -e 'eval sym 2 B fired fv 12050 qty 5$' -e 'eval sym 3 edge-not-met fv 12048 qty 0$' -e 'position sym 1 = -7 (fill qty 5)$' \
      -e 'reg-write-LOST 0xE48 CLIP\[0\] = 0x7 (lost total 3)$' <<< "$out")
  [ "$n" = 9 ] && pass "trader event codes decoded (gaps/dups/restart, stats 1/2, decisions, position, write lost)" || fail "trader events" "$n/9: $out"
fi

# 9c. Strategy core records (k7_trader/hls/strategy log_put: kind, code, w20, w24, aux, msg): S_PARAM,
#     S_TOPS_UNKNOWN, S_DONE and every core error. R3 saw them as raw "code 1 w20 0x10 ... aux 1".
if [ $COMP = 2 ]; then
  python3 - <<'PY'
import struct
def rec(seq, kind, code, w20=0, w24=0, aux=0, msg=b''):
    return struct.pack('<QBBBBHHIIHHI', seq, 2, kind, 0, 0, code, 0, seq, w20, w24, 0, aux) + msg.ljust(32, b'\0')
C = struct.pack('<BBBBHHIIII', ord('C'), ord('I'), 0, 0, 1, 100, 7, 0, 3, 99)        # 'C' reason I
J = struct.pack('<BBBBHHI', ord('J'), ord('R'), ord('X'), 0, 0, 100, 8)            # 'J' reason R
E = struct.pack('<BBBBHHIIIIII', ord('E'), ord('B'), ord('R'), 0, 2, 100, 9, 12050, 5, 77, 3, 0)  # qty 5 leaves 0
open('core', 'wb').write(
    rec(1, 0x20, 1, 16, 0, 1) +            # kill = on   (the raw "code 1 w20 0x10 aux 1")
    rec(2, 0x20, 1, 1, 2, 12050) +         # fv[2]
    rec(3, 0x20, 1, 19, 0, 1000) +         # ack-timeout
    rec(4, 0x20, 1, 18, 0, 5) +            # rate
    rec(5, 0x20, 2, 0, 0, 3) +             # tops unknown after gap + epoch
    rec(6, 0x20, 2, 0, 0, 2) +             # epoch only
    rec(7, 0x20, 4, 7, 1, 3, C) +          # order done: 'C' I, filled 3
    rec(8, 0x30, 1, 8, 0, 0, J) +          # unmatched response 'J' R
    rec(9, 0x30, 2, 9, 7, 42) +            # bad param id 9 sym 7
    rec(10, 0x30, 3, 11, 3, 2) +           # ack timeout, filled 2
    rec(11, 0x30, 4, 9, 2, 5, E) +         # late 'E' qty 5
    rec(12, 0x30, 5, 12, 2, 4, E))         # unmatched fill
PY
  out=$(timeout 10 "$TOOL" --fake-bar bar3 --fake-fifo core 2>/dev/null)
  n=$(grep -c -e 'STATE  param kill = on (applied)$' -e 'param fv\[2\] = 12050 (applied)$' -e 'param ack-timeout = 1000 us (applied)$' \
      -e 'param rate = 5/ms (applied)$' -e 'tops-unknown (all symbols) after md-gap + epoch-change$' -e 'tops-unknown (all symbols) after epoch-change$' \
      -e "order-done sym 1 tok 7 filled 3 (final 'C' reason I)$" -e "unmatched-response sym 0 tok 8 'J' reason R$" \
      -e 'bad-param id 9 sym 7 value 42 (rejected)$' -e 'ack-timeout sym 3 tok 11 filled 2 (symbol disabled until re-enabled)$' \
      -e "late-response sym 2 tok 9 'E' qty 5$" -e 'unmatched-fill sym 2 tok 12 qty 4 (position moved)$' <<< "$out")
  raw=$(grep -c ' code [0-9]* w20 ' <<< "$out")
  [ "$n" = 12 ] && [ "$raw" = 0 ] && pass "strategy core records decoded (S_PARAM/TOPS_UNKNOWN/DONE, E_1..5), none raw" \
    || fail "core records" "$n/12, raw $raw: $out"
fi

# 10. --stats: counters printed by name, read-only (the fake BAR file is unchanged).
python3 - $COMP <<'PY'
import struct, sys
comp = int(sys.argv[1])
b = bytearray(open('bar3', 'rb').read())
if comp == 1:
    for i in range(10): struct.pack_into('<I', b, 0xF00 + 4 * i, 100 + i)
    for l in range(4):
        for k in range(4): struct.pack_into('<I', b, 0xF40 + 0x10 * l + 4 * k, 1000 * (l + 1) + k)
    for i in range(9): struct.pack_into('<I', b, 0xF80 + 4 * i, 10 + i)
    struct.pack_into('<I', b, 0xE38, 3)
else:
    for i in range(12): struct.pack_into('<I', b, 0xEC0 + 4 * i, 200 + i)
    struct.pack_into('<IIII', b, 0xEF0, 40, 90, 4, 240)    # min, max, count, sum_lo
    struct.pack_into('<I', b, 0xE30, 0)                     # sum_hi
    struct.pack_into('<I', b, 0xF00 + 4 * 10, 3)            # 40-43 cycles: 3
    struct.pack_into('<I', b, 0xF00 + 4 * 22, 1)            # 88-91: 1
    struct.pack_into('<IIIII', b, 0xE40 + 0x20, 12050, 2, 10, 100, 1)
    struct.pack_into('<I', b, 0xE2C, 3)                          # link up + sticky write lost
    struct.pack_into('<I', b, 0xFD0, 2)                          # WR_LOST
    struct.pack_into('<i', b, 0xF80 + 4 * 1, -7)                 # POS[1]
    struct.pack_into('<q', b, 0xF90 + 8 * 1, 5000000000)         # EDGE_BUY[1] (> 2^32)
    struct.pack_into('<q', b, 0xFB0 + 8 * 1, -12)                # EDGE_SELL[1]
    struct.pack_into('<I', b, 0xF00 + 4 * 31, 2)                 # >= 124 cycles: 2
open('bar4', 'wb').write(b)
PY
cp bar4 bar4.before
out=$(timeout 10 "$TOOL" --fake-bar bar4 --stats 2>/dev/null); rc=$?
if [ $COMP = 1 ]; then
  ok=$(grep -c -e '^CNT_FILLS     103$' -e '^SESSIONS      109$' -e '^EPOCH         3$' -e 'S:10 P:11 Q:12 D:13 F:14 R:15 W:16 H:17 T:18' <<< "$out")
  grep -qE '^ +2 +3000 +3001 +3002 +3003$' <<< "$out" && ok=$((ok + 1))
else
  ok=$(grep -c -e '^FILLS         209$' -e '^FILLED_QTY    211$' -e 'count 4 min 40 max 90 mean 60.00' -e ' 40-43:3 88-91:1 >=124:2$' -e 'SFP A link up, WRITE LOST (sticky)' -e '^WR_LOST       2$' <<< "$out")
  grep -qE '^ +1 +12050 +2 +10 +100 +1 +-7 +5000000000 +-12$' <<< "$out" && ok=$((ok + 1))
fi
want=$([ $COMP = 1 ] && echo 5 || echo 7)
if [ $rc = 0 ] && [ "$ok" = "$want" ] && cmp -s bar4 bar4.before; then pass "--stats: counters by name, read-only"
else fail "--stats" "rc $rc, $ok/$want: $out"; fi

# 12. Log DMA (logdma.md) against the fake BAR's DMA model (--fake-dma): a 2 x 4 KB ring (128
#     records) unless said otherwise, so 20000 records wrap it ~150 times and the fake stalls on a
#     full ring until the tool gives space back through LDMA_TAIL.
mkbar dbar $ID $(printf '0x%04x0003' $MAJOR)
out=$(run --fake-fifo recs -o /dev/null 2>&1); rc=$?
out2=$(run --fake-fifo recs --transport dma -o /dev/null 2>&1); rc2=$?
if [ $rc = 0 ] && grep -q 'transport PIO$' <<< "$out" && [ $rc2 = 2 ] && grep -q 'has no log DMA' <<< "$out2"; then
  pass "DMA: auto on a v1 card is PIO; --transport dma refused there"
else fail "DMA v1 card" "rc $rc/$rc2: $(head -1 <<< "$out") | $out2"; fi
out=$(timeout 30 "$TOOL" --fake-bar dbar --fake-dma --fake-fifo recs -o draw1 2>&1); rc=$?
if [ $rc = 0 ] && cmp -s recs draw1 && grep -q 'transport DMA, ring 2 x 4 KB, keep-alive 200 ms$' <<< "$out" && grep -q "$N records.*gaps 0" <<< "$out" \
   && [ "$(reg dbar 0x100)" = 0x0 ] && [ "$(reg dbar 0x12c)" = $(printf '0x%x' $((N * 64 % 4294967296))) ]; then
  pass "DMA: $N records through a 128-record ring byte-identical, EN 0 and TAIL = all bytes at the end"
else fail "DMA drain" "rc $rc, CTRL $(reg dbar 0x100), TAIL $(reg dbar 0x12c): $(tail -2 <<< "$out")"; fi
out=$(timeout 30 "$TOOL" --fake-bar dbar --fake-dma --fake-fifo recs --fake-visible 7 --fake-dma-burst 5 --follow --duration 1.5 --interval-us 10 -o draw2 2>&1); rc=$?
cmp -s recs draw2 && [ $rc = 0 ] && pass "DMA: trickle (7 arrive, 5 moved per poll) with --follow: byte-identical" || fail "DMA trickle" "rc $rc: $(tail -1 <<< "$out")"
out=$(timeout 30 "$TOOL" --fake-bar dbar --fake-dma --fake-fifo recs --fake-ring-shift 16 --fake-ring-blocks 3 --decode -o draw3 2>&1 > ddec3); rc=$?
if [ $rc = 0 ] && cmp -s recs draw3 && cmp -s dec1 ddec3; then pass "DMA: 3 x 64 KB ring (not a power of 2): raw and decode identical to PIO"
else fail "DMA 3 x 64 KB" "rc $rc: $(tail -1 <<< "$out")"; fi
mkbar dbar4 $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 30 "$TOOL" --fake-bar dbar4 --fake-dma --fake-fifo recs --fake-drop-every 100 --fake-visible 50 --follow --duration 1.5 --interval-us 10 -o draw4 2>&1); rc=$?
d=$((N / 100))
if [ $rc = 1 ] && cmp -s expect3 draw4 && grep -q "gaps $((d - 1)) ($((d - 1)) lost), LOG_CLEAR gaps 0, lost after the last record 1 (LOG_SEQ $N), LOG_DROPS 0 -> $d (+$d)" <<< "$out"; then
  pass "DMA: drops = log_seq gaps + the tail drop seen via LOG_SEQ after the stop, rc 1"
else fail "DMA drops" "rc $rc: $(tail -1 <<< "$out")"; fi
mkbar dbar5 $ID $(printf '0x%04x0003' $MAJOR) $MAGIC 5
out=$(timeout 30 "$TOOL" --fake-bar dbar5 --fake-dma --fake-fifo recs --fake-preload 1000 --clear -o draw5 2>&1); rc=$?
if [ $rc = 0 ] && cmp -s expect7 draw5 && grep -q 'LOG_DROPS 0,' <<< "$out"; then pass "DMA: --clear before the DMA starts: as PIO"
else fail "DMA --clear" "rc $rc: $(tail -1 <<< "$out")"; fi
out=$(timeout 10 "$TOOL" --fake-bar dbar --fake-dma --stats 2>&1); rc=$?
out2=$(timeout 10 "$TOOL" --fake-bar dbar --stats 2>&1)
if [ $rc = 0 ] && grep -q '^LDMA *off, 3 x 64 KB, head 0, tail 1280000, ' <<< "$out" && grep -q '^LDMA *none' <<< "$out2"; then pass "DMA: --stats shows the LDMA block (or none)"
else fail "DMA --stats" "$out | $out2"; fi
out=$(timeout 10 "$TOOL" --fake-bar dbar --ring-mb 3 2>&1); rc=$?
out2=$(timeout 10 "$TOOL" --fake-bar dbar --transport fast 2>&1); rc2=$?
out3=$(timeout 10 "$TOOL" --fake-bar dbar --ka-ms 5 2>&1); rc3=$?
[ $rc = 2 ] && [ $rc2 = 2 ] && [ $rc3 = 2 ] && pass "DMA: bad --ring-mb / --transport / --ka-ms refused" || fail "DMA options" "rc $rc/$rc2/$rc3"
[ "$(reg dbar 0x108)" = 0xc8 ] && pass "DMA: keep-alive 200 ms programmed" || fail "DMA keep-alive" "LDMA_KA_MS $(reg dbar 0x108)"

# 12b. Stop while records flow (one arrives per engine step): the engine still holds records at
#     EN = 0, so the stop has to keep consuming until BUSY = 0 and then once more. The output is an
#     exact prefix, the tool's own HEAD-vs-consumed check stays quiet, and the rest waits in the FIFO.
mkbar dbar7 $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 10 "$TOOL" --fake-bar dbar7 --fake-dma --fake-fifo recs --fake-visible 1 --follow --duration 0.005 --interval-us 10 -o dstop 2>&1); rc=$?
sz=$(stat -c %s dstop)
if [ $rc = 0 ] && [ "$sz" -gt 0 ] && [ "$sz" -lt $((N * 64)) ] && cmp -s -n "$sz" recs dstop && ! grep -q WARNING <<< "$out" \
   && grep -q "wait in the card's FIFO for the next reader" <<< "$out"; then
  pass "DMA: stop while records flow: exact prefix ($((sz / 64)) records), engine drained, the rest left in the FIFO"
else fail "DMA stop while flowing" "rc $rc, $((sz / 64)) records: $(grep -E 'WARNING|records' <<< "$out" | tail -2)"; fi

# 13. Ways a DMA drain ends. Each must leave EN = 0 (the fake BAR file shows LDMA_CTRL), except
#     kill -9, after which the next drainer must find the engine on and ABORT it. The signals go to
#     the tool itself (not through timeout); --duration bounds each run.
mkbar dbar6 $ID $(printf '0x%04x0003' $MAJOR)
"$TOOL" --fake-bar dbar6 --fake-dma --fake-fifo recs --fake-visible 1 --follow --duration 8 -o dsig1 > /dev/null 2> dsig1.err &
D1=$!; sleep 0.5; kill -HUP $D1; wait $D1; rc=$?
[ $rc = 0 ] && [ "$(reg dbar6 0x100)" = 0x0 ] && pass "DMA: SIGHUP (dropped ssh) stops cleanly, EN 0" || fail "DMA SIGHUP" "rc $rc, CTRL $(reg dbar6 0x100): $(tail -1 dsig1.err)"
"$TOOL" --fake-bar dbar6 --fake-dma --fake-fifo recs --fake-visible 1 --follow --duration 8 -o dsig2 > /dev/null 2> dsig2.err &
D1=$!; sleep 0.5; kill -QUIT $D1; wait $D1; rc=$?
[ $rc = 0 ] && [ "$(reg dbar6 0x100)" = 0x0 ] && pass "DMA: SIGQUIT stops cleanly, EN 0" || fail "DMA SIGQUIT" "rc $rc, CTRL $(reg dbar6 0x100): $(tail -1 dsig2.err)"
timeout 10 "$TOOL" --fake-bar dbar6 --fake-dma --fake-fifo recs --fake-visible 3 --follow --decode 2> dsig3.err | head -3 > /dev/null
rc=${PIPESTATUS[0]}
[ $rc = 2 ] && grep -q 'output error' dsig3.err && [ "$(reg dbar6 0x100)" = 0x0 ] && pass "DMA: stdout closed (| head): output error, rc 2, EN 0" \
  || fail "DMA SIGPIPE" "rc $rc, CTRL $(reg dbar6 0x100): $(tail -1 dsig3.err)"
out=$(timeout 10 "$TOOL" --fake-bar dbar6 --fake-dma --fake-fifo recs --fake-dma-bad-head-at 500 -o /dev/null 2>&1); rc=$?
[ $rc = 2 ] && grep -q 'not a valid ring position' <<< "$out" && [ "$(reg dbar6 0x100)" = 0x0 ] \
  && pass "DMA: an error mid-drain (corrupt head) still turns the engine off" || fail "DMA error path" "rc $rc, CTRL $(reg dbar6 0x100): $out"
"$TOOL" --fake-bar dbar6 --fake-dma --fake-fifo recs --fake-visible 1 --follow --duration 8 -o /dev/null > /dev/null 2>&1 &
D1=$!; sleep 0.5; kill -KILL $D1; wait $D1 2>/dev/null
ctrl=$(reg dbar6 0x100)
out=$(timeout 10 "$TOOL" --fake-bar dbar6 --fake-dma --fake-fifo recs --transport pio -o dsig4 2>&1); rc=$?
if [ "$ctrl" = 0x1 ] && [ $rc = 0 ] && grep -q 'log DMA was left running .*aborted' <<< "$out" && cmp -s recs dsig4 && [ "$(reg dbar6 0x100)" = 0x0 ]; then
  pass "DMA: after kill -9 (EN left 1) the next drainer ABORTs it; PIO then drains everything"
else fail "DMA kill -9" "CTRL after kill $ctrl, rc $rc: $out"; fi

# 14. The keep-alive does not depend on output progress: --decode into a reader that takes 2 ms a
#     line (the tool blocks on stdout for seconds) with a 20 ms keep-alive: no abort, an exact
#     prefix. And a process stopped longer than the keep-alive (SIGSTOP 300 ms, --ka-ms 50): the fake
#     card aborts on its own clock and a late TAIL can't revive it; the tool must notice, take the
#     records up to LDMA_HEAD, report the discarded count, and exit 2.
mkbar dbar8 $ID $(printf '0x%04x0003' $MAJOR)
timeout 20 "$TOOL" --fake-bar dbar8 --fake-dma --fake-fifo recs --fake-visible 4 --ka-ms 20 --follow --duration 2 --decode -o dslow 2> dslow.err \
  | python3 -c 'import sys, time
for l in sys.stdin: time.sleep(0.002)'
rc=${PIPESTATUS[0]}
sz=$(stat -c %s dslow)
if [ $rc = 0 ] && [ "$sz" -gt 0 ] && cmp -s -n "$sz" recs dslow && ! grep -qE 'abort|WARNING|ERROR' dslow.err; then
  pass "DMA: slow --decode reader (2 ms/line), 20 ms keep-alive: no abort, exact prefix ($((sz / 64)) records)"
else fail "DMA slow reader" "rc $rc, $((sz / 64)) records: $(tail -2 dslow.err)"; fi
mkbar dbar9 $ID $(printf '0x%04x0003' $MAJOR)
t0=$(date +%s%N)
"$TOOL" --fake-bar dbar9 --fake-dma --fake-fifo recs --fake-arrive-us 50 --ka-ms 50 --follow --duration 6 -o dstop2 > /dev/null 2> dstop2.err &
D1=$!; sleep 0.5; kill -STOP $D1; sleep 0.3; kill -CONT $D1; wait $D1; rc=$?
ms=$(( ($(date +%s%N) - t0) / 1000000 ))
sz=$(stat -c %s dstop2)
# the records the card wrote after its last head writeback (the TLP finished at the abort) are kept too
hd=$(sed -n 's/.*records up to LDMA_HEAD \([0-9]*\) taken (last writeback \([0-9]*\)).*/\1 \2/p' dstop2.err)
read -r hhead hwb <<< "$hd"
if [ $rc = 2 ] && grep -q 'ERROR the card aborted the log DMA (keep-alive expired' dstop2.err && grep -q 'records it held were discarded' dstop2.err \
   && [ "$sz" -gt 0 ] && cmp -s -n "$sz" recs dstop2 && [ "$(reg dbar9 0x100)" = 0x0 ] && [ $ms -lt 3000 ] \
   && [ -n "$hhead" ] && [ "$sz" = "$hhead" ] && [ "$hhead" -gt "$hwb" ]; then
  pass "DMA: stopped past the keep-alive: abort noticed at once (${ms} ms run), output = LDMA_HEAD ($hhead > writeback $hwb), discarded count reported, rc 2"
else fail "DMA keep-alive expiry" "rc $rc, ${ms} ms, size $sz, HEAD '$hhead' wb '$hwb', CTRL $(reg dbar9 0x100): $(tail -2 dstop2.err)"; fi
# SIGTERM while the tool is blocked on stdout (a reader that never reads): it must still stop within
# ~1 s (stdout gets 1 s of grace), turn the engine off, and say the decoded output was cut (rc 2)
mkbar dbar11 $ID $(printf '0x%04x0003' $MAJOR)
mkfifo stuck
sleep 6 < stuck &
R1=$!
"$TOOL" --fake-bar dbar11 --fake-dma --fake-fifo recs --decode --follow --duration 6 -o dterm > stuck 2> dterm.err &
D1=$!; sleep 0.5; t0=$(date +%s%N); kill -TERM $D1; wait $D1; rc=$?
ms=$(( ($(date +%s%N) - t0) / 1000000 ))
kill $R1 2>/dev/null; wait $R1 2>/dev/null
if [ $rc = 2 ] && [ $ms -lt 2500 ] && grep -q 'stdout still blocked 1 s after the stop request' dterm.err && [ "$(reg dbar11 0x100)" = 0x0 ] \
   && cmp -s -n "$(stat -c %s dterm)" recs dterm; then
  pass "DMA: SIGTERM while blocked on stdout: stopped ${ms} ms after the signal, EN 0, rc 2, -o file a clean prefix"
else fail "SIGTERM on a blocked stdout" "rc $rc, ${ms} ms, CTRL $(reg dbar11 0x100): $(tail -2 dterm.err)"; fi
# idle (nothing to consume) for 10 keep-alive periods: the thread's TAIL rewrites keep it alive
mkbar dbar10 $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 10 "$TOOL" --fake-bar dbar10 --fake-dma --ka-ms 20 --follow --duration 0.5 -o /dev/null 2>&1); rc=$?
[ $rc = 0 ] && ! grep -qE 'abort|ERROR' <<< "$out" && pass "DMA: idle for 25 keep-alive periods: still alive" || fail "DMA idle keep-alive" "rc $rc: $out"

# 15. Start-up order (not wall-clock time, which depends on the host): engine quiesced, then the
#     output file and signal handlers, then EN; the report says how long it took. A bad -o stops
#     before EN, so the engine never takes records nobody will write: the DMA block is not even
#     programmed (LDMA_KA_MS / BLKCFG in the fake BAR file stay 0).
mkbar dbar12 $ID $(printf '0x%04x0003' $MAJOR)
out=$(timeout 10 "$TOOL" --fake-bar dbar12 --fake-dma --fake-fifo recs --startup-timing -o /dev/null 2>&1); rc=$?
order=$(grep -oE 'startup .* (engine quiesced|output open, signal handlers|log DMA enabled \(EN\))$' <<< "$out" | sed 's/.*) //' | tr '\n' '|')
mkbar dbar12b $ID $(printf '0x%04x0003' $MAJOR)
out2=$(timeout 10 "$TOOL" --fake-bar dbar12b --fake-dma --fake-fifo recs --startup-timing -o /nonexistent-dir/x 2>&1); rc2=$?
if [ $rc = 0 ] && [ "$order" = "engine quiesced|output open, signal handlers|log DMA enabled (EN)|" ] && grep -q 'log DMA on [0-9.]* ms after start' <<< "$out" \
   && [ $rc2 = 2 ] && grep -q 'open /nonexistent-dir/x' <<< "$out2" && ! grep -q 'log DMA on' <<< "$out2" \
   && [ "$(reg dbar12b 0x108)" = 0x0 ] && [ "$(reg dbar12b 0x10c)" = 0x0 ]; then
  pass "DMA: start-up order quiesce -> output/handlers -> EN; a bad -o stops before EN"
else fail "DMA start-up order" "rc $rc/$rc2, order '$order': $(tail -2 <<< "$out2")"; fi

# 16. A reused ring that is never cleared (as the hugetlbfs file): the last session's records and
#     head stay in it. The next session must deliver exactly its own records: its head word is
#     zeroed before EN. Session pairs: 100 then 40; 120 then 300 (the new head wraps over the old
#     records in a 128-record ring); 64 then none (idle card).
python3 - <<'PY'
d = open('recs', 'rb').read()
def cut(name, a, n): open(name, 'wb').write(d[64 * a:64 * (a + n)])
cut('rA1', 0, 100);   cut('rB1', 5000, 40)
cut('rA2', 0, 120);   cut('rB2', 6000, 300)
cut('rA3', 0, 64);    open('rB3', 'wb').close()
PY
ok=1; det=""
for k in 1 2 3; do
  mkbar dbar13_$k $ID $(printf '0x%04x0003' $MAJOR)
  timeout 10 "$TOOL" --fake-bar dbar13_$k --fake-dma --fake-ring-file rfile$k --fake-fifo rA$k -o s1_$k > /dev/null 2>&1 || { ok=0; det="$det session-1/$k"; }
  timeout 10 "$TOOL" --fake-bar dbar13_$k --fake-dma --fake-ring-file rfile$k --fake-fifo rB$k -o s2_$k > s2_$k.err 2>&1; r=$?
  touch s2_$k
  if [ $r != 0 ] || ! cmp -s rB$k s2_$k; then ok=0; det="$det pair-$k(rc $r, $(stat -c %s s2_$k) B: $(tail -1 s2_$k.err))"; fi
done
[ $ok = 1 ] && pass "DMA: reused, never-cleared ring file: each next session delivers exactly its own records (3 pairs)" \
  || fail "DMA reused ring" "$det"

# 11. Optional: a real log of this component (e.g. exsim's), pushed through the fake FIFO.
if [ -n "$REAL" ]; then
  head -c $((64 * 200000)) "$REAL" > real
  n=$(( $(stat -c %s real) / 64 ))
  out=$(run --fake-fifo real --fake-visible 1000 --follow --duration 3 --interval-us 10 -o raw6 --decode 2>&1 > dec6); rc=$?
  bad=$(grep -c ' ? ' dec6)
  if cmp -s real raw6 && [ "$(wc -l < dec6)" = $n ] && [ "$bad" = 0 ]; then pass "real log: $n records byte-identical, all decoded"
  else fail "real log" "rc $rc, undecoded $bad: $(tail -1 <<< "$out")"; fi
fi

echo "$fails failed"
exit $fails
