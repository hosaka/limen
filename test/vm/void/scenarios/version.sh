#!/bin/bash
set -euo pipefail

# script runs the command under a pty, so stdout and stderr are terminals, as when a person runs it. The pty has no
# size of its own when the harness's ssh has no terminal, so the command sets one first.
on_terminal() {
  local env=$1 size=$2 command=$3
  vm_ok "$env script -qec 'stty $size; $command' /dev/null" | tr -d '\r' | sed -E 's/\x1b\[[0-9;?]*[A-Za-z]//g'
}

assert_only_version() {
  [[ $1 =~ ^limen\ [0-9][^[:space:]]*$ ]] || fail "the output of --version $2: '$1'"
}

vm_run "limen --version"
assert_eq 0 "$VM_STATUS" "the status of --version without a terminal"
assert_eq "" "$VM_STDERR" "the errors of --version without a terminal"
[[ $VM_STDOUT =~ ^limen\ [0-9][^[:space:]]*$ ]] || fail "the output of --version without a terminal: '$VM_STDOUT'"

expected=$(
  printf '%s\n' \
    "      ▄▀▀▄" \
    "    ▄▄▀▀▀▀▀" \
    "   ▀▀▀▀▀▀▀▀▄▄▄" \
    "▄▀▀▀▀▀▀▀▀▀▀▀▀▀▀▄" \
    "▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀" \
    "▀▀▀▀▀▀▀▀▀▀▀▀▀" \
    "▀▀▀▀▀▀▀▀▀▀▀▀" \
    " ▀▀▀▀▀▀▀▀▀"
)

out=$(on_terminal "TERM=xterm-256color COLORTERM=truecolor" "cols 80 rows 24" "limen --version")
icon=$(tail -n 10 <<<"$out" | head -n 8 | sed -E 's/ +$//')
assert_eq "$expected" "$icon" "the icon of --version on a terminal"
assert_eq "" "$(tail -n 2 <<<"$out" | head -n 1)" "the empty line before the version on a terminal"
[[ $(tail -n 1 <<<"$out") == limen\ * ]] || fail "the last line of --version on a terminal: '$(tail -n 1 <<<"$out")'"

out=$(on_terminal "NO_COLOR=1 TERM=xterm-256color" "cols 80 rows 24" "limen --version")
assert_only_version "$out" "with NO_COLOR"

out=$(on_terminal "TERM=dumb" "cols 80 rows 24" "limen --version")
assert_only_version "$out" "with TERM=dumb"

out=$(on_terminal "TERM=xterm-256color" "cols 10 rows 24" "limen --version")
assert_only_version "$out" "on a terminal 10 columns wide"

out=$(on_terminal "TERM=xterm-256color" "cols 80 rows 8" "limen --version")
assert_only_version "$out" "on a terminal 8 rows tall"

out=$(on_terminal "TERM=xterm-256color" "cols 80 rows 24" "limen --version 2>/dev/null")
assert_only_version "$out" "when stderr is not a terminal"

out=$(on_terminal "TERM=xterm-256color" "cols 80 rows 24" "limen --version | cat")
assert_only_version "$out" "when stdout is not a terminal"
