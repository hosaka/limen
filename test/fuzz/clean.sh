#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=test/vm/log.sh
. "$repo/test/vm/log.sh"

out=$(realpath -m "${FUZZ_OUT:-$repo/out/fuzz}")
[ -d "$out" ] || exit 0

# run.sh holds this lock while zig fuzzes, and the fuzzer works in cache/ and run.sh reads the crash from it.
exec {lock}>"$out/lock"
if ! flock -n "$lock"; then
  info "a fuzz run is using $out, leaving it"
  exit 0
fi

# Zig's cache always has h/, the check keeps a wrong FUZZ_OUT from taking some other cache/ with it.
if [ -d "$out/cache/h" ]; then
  if rm -rf --one-file-system "$out/cache" 2>/dev/null; then
    info "removed $out/cache"
  else
    warning "could not remove $out/cache, delete it by hand"
  fi
fi
shopt -s nullglob
logs=("$out"/runs/*.log)
if [ "${#logs[@]}" -ne 0 ]; then
  if rm -f "${logs[@]}" 2>/dev/null; then
    info "removed ${#logs[@]} run logs from $out/runs"
  else
    warning "could not remove the run logs in $out/runs, delete them by hand"
  fi
  rmdir "$out/runs" 2>/dev/null || :
fi

if [ -n "$(find "$out/crashes" -type f -print -quit 2>/dev/null)" ]; then
  info "kept the crash inputs in $out/crashes"
fi
