#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"

log=$PWD/test/vm/log.sh
timed='^\[t\]\[[0-9]{2}:[0-9]{2}:[0-9]{2}\] msg$'
esc=$'\e'
unset CI

t_match() {
  if [[ $2 =~ $3 ]]; then t_pass; else t_fail "$1: $2"; fi
}

# run <script>: a script that sources log.sh, stderr merged into stdout, the status in $status
run() {
  status=0
  out=$(bash -c ". '$log'; $1" 2>&1) || status=$?
}

run 'info hello'
t_eq 0 "$status" "info succeeds"
t_eq "[bash] hello" "$(sed -E 's/\[[0-9:]{8}\]//' <<<"$out")" "the tag defaults to the name of the script"

printf '#!/bin/bash\n. %q\ninfo hi\n' "$log" >"$tmp/named.sh"
t_eq "[named.sh] hi" "$(CI=true bash "$tmp/named.sh" 2>&1)" "a script's own name is the default tag"

run 'tag=before; info one'
t_match "a tag set before the call wins" "$out" "^\[before\]\["
out=$(CI=true bash -c "tag=pre; . '$log'; info x" 2>&1)
t_eq "[pre] x" "$out" "a tag set before sourcing wins"
out=$(CI=true bash -c "set -u; . '$log'; info x" 2>&1)
t_eq "[bash] x" "$out" "sourcing works under set -u"
run 'info one; tag=after; info two'
t_match "a tag set after sourcing wins" "$out" $'\n\\[after\\]\\['
run 'tag=; info one'
t_match "an empty tag falls back to the script name" "$out" "^\[bash\]\["

run 'tag=t; info msg'
t_match "the line has a time without CI" "$out" "$timed"
CI=false run 'tag=t; info msg'
t_match "CI=false keeps the time" "$out" "$timed"
CI='' run 'tag=t; info msg'
t_match "an empty CI keeps the time" "$out" "$timed"
CI=true run 'tag=t; info msg'
t_eq "[t] msg" "$out" "CI=true leaves out the time"

for fn in info success header warning; do
  CI=true run "tag=t; $fn a b"
  t_eq "[t] a b" "$out" "$fn prints its arguments"
  stdout=$(CI=true bash -c ". '$log'; tag=t; $fn x" 2>/dev/null)
  t_eq "" "$stdout" "$fn writes nothing to stdout"
done

CI=true run 'tag=t; error boom; echo after'
t_eq 1 "$status" "error exits 1"
t_eq "[t] boom" "$out" "error prints and stops the script"

CI=true run 'tag=t; fail bad; echo "after $?"'
t_eq 0 "$status" "the script continues after fail"
t_eq "[t] bad"$'\n'"after 1" "$out" "fail prints and returns 1"
t_eq "" "$(CI=true bash -c ". '$log'; tag=t; fail x" 2>/dev/null || true)" "fail writes nothing to stdout"

CI=true run 'set -euo pipefail; info a; success b; header c; warning d; fail e || true; echo ok'
t_eq "[bash] a"$'\n'"[bash] b"$'\n'"[bash] c"$'\n'"[bash] d"$'\n'"[bash] e"$'\nok' "$out" "every function works under set -u"
CI=true run 'set -u; unset tag; info a'
t_eq "[bash] a" "$out" "an unset tag works under set -u"

CI=true run 'tag=t; error x'
t_ok "no escape codes when stderr is not a terminal" test "${out//$'\e'/}" = "$out"
if command -v script >/dev/null && [ -n "$(TERM=xterm tput setaf 1 2>/dev/null)" ]; then
  colored=$(CI=true TERM=xterm script -qec "bash -c \". '$log'; tag=t; info x; warning y\"" /dev/null || true)
  t_match "escape codes on a terminal" "$colored" "$esc"
  # run.sh sources log.sh on the terminal and later redirects stderr to a file
  CI=true TERM=xterm script -qec "bash -c \". '$log'; tag=t; fail x 2>'$tmp/redirected'\" || true" /dev/null >/dev/null
  t_eq "[t] x" "$(cat "$tmp/redirected")" "no escape codes in a file stderr is redirected to after sourcing"
else
  echo "SKIP log_test terminal checks: no script or tput with an xterm entry"
fi
t_done
