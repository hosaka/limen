#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/../../vm/tests/testlib.sh"

out=$tmp/out
args=$tmp/zig-args

# A stand-in for zig: it records its arguments and plays out a crash or a failure on request.
stub=$tmp/stub-zig
cat >"$stub" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" >"${STUB_ARGS}"
while [ "$#" -gt 0 ]; do
  if [ "$1" = --cache-dir ]; then cache=$2; fi
  shift
done
mkdir -p "$cache/f"
if flock -n "$cache/../lock" true; then echo free; else echo held; fi >"${STUB_ARGS}.lock"
if [ -n "${STUB_CRASH:-}" ]; then printf '%s' "$STUB_CRASH" >"$cache/f/crash"; fi
if [ -n "${STUB_NAME:-}" ]; then
  how=${STUB_HOW:-exited with code 1}
  echo "error: test '$STUB_NAME' $how; input saved to '$cache/f/crash'" >&2
fi
exit "${STUB_EXIT:-0}"
STUB
chmod 755 "$stub"

fuzz() {
  STUB_ARGS=$args ZIG=$stub FUZZ_OUT=$out test/fuzz/run.sh "$@" >/dev/null 2>"$tmp/stderr"
}

fresh() {
  rm -rf "$out" "$args"
}

# Without nullglob, a glob that matches nothing stays one literal word, and a count of 1 would pass on nothing.
entries_of() {
  shopt -s nullglob
  entries=("$1"/*)
  shopt -u nullglob
}

fresh
status=0
fuzz 5K || status=$?
t_eq 0 "$status" "a clean run exits 0"
t_eq "$(printf '%s\n' build fuzz --fuzz=5K --cache-dir "$out/cache")" "$(cat "$args")" "the limit goes to zig"
t_eq held "$(cat "$args.lock")" "zig runs while run.sh holds the lock that clean.sh checks"

fresh
fuzz || true
t_eq "--fuzz" "$(sed -n 3p "$args")" "without a limit, zig fuzzes until stopped"

fresh
status=0
STUB_CRASH=abc STUB_NAME='layout.versioned.test.fuzz: x' fuzz 5K || status=$?
t_eq 1 "$status" "a crash fails the run"
entries_of "$out/crashes/layout/versioned"
t_eq 1 "${#entries[@]}" "a crash is kept under crashes/ by file"
t_eq abc "$(cat "${entries[0]}")" "the kept crash holds the input"
t_fails "the crash leaves the cache" test -e "$out/cache/f/crash"
t_ok "the next step names the corpus directory" grep -q 'test/fuzz/corpus/layout/versioned/' "$tmp/stderr"
entries_of "$out/runs"
t_eq 1 "${#entries[@]}" "each run keeps one log"
t_ok "the log holds the output of zig" grep -q "^error: test 'layout.versioned.test.fuzz: x'" "${entries[0]}"

fresh
status=0
STUB_CRASH=abc STUB_NAME='mountinfo.test.fuzz: z' STUB_HOW='terminated with signal ABRT' fuzz 5K || status=$?
t_eq 1 "$status" "a crash that panicked fails the run"
entries_of "$out/crashes/mountinfo"
t_eq 1 "${#entries[@]}" "a crash that panicked is kept under its file too"
t_eq abc "$(cat "${entries[0]}" 2>/dev/null || true)" "a crash that panicked keeps its input"
t_ok "a crash that panicked names its test" grep -q "fuzz test 'mountinfo.test.fuzz: z' crashed" "$tmp/stderr"

fresh
mkdir -p "$out/cache/f"
echo old >"$out/cache/f/crash"
status=0
fuzz 5K || status=$?
t_eq 0 "$status" "a crash from an earlier run is not reported"
t_fails "no crashes directory after a clean run" test -e "$out/crashes"

fresh
status=0
STUB_CRASH=abc STUB_NAME='record.test.fuzz: y' STUB_EXIT=130 fuzz 5K || status=$?
t_eq 1 "$status" "a run stopped with Ctrl-C still fails on its crash"
entries_of "$out/crashes/record"
t_eq 1 "${#entries[@]}" "a run stopped with Ctrl-C keeps its crash"

# run.sh runs from a stand-in repository in $tmp, so that a FUZZ_OUT taken from the wrong directory lands in $tmp too.
fresh
mkdir -p "$tmp/repo/test/fuzz" "$tmp/repo/test/vm" "$tmp/caller"
ln -s "$PWD/test/fuzz/run.sh" "$tmp/repo/test/fuzz/run.sh"
ln -s "$PWD/test/vm/log.sh" "$tmp/repo/test/vm/log.sh"
caller=$(realpath "$tmp/caller")
status=0
(cd "$caller" && STUB_ARGS=$args ZIG=$stub FUZZ_OUT=relative "$tmp/repo/test/fuzz/run.sh" 5K >/dev/null 2>&1) || status=$?
t_eq 0 "$status" "a run with a relative FUZZ_OUT exits 0"
t_eq "$caller/relative/cache" "$(sed -n 5p "$args")" "a relative FUZZ_OUT is taken from the caller's directory"
t_ok "the log of a relative FUZZ_OUT is in the caller's directory" test -d "$caller/relative/runs"

fresh
status=0
STUB_EXIT=2 fuzz 5K || status=$?
t_ok "a failing build fails the run" test "$status" -ne 0
t_fails "a failing build keeps no crash" test -e "$out/crashes"

t_done
