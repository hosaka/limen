#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/../../vm/tests/testlib.sh"

out=$tmp/out

clean() {
  status=0
  msg=$(FUZZ_OUT=$out test/fuzz/clean.sh 2>&1) || status=$?
}

fill() {
  rm -rf "$out"
  mkdir -p "$out/cache/h" "$out/cache/f" "$out/runs" "$out/crashes/limine_conf"
  echo x >"$out/cache/f/input"
  echo log >"$out/runs/20261212T091326Z.log"
  echo log >"$out/runs/20261212T101326Z.log"
  echo crash >"$out/crashes/limine_conf/20261212T091326Z"
}

fill
clean
t_eq 0 "$status" "clean exits 0"
t_fails "the cache goes" test -e "$out/cache"
t_fails "the run logs go" test -e "$out/runs"
t_ok "the crash inputs stay" test -f "$out/crashes/limine_conf/20261212T091326Z"
t_eq "[clean.sh] removed $out/cache
[clean.sh] removed 2 run logs from $out/runs
[clean.sh] kept the crash inputs in $out/crashes" "$msg" "clean names what it removed and kept"

fill
exec {held}>"$out/lock"
flock -s "$held"
clean
exec {held}>&-
t_eq 0 "$status" "clean during a run exits 0"
t_ok "a run's cache stays" test -f "$out/cache/f/input"
t_ok "a run's logs stay" test -f "$out/runs/20261212T091326Z.log"
t_eq "[clean.sh] a fuzz run is using $out, leaving it" "$msg" "clean says why it leaves the output"

rm -rf "$out"
mkdir -p "$out/cache/other" "$out/runs"
echo notes >"$out/runs/notes"
clean
t_ok "a cache/ that is not Zig's stays" test -d "$out/cache/other"
t_ok "a file in runs/ that is not a log stays" test -f "$out/runs/notes"
t_eq "" "$msg" "clean with nothing of a run's says nothing"

status=0
msg=$(FUZZ_OUT=$tmp/none test/fuzz/clean.sh 2>&1) || status=$?
t_eq 0 "$status" "clean without an out directory exits 0"
t_eq "" "$msg" "clean without an out directory says nothing"
t_fails "clean without an out directory creates none" test -e "$tmp/none"

t_done
