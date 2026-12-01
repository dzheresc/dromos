#!/bin/bash
# deploy.sh - copy this folder's host tools (ku5p_exchange: exlog exctl; k7_trader: trlog trctl) to
# ~/hwtools/bin on a lab host, with a sha256 check. scp only: nothing is built on the target.
# Byte-identical copies in ku5p_exchange/host/ and k7_trader/host/.
#   ./deploy.sh [-n] [--allow-dirty] [HOST]   default HOST oldgamer; -n = show what would be copied
#   ./deploy.sh --local DIR                    same steps into a local directory (tests)
# Refuses a stale build (make -q: a source is newer than the binary) and, unless --allow-dirty,
# uncommitted changes in this design folder. Each installed tool gets <tool>.version next to it
# (git describe, sha256, date). Build first (on the build VM): see Makefile.
# Exit code: 0 ok, 1 a check failed, 2 usage.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
DESIGN=$(basename "$(dirname "$HERE")")
case "$DESIGN" in
  ku5p_exchange) TOOLS="exlog exctl" ;;
  k7_trader) TOOLS="trlog trctl" ;;
  *) echo "deploy.sh: run it from ku5p_exchange/host or k7_trader/host" >&2; exit 2 ;;
esac
DRY=0; HOST=oldgamer; LOCAL=""; ALLOW_DIRTY=0
while [ $# -gt 0 ]; do
  case "$1" in
    -n) DRY=1 ;;
    --allow-dirty) ALLOW_DIRTY=1 ;;
    --local) LOCAL=${2:?--local needs a directory}; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    -*) echo "deploy.sh: unknown option $1" >&2; exit 2 ;;
    *) HOST=$1 ;;
  esac
  shift
done
DEST=hwtools/bin                       # relative to $HOME on the target
if [ -n "$LOCAL" ]; then
  run() { (cd "$LOCAL" && sh -c "$1"); }        # the same remote steps, run locally
  put() {                                       # DEPLOY_TEST_CORRUPT=1: damage the copy (tests)
    cp "$1" "$LOCAL/$2" && { [ "${DEPLOY_TEST_CORRUPT:-0}" = 1 ] && printf x >> "$LOCAL/$2"; true; }
  }
else
  run() { ssh -o BatchMode=yes "$HOST" "$1"; }
  put() { scp -q "$1" "$HOST:$2"; }
fi
where=${LOCAL:-$HOST}

# Which commit the binaries come from. What they are built from (host/ and include/) must be committed,
# or the version would not say what was deployed.
if git -C "$HERE" rev-parse --git-dir > /dev/null 2>&1; then
  DESCRIBE=$(git -C "$HERE" describe --always --abbrev=10 2>/dev/null)   # folder dirtiness: below
  DIRTY=$(git -C "$HERE" status --porcelain -- "$HERE" "$HERE/../include" 2>/dev/null | grep -v '/build/' | head -5)
else
  DESCRIBE="unknown (not a git checkout)"
  DIRTY="(not a git checkout)"
fi
if [ -n "$DIRTY" ] && [ $ALLOW_DIRTY = 0 ] && [ $DRY = 0 ]; then
  echo "FAIL  $DESIGN has uncommitted changes; commit them, or deploy with --allow-dirty:"
  echo "$DIRTY" | sed 's/^/        /'
  exit 1
fi
[ -n "$DIRTY" ] && DESCRIBE="$DESCRIBE (uncommitted changes in $DESIGN)"

files=""
for t in $TOOLS; do
  f=$HERE/build/$t
  if [ ! -x "$f" ]; then echo "skip  $t: build/$t not built (make)"; continue; fi
  if ! file -b "$f" | grep -q 'statically linked'; then echo "FAIL  $t: not a static binary"; exit 1; fi
  if ! make -q -C "$HERE" "build/$t" > /dev/null 2>&1; then
    echo "FAIL  $t: build/$t is stale (a source is newer); rebuild with make first"; exit 1
  fi
  files="$files $t"
done
[ -n "$files" ] || { echo "deploy.sh: nothing to deploy"; exit 1; }
echo "from  $DESCRIBE"
if [ $DRY = 1 ]; then
  for t in $files; do echo "would copy build/$t ($(sha256sum "$HERE/build/$t" | cut -c1-16)) -> $where:~/$DEST/$t"; done
  exit 0
fi
run "mkdir -p $DEST" || { echo "FAIL  cannot create ~/$DEST on $where"; exit 1; }
rc=0
for t in $files; do
  want=$(sha256sum "$HERE/build/$t" | cut -d' ' -f1)
  tmp=$(run "mktemp $DEST/.$t.XXXXXX") || { echo "FAIL  $t: mktemp on $where failed"; rc=1; continue; }
  put "$HERE/build/$t" "$tmp" || { echo "FAIL  $t: copy failed"; run "rm -f $tmp"; rc=1; continue; }
  got=$(run "sha256sum $tmp" | cut -d' ' -f1)
  if [ "$got" != "$want" ]; then
    echo "FAIL  $t: sha256 on $where is ${got:-?}, expected $want; not installed"
    run "rm -f $tmp"; rc=1; continue
  fi
  # Atomic replace: a running copy keeps its inode; the next start gets the new binary.
  ver="$t $DESCRIBE sha256 $want deployed $(date -u +%FT%TZ)"
  run "chmod 755 $tmp && mv -f $tmp $DEST/$t && printf '%s\n' '$ver' > $DEST/$t.version" \
    || { echo "FAIL  $t: install failed"; run "rm -f $tmp"; rc=1; continue; }
  echo "ok    $t -> $where:~/$DEST/$t  sha256 ${want:0:16}  ($DEST/$t.version)"
done
exit $rc
