#!/bin/bash
set -euo pipefail

# script runs the command under a pty, so stdout and stderr are terminals, as when a person runs it.
version_on_terminal() {
  vm_ok "$1 script -qec 'limen --version' /dev/null" | tr -d '\r' | sed -E 's/\x1b\[[0-9;?]*[A-Za-z]//g'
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

out=$(version_on_terminal "TERM=xterm-256color COLORTERM=truecolor")
icon=$(tail -n 10 <<<"$out" | head -n 8 | sed -E 's/ +$//')
assert_eq "$expected" "$icon" "the icon of --version on a terminal"
assert_eq "" "$(tail -n 2 <<<"$out" | head -n 1)" "the empty line before the version on a terminal"
assert_contains "$(tail -n 1 <<<"$out")" "limen " "the last line of --version on a terminal"

out=$(version_on_terminal "NO_COLOR=1 TERM=xterm-256color")
[[ $out != *▀* ]] || fail "the icon of --version with NO_COLOR is drawn"
assert_eq "limen " "$(tail -n 1 <<<"$out" | cut -c1-6)" "the last line of --version with NO_COLOR"

out=$(version_on_terminal "TERM=dumb")
[[ $out != *▀* ]] || fail "the icon of --version with TERM=dumb is drawn"
