#!/bin/bash
# remote_cleanup.sh DIR: run on the build-pool host by remote.sh's trap (ssh HOST bash -s -- DIR < this file).
# Signals the run's process group only if DIR/pgid still exists (a normal finish removes it, so a PGID the system
# may have reused is never signalled) and every member of that group is this run (its cwd or argv lies under DIR).
# Then TERM, a short grace, KILL, and the directory is removed. Nothing is killed by name or pattern.
R=$1
pg=$(cat "$R/pgid" 2>/dev/null)
if [ -n "$pg" ]; then
  n=0; ours=1
  for p in $(pgrep -g "$pg"); do
    n=$((n + 1))
    # "$R/" with the trailing slash, so ~/build/tsim-ab never matches ~/build/tsim-abc
    cwd="$(readlink "/proc/$p/cwd" 2>/dev/null)/"
    arg="$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)"
    case "$cwd" in "$R/"*) continue ;; esac
    case "$arg" in *"$R/"*) continue ;; esac
    ours=0
  done
  if [ "$n" -gt 0 ] && [ "$ours" = 1 ]; then
    kill -TERM -- "-$pg" 2>/dev/null; sleep 1; kill -KILL -- "-$pg" 2>/dev/null
  elif [ "$n" -gt 0 ]; then
    echo "remote.sh: process group $pg is not this run's any more, not signalled" >&2
  fi
fi
rm -rf "$R"
