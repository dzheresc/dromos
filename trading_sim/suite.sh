#!/bin/bash
# suite.sh [--remote HOST] [-o OUTDIR] [SCENARIO...]: run scenarios (default: all in configs/scenarios) and print a
# table; exit 1 if any fails. Each run is run.sh -s NAME (or remote.sh HOST -s NAME) into OUTDIR/NAME.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REMOTE=""; OUT=""
while [ $# -gt 0 ]; do
  case $1 in --remote) REMOTE=$2; shift 2 ;; -o) OUT=$2; shift 2 ;; -*) echo "usage: $0 [--remote HOST] [-o OUT] [SCENARIO...]" >&2; exit 2 ;; *) break ;; esac
done
LIST=("$@")
[ ${#LIST[@]} -gt 0 ] || for f in "$HERE"/configs/scenarios/*.conf; do LIST+=("$(basename "$f" .conf)"); done
[ -n "$OUT" ] || OUT=$(mktemp -d /tmp/trading_suite.XXXXXX)
mkdir -p "$OUT" || exit 2
fail=0; rows=()
for s in "${LIST[@]}"; do
  t0=$(date +%s)
  if [ -n "$REMOTE" ]; then "$HERE/remote.sh" "$REMOTE" -s "$s" -o "$OUT/$s" > "$OUT/$s.txt" 2>&1
  else "$HERE/run.sh" -s "$s" -o "$OUT/$s" > "$OUT/$s.txt" 2>&1; fi
  rc=$?
  res=$(grep -E '^(PASS|FAIL):' "$OUT/$s.txt" | tail -1)
  [ $rc = 0 ] || fail=1
  rows+=("$(printf '%-14s %-4s %4ss  %s' "$s" "$([ $rc = 0 ] && echo PASS || echo FAIL)" $(( $(date +%s) - t0 )) "$res")")
  echo "${rows[-1]}"
done
echo; echo "suite: ${#LIST[@]} scenarios, output $OUT"; printf '%s\n' "${rows[@]}"
exit $fail
