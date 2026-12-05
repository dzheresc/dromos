#!/bin/bash
# test_simcheck.sh SIMCHECK LOG_DIR [TRADER_PORT]: simcheck must pass the clean logs and catch each corruption with the
# right check (one planted corruption per check, all 24 checks, 9 OE-order mutants). TRADER_PORT is the trader's source port in the logs (29200 for run.sh logs). Also runs test_layout.py.
set -u
SC=$1 LOGS=$2 TP=${3:-29200} HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d /tmp/simcheck_test.XXXXXX)
fail=0
run() { "$SC" --trader-port "$TP" "$1/exsim.log" "$1/trsim.log" "$1/flow.log" "$1/md.log" > "$T/out.txt" 2>&1; }
run "$LOGS"; rc=$?
if [ $rc = 0 ]; then echo "PASS clean logs: exit 0"; else echo "FAIL clean logs: exit $rc"; fail=1; fi
while read -r mut check; do
  [ -z "$mut" ] && continue
  python3 "$HERE/mutate.py" "$LOGS" "$T/$mut" "$mut" "$TP" || { echo "FAIL $mut: mutation not applied"; fail=1; continue; }
  run "$T/$mut"; rc=$?
  if [ $rc = 1 ] && grep -q "^  $check .*VIOLATION" "$T/out.txt"; then echo "PASS $mut: exit 1, '$check' flagged"
  else echo "FAIL $mut: exit $rc, '$check' $(grep -c "^  $check .*VIOLATION" "$T/out.txt") flagged"; fail=1; fi
done <<'LIST'
dup_fill duplicate-counted fill
missing_fill trader fills = exchange fills
lost_md_add exchange MD vs L3 replay
crossed crossed book
md_seq exchange MD seq
pos_limit |pos| <= max_pos
lost_record log records lost
socket_drop socket drops
pos_final position = exchange fills
drop_resting_e fill consistency
clear_resting exchange CLEAR
oe_gap OE responses complete
md_gap MD gaps = 0
client_l3 client L3 check
client_timeout client timeouts
client_cleanup client cleanup
ex_drop exchange transport drop
tr_drop trader transport drop
tif_day trader order
mixed mixed components
rate_burst trader rate
fault_record test faults injected
oe_e_before_a OE token order
oe_after_final OE token order
oe_leaves OE token order
oe_sym_swap OE symbol order
oe_match_swap OE symbol order
oe_match_dup OE symbol order
oe_selfcross_swap OE symbol order
jr_swap OE symbol order
late_1024 OE symbol order
LIST
# cross-symbol reorder is allowed (protocol.md): a trader 'A' moved ahead of an earlier one on another symbol passes
python3 "$HERE/mutate.py" "$LOGS" "$T/oe_cross_sym_swap" oe_cross_sym_swap "$TP" && run "$T/oe_cross_sym_swap"; rc=$?
if [ $rc = 0 ]; then echo "PASS oe_cross_sym_swap: cross-symbol reorder on one session passes"; else echo "FAIL oe_cross_sym_swap: exit $rc"; fail=1; fi
# the fault guard with an expect file: a fault the scenario doesn't expect (range excluding 0) must fail it
EXP=$HERE/../configs/scenarios/baseline.expect
python3 "$HERE/mutate.py" "$LOGS" "$T/fault_vs_expect" fault_record "$TP" && \
  "$SC" --trader-port "$TP" --expect "$EXP" "$T/fault_vs_expect/exsim.log" "$T/fault_vs_expect/trsim.log" \
    "$T/fault_vs_expect/flow.log" "$T/fault_vs_expect/md.log" > "$T/out.txt" 2>&1; rc=$?
if [ $rc = 1 ] && grep -q "MISS  check  test faults injected" "$T/out.txt"; then echo "PASS fault_vs_expect: an injected fault fails baseline.expect"
else echo "FAIL fault_vs_expect: exit $rc"; fail=1; fi
"$SC" --trader-port "$TP" --expect "$EXP" "$LOGS/exsim.log" "$LOGS/trsim.log" "$LOGS/flow.log" "$LOGS/md.log" > "$T/out.txt" 2>&1 \
  && echo "PASS clean_vs_expect: clean logs pass baseline.expect" || { echo "FAIL clean_vs_expect"; fail=1; }
# host stalls: a timeout is excused (trader.timeouts_stall) only if its late response arrived and the latency minus
# the stall time is <= ack. stall passes baseline.expect (trader.timeouts_real 0); a stall with no response (lost
# order), a response too slow even without the freeze, and a timeout with no stall all fail it
for case in stall stall_lost stall_slow timeout_real; do
  python3 "$HERE/mutate.py" "$LOGS" "$T/$case" $case "$TP"
  "$SC" --trader-port "$TP" --expect "$EXP" "$T/$case/exsim.log" "$T/$case/trsim.log" "$T/$case/flow.log" \
    "$T/$case/md.log" > "$T/out.txt" 2>&1; rc=$?
  stall=$(grep -c "host stalls (all logs silent" "$T/out.txt")
  if [ $case = stall ]; then
    if [ $rc = 0 ] && [ $stall = 1 ] && grep -q "late only because of one: 1" "$T/out.txt"; then
      echo "PASS stall: a timeout answered late because of a 50 ms freeze is excused, baseline.expect passes"
    else echo "FAIL stall: exit $rc, stall lines $stall"; fail=1; fi
  elif [ $rc = 1 ] && grep -q "MISS  metric trader.timeouts_real" "$T/out.txt" && \
       { [ $case = timeout_real ] || [ $stall = 1 ]; }; then
    echo "PASS $case: the timeout is real and fails baseline.expect"
  else echo "FAIL $case: exit $rc, stall lines $stall"; fail=1; fi
done

python3 "$HERE/test_layout.py" "$SC" || fail=1
rm -rf "$T"
exit $fail
