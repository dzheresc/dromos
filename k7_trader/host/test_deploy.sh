#!/bin/bash
# test_deploy.sh - deploy.sh in --local mode (no remote host), on a copy of this design folder (so
# the stale and uncommitted checks can be exercised without touching the checkout). Byte-identical in
# both host folders. Build first (make).
HERE=$(cd "$(dirname "$0")" && pwd)
DESIGN=$(basename "$(dirname "$HERE")")
W=$(mktemp -d "${TMPDIR:-/tmp}/deploy-test.XXXXXX"); trap 'rm -rf "$W"' EXIT
fails=0; pass() { echo "PASS  $1"; }; fail() { echo "FAIL  $1: $2"; fails=$((fails + 1)); }
tools=$(ls "$HERE"/build 2>/dev/null | grep -E '^(exlog|exctl|trlog|trctl)$' | tr '\n' ' ')
[ -n "$tools" ] || { echo "build first (make)"; exit 1; }
mkdir -p "$W/src/$DESIGN" "$W/dst"
cp -a "$HERE" "$W/src/$DESIGN/host"; cp -a "$HERE/../include" "$W/src/$DESIGN/include"   # mtimes kept
D=$W/src/$DESIGN/host/deploy.sh

out=$("$D" -n --local "$W/dst" 2>&1); rc=$?
[ $rc = 0 ] && [ ! -d "$W/dst/hwtools" ] && grep -q 'would copy' <<< "$out" && grep -q '^from  unknown (not a git checkout)' <<< "$out" \
  && pass "-n: lists, prints the source version, copies nothing" || fail "dry run" "$out"
out=$("$D" --local "$W/dst" 2>&1); rc=$?
[ $rc = 1 ] && grep -q 'uncommitted changes; commit them, or deploy with --allow-dirty' <<< "$out" && [ ! -d "$W/dst/hwtools" ] \
  && pass "not a committed tree: refused without --allow-dirty" || fail "dirty refusal" "rc $rc: $out"
out=$("$D" --allow-dirty --local "$W/dst" 2>&1); rc=$?
ok=1; for t in $tools; do
  cmp -s "$HERE/build/$t" "$W/dst/hwtools/bin/$t" && [ -x "$W/dst/hwtools/bin/$t" ] || ok=0
  grep -q "^$t unknown (not a git checkout) (uncommitted changes in $DESIGN) sha256 $(sha256sum "$HERE/build/$t" | cut -d' ' -f1) deployed 20" "$W/dst/hwtools/bin/$t.version" || ok=0
done
[ $rc = 0 ] && [ $ok = 1 ] && [ -z "$(ls -A "$W/dst/hwtools/bin" | grep '^\.')" ] \
  && pass "install: $tools byte-identical, executable, .version written, no temp files" || fail "install" "rc $rc: $out"
before=$(sha256sum "$W"/dst/hwtools/bin/* | sort)
out=$(DEPLOY_TEST_CORRUPT=1 "$D" --allow-dirty --local "$W/dst" 2>&1); rc=$?
after=$(sha256sum "$W"/dst/hwtools/bin/* | sort)
[ $rc = 1 ] && grep -q 'FAIL .*sha256 on .* not installed' <<< "$out" && [ "$before" = "$after" ] && [ -z "$(ls -A "$W/dst/hwtools/bin" | grep '^\.')" ] \
  && pass "corrupted copy: refused, installed files unchanged, temp removed" || fail "corrupt" "rc $rc: $out"
touch "$W/src/$DESIGN/host/fpgalog.h"     # a source newer than the binaries
out=$("$D" --allow-dirty --local "$W/dst" 2>&1); rc=$?
[ $rc = 1 ] && grep -q 'is stale (a source is newer); rebuild with make first' <<< "$out" \
  && pass "stale build (source newer than binary): refused" || fail "stale" "rc $rc: $out"
echo "$fails failed"; exit $fails
