#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/log.sh
. "$(dirname "$0")/../vm/log.sh"

cd "$(dirname "$0")/../.."

limit=${1:-}
out=${FUZZ_OUT:-$PWD/out/fuzz}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
crash=$out/cache/f/crash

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
