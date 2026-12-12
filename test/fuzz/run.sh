#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=test/vm/log.sh
. "$repo/test/vm/log.sh"

limit=${1:-}
out=$(realpath -m "${FUZZ_OUT:-$repo/out/fuzz}")
cd "$repo"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
crash=$out/cache/f/crash

mkdir -p "$out"
# clean.sh leaves the output alone while a run holds this lock. Zig's processes inherit it, so it lasts as long as
# they do.
exec {lock}>"$out/lock"
flock -s "$lock"
mkdir -p "$out/runs"
rm -f "$crash"

# Ctrl-C ends zig, and the script still has to look for the crash that zig left behind.
interrupted=''
trap 'interrupted=1' INT

status=0
"${ZIG:-zig}" build fuzz "--fuzz${limit:+=$limit}" --cache-dir "$out/cache" 2>&1 |
  tee -i "$out/runs/$stamp.log" >&2 || status=$?

if [ -e "$crash" ]; then
  name=$(sed -n "s/^error: test '\(.*\)' [a-z].*; input saved to .*/\1/p" "$out/runs/$stamp.log" | head -n 1)
  file=unknown
  if [ -n "$name" ]; then
    file=${name%%.test.*}
    file=${file//.//}
  fi
  mkdir -p "$out/crashes/$file"
  kept=$out/crashes/$file/$stamp
  mv "$crash" "$kept"
  fail "fuzz test '$name' crashed, its input is $kept" || :
  info "keep it with: mkdir -p test/fuzz/corpus/$file && cp $kept test/fuzz/corpus/$file/<what-it-tests>, see test/fuzz/README.md"
  exit 1
fi

if [ "$status" -ne 0 ] && [ -z "$interrupted" ]; then
  error "zig build fuzz failed"
fi
success "no crashes"
