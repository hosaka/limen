#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"

recipes=$tmp/recipes
out=$tmp/out
mkdir -p "$recipes/fake"
echo a >"$recipes/fake/build.sh"
current=$(VM_RECIPES=$recipes test/vm/hash.sh fake)
other=0123456789ab
stamp=20261208T202551Z

clean() {
  status=0
  VM_RECIPES=$recipes VM_OUT=$out test/vm/clean.sh 2>"$tmp/stderr" || status=$?
}

image() {
  mkdir -p "$out/fake-$1"
  touch "$out/fake-$1/manifest" "$out/fake-$1.lock"
}

# Stand-ins for a run.sh that still runs, a QEMU that a killed run.sh left behind, and a process that has the id
# of an ended run.sh. The trailing : keeps bash from replacing itself with sleep, so that the command line stays.
printf 'sleep 60\n:\n' >"$tmp/run.sh"
bash "$tmp/run.sh" 2>/dev/null &
script=$!
mkdir -p "$out/runs"
qemu_run=$out/runs/fake-lock-$stamp-999999
mkdir -p "$qemu_run"
bash -c 'sleep 60; :' "$qemu_run/qemu.pid" 2>/dev/null &
qemu=$!
echo "$qemu" >"$qemu_run/qemu.pid"
sleep 60 &
other_process=$!
trap 'pkill -P "$script"; pkill -P "$qemu"; kill "$script" "$qemu" "$other_process" 2>/dev/null; rm -rf "$tmp"' EXIT

image "$current"
image "$other"
mkdir -p "$out/fake-$other.tmp" \
  "$out/runs/fake-first-use-$stamp-$script" \
  "$out/runs/fake-first-use-$stamp-$script-2" \
  "$out/runs/fake-first-use-$stamp-$other_process" \
  "$out/runs/fake-first-use-$stamp-999999-2" \
  "$out/runs/notes"
clean
t_eq 0 "$status" "clean exits 0"
t_ok "the current image stays" test -f "$out/fake-$current/manifest"
t_ok "the current image's lock stays" test -e "$out/fake-$current.lock"
t_fails "another recipe's image goes" test -e "$out/fake-$other"
t_fails "another recipe's work directory goes" test -e "$out/fake-$other.tmp"
t_fails "another recipe's lock goes" test -e "$out/fake-$other.lock"
t_ok "the run of a live run.sh stays" test -d "$out/runs/fake-first-use-$stamp-$script"
t_ok "the second run of a scenario stays while its run.sh runs" test -d "$out/runs/fake-first-use-$stamp-$script-2"
t_ok "a run whose QEMU still runs stays" test -d "$qemu_run"
t_fails "a run whose id another process took goes" test -e "$out/runs/fake-first-use-$stamp-$other_process"
t_fails "the second run of an ended run.sh goes" test -e "$out/runs/fake-first-use-$stamp-999999-2"
t_ok "a directory that no run named stays" test -d "$out/runs/notes"
t_ok "clean names a run it leaves" grep -qF "[clean.sh] $out/runs/fake-first-use-$stamp-$script is in use, leaving it" "$tmp/stderr"

rm -rf "$out"
image "$other"
clean
t_eq 0 "$status" "clean without the current recipe's image exits 0"
t_ok "without the current recipe's image, the others stay" test -f "$out/fake-$other/manifest"
t_eq "[clean.sh] no fake image for the current recipe yet, leaving the others" "$(cat "$tmp/stderr")" \
  "clean says why it leaves the images"

if [ "$(id -u)" -ne 0 ]; then
  rm -rf "$out"
  image "$current"
  image "$other"
  echo b >"$recipes/fake/unreadable"
  chmod 000 "$recipes/fake/unreadable"
  clean
  chmod 644 "$recipes/fake/unreadable"
  rm "$recipes/fake/unreadable"
  t_eq 0 "$status" "clean with a recipe it cannot hash exits 0"
  t_ok "a recipe that cannot be hashed keeps its image" test -f "$out/fake-$current/manifest"
  t_ok "a recipe that cannot be hashed keeps the other images" test -f "$out/fake-$other/manifest"
  t_ok "clean says it could not hash the recipe" grep -qF "could not hash the fake recipe, leaving its images" "$tmp/stderr"
else
  echo "SKIP clean_test: root reads an unreadable recipe file"
fi

status=0
VM_RECIPES=$recipes VM_OUT=$tmp/none test/vm/clean.sh 2>/dev/null || status=$?
t_eq 0 "$status" "clean without an out directory exits 0"

t_done
