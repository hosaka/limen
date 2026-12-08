#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"
unset VM_JOBS FAKE_PORTS_TAKEN

# The run.sh of interrupt_fake has a process group of its own, which a Ctrl-C on the self-test does not reach.
interrupt_run=
stop_interrupt_run() {
  if [ -n "$interrupt_run" ]; then
    kill -TERM "$interrupt_run" 2>/dev/null || true
    wait "$interrupt_run" 2>/dev/null || true
  fi
}
trap 'stop_interrupt_run; rm -rf "$tmp"' EXIT

# A fake image whose VMs are stand-ins. The stand-in QEMU starts a process in a session of its own, named after
# QEMU's arguments as vm_is_qemu expects, which takes a moment to exit on SIGTERM as QEMU does; the stand-in ssh
# reaches it on its port and ends it at once on poweroff.
recipes=$tmp/recipes
out=$tmp/out
export FAKE_VM_STATE=$tmp/state
mkdir -p "$recipes/fake/scenarios" "$tmp/bin"
echo : >"$recipes/fake/build.sh"
: >"$recipes/fake/lib.sh"
image=$out/fake-$(VM_RECIPES=$recipes test/vm/hash.sh fake)
mkdir -p "$image"
touch "$image/manifest" "$image/id_ed25519" "$image/disk.qcow2" "$image/ovmf-vars.fd"

# A start fails, the way QEMU fails when it cannot bind the forwarded port, on a port another stand-in VM holds,
# and on the ports of the first $FAKE_PORTS_TAKEN starts in a run directory, which stay taken.
cat >"$tmp/bin/qemu-system-x86_64" <<'EOF'
#!/bin/bash
set -euo pipefail
args=("$@")
for i in "${!args[@]}"; do
  case ${args[i]} in
    -pidfile) pidfile=${args[i + 1]} ;;
    -nic) port=${args[i + 1]##*hostfwd=tcp:127.0.0.1:} port=${port%%-*} ;;
  esac
done
run=${pidfile%/qemu.pid}
echo "$port" >>"$FAKE_VM_STATE/ports-${run##*/}"
if [ "$(wc -l <"$FAKE_VM_STATE/ports-${run##*/}")" -le "${FAKE_PORTS_TAKEN:-0}" ]; then
  : >"$FAKE_VM_STATE/vms/$port"
fi
if ! (set -C && : >"$FAKE_VM_STATE/vms/$port") 2>/dev/null; then
  echo "qemu-system-x86_64: Could not set up host forwarding rule 'tcp:127.0.0.1:$port-:22'" >&2
  exit 1
fi
vm='trap "sleep 0.3; : >$FAKE_VM_STATE/terminated/\$\$; exit" TERM; for _ in {1..300}; do sleep 0.1; done'
setsid -f bash -c 'echo "$$" >"$1"; exec -a "$2" bash -c "$3"' fake-vm "$pidfile" "qemu-system-x86_64 $*" "$vm" \
  </dev/null >/dev/null 2>&1
for _ in {1..100}; do
  [ ! -s "$pidfile" ] || break
  sleep 0.01
done
pid=$(cat "$pidfile")
echo "$pid" >"$FAKE_VM_STATE/vms/$port"
: >"$FAKE_VM_STATE/running/$pid"
running=("$FAKE_VM_STATE"/running/*)
echo "${#running[@]}" >>"$FAKE_VM_STATE/concurrency"
EOF
cat >"$tmp/bin/ssh" <<'EOF'
#!/bin/bash
set -euo pipefail
args=("$@")
for i in "${!args[@]}"; do
  [ "${args[i]}" != -p ] || port=${args[i + 1]}
done
vm=$FAKE_VM_STATE/vms/$port
if [ ! -s "$vm" ]; then
  echo "ssh: connect to host 127.0.0.1 port $port: Connection refused" >&2
  exit 255
fi
if [ "${args[-1]}" = poweroff ]; then
  pid=$(cat "$vm")
  rm "$FAKE_VM_STATE/running/$pid" "$vm"
  kill -KILL "$pid"
  while grep -qa . "/proc/$pid/cmdline" 2>/dev/null; do
    sleep 0.01
  done
fi
EOF
printf '#!/bin/sh\n' >"$tmp/bin/scp"
printf '#!/bin/sh\n' >"$tmp/bin/qemu-img"
chmod 755 "$tmp"/bin/*

for name in a b c; do
  echo 'sleep 0.5' >"$recipes/fake/scenarios/$name.sh"
done
printf '%s\n' 'sleep 0.5' 'echo "the fake scenario failed"' false >"$recipes/fake/scenarios/broken.sh"
# It runs until it is stopped, under a name that leftovers finds.
cat >"$recipes/fake/scenarios/slow.sh" <<'EOF'
: >"$FAKE_VM_STATE/scenarios/$BASHPID"
(exec -a "fake-scenario $FAKE_VM_STATE" sleep 30)
EOF

# It kills the bash of its own job with SIGKILL while run.sh is outside wait -n, in print_tail, where the stand-in
# tail holds it until the job is dead: then bash may report the death itself and drop the job from its list,
# unless it is the last one started.
cat >"$recipes/fake/scenarios/killed.sh" <<'EOF'
for _ in {1..100}; do
  [ ! -e "$FAKE_VM_STATE/in-tail" ] || break
  sleep 0.05
done
read -r -a stat <"/proc/$BASHPID/stat"
kill -KILL "${stat[3]}"
: >"$FAKE_VM_STATE/job-killed"
EOF
mkdir "$tmp/holding-tail"
cat >"$tmp/holding-tail/tail" <<EOF
#!/bin/bash
: >"\$FAKE_VM_STATE/in-tail"
for _ in {1..100}; do
  [ ! -e "\$FAKE_VM_STATE/job-killed" ] || break
  sleep 0.05
done
exec $(command -v tail) "\$@"
EOF
chmod 755 "$tmp/holding-tail/tail"

fresh_state() {
  rm -rf "$FAKE_VM_STATE" "$out/runs"
  mkdir -p "$FAKE_VM_STATE/vms" "$FAKE_VM_STATE/running" "$FAKE_VM_STATE/scenarios" "$FAKE_VM_STATE/terminated"
}

# run_fake <scenario>...: runs the scenarios on the fake image, setting status and output.
run_fake() {
  fresh_state
  status=0
  output=$(PATH=$tmp/bin:$PATH VM_OUT=$out VM_RECIPES=$recipes ZIG=true test/vm/run.sh fake "$@" 2>&1) || status=$?
}

run_dirs() {
  find "$out/runs" -mindepth 1 -maxdepth 1 2>/dev/null | sort || true
}

most_vms_at_once() {
  sort -n "$FAKE_VM_STATE/concurrency" 2>/dev/null | tail -n 1
}

qemu_starts() {
  cat "$FAKE_VM_STATE"/ports-* 2>/dev/null | wc -l
}

# leftovers [<text>]: the processes whose command line names the test's directory, and holds the text if given:
# run.sh and its subshells (see interrupt_fake), the stand-in VMs and commands, and the slow scenario.
leftovers() {
  local f args
  for f in /proc/[0-9]*/cmdline; do
    { mapfile -d '' args <"$f"; } 2>/dev/null || continue
    [[ ${args[*]} != *"$tmp/"* || ${args[*]} != *"${1-}"* ]] || echo "${f//[!0-9]/}"
  done
}

# interrupt_fake <signal> <group|process>: runs the slow scenario twice, two at a time, and sends the signal to
# run.sh's process group, as a Ctrl-C on a terminal does, or to run.sh alone, once both scenarios run. Sets status
# and elapsed, and vms_at_exit to the stand-in VMs still running the moment run.sh is gone.
interrupt_fake() {
  local start
  fresh_state
  # With job control, run.sh gets a process group of its own and keeps SIGINT, which a background job of a script
  # ignores. Its own name makes it and its subshells show up in leftovers.
  set -m
  (
    PATH=$tmp/bin:$PATH VM_OUT=$out VM_RECIPES=$recipes ZIG=true VM_JOBS=2 \
      exec -a "fake-run $tmp/" bash test/vm/run.sh fake slow slow >"$tmp/interrupted.log" 2>&1
  ) &
  interrupt_run=$!
  set +m
  for _ in {1..50}; do
    [ "$(find "$FAKE_VM_STATE/scenarios" -type f | wc -l)" -lt 2 ] || break
    sleep 0.1
  done
  start=$SECONDS
  if [ "$2" = group ]; then
    kill -s "$1" -- "-$interrupt_run" || true
  else
    kill -s "$1" "$interrupt_run" || true
  fi
  status=0
  wait "$interrupt_run" || status=$?
  vms_at_exit=$(leftovers qemu-system-x86_64)
  interrupt_run=
  elapsed=$((SECONDS - start))
  for _ in {1..20}; do
    [ -n "$(leftovers)" ] || break
    sleep 0.1
  done
}

for jobs in 0 x; do
  status=0
  msg=$(VM_JOBS=$jobs VM_OUT=$out VM_RECIPES=$recipes ZIG=false test/vm/run.sh fake a 2>&1) || status=$?
  t_eq 1 "$status" "run.sh with VM_JOBS=$jobs exits 1"
  t_eq "[run.sh] VM_JOBS must be a positive integer, not '$jobs'" "$msg" "run.sh refuses VM_JOBS=$jobs"
done

VM_JOBS=2 run_fake a b broken c
t_eq 1 "$status" "a run with a failing scenario exits 1"
t_eq 2 "$(most_vms_at_once)" "VM_JOBS=2 runs two VMs at once, no more"
t_eq "[run.sh] 4 scenarios, 2 at a time" "$(head -n 1 <<<"$output")" "the run starts naming the scenarios and VM_JOBS"
t_eq "[run.sh] 1 of 4 failed: broken" "$(tail -n 1 <<<"$output")" "the summary names the failed scenario"
for name in a b c; do
  t_ok "scenario $name passes next to a failing one" grep -qxF "[run.sh] PASS $name" <<<"$output"
done
kept=$(run_dirs)
t_eq 1 "$(grep -c . <<<"$kept")" "only the failed run is kept"
t_ok "the failure names the kept run" grep -qxF "[run.sh] FAIL broken (kept $kept)" <<<"$output"
t_ok "the kept run holds the scenario's output" grep -qxF "the fake scenario failed" "$kept/output.log"
t_ok "the failure shows the tail of output.log" grep -qxF "the fake scenario failed" <<<"$output"

run_fake a b
t_eq 0 "$status" "a run without failures exits 0"
t_ok "by default, one VM or more run at once, and no more than there are scenarios" \
  grep -qxE '\[run.sh\] 2 scenarios, [12] at a time' <<<"$(head -n 1 <<<"$output")"
t_eq "[run.sh] 2 passed" "$(tail -n 1 <<<"$output")" "the summary counts the passed scenarios"
t_eq "" "$(run_dirs)" "passed runs leave nothing behind"

VM_JOBS=8 run_fake a
t_eq "[run.sh] 1 scenario, 1 at a time" "$(head -n 1 <<<"$output")" "VM_JOBS above the number of scenarios is cut down"

VM_JOBS=3 PATH=$tmp/holding-tail:$PATH run_fake broken killed a
t_eq 1 "$status" "a run whose job was killed exits 1"
t_ok "the job killed with SIGKILL is reported as failed" grep -qE '^\[run.sh\] FAIL killed \(kept ' <<<"$output"
t_ok "the other jobs are reported next to the killed one" grep -qxF "[run.sh] PASS a" <<<"$output"
t_eq "[run.sh] 2 of 3 failed: broken, killed" "$(tail -n 1 <<<"$output")" "the summary counts the killed job"
t_eq "" "$(leftovers)" "the killed job's VM does not outlive run.sh"

FAKE_PORTS_TAKEN=1 run_fake a
t_eq 0 "$status" "a scenario passes when its first port is taken, on another"

FAKE_PORTS_TAKEN=5 run_fake a
t_eq 1 "$status" "a scenario fails when QEMU never starts"
t_eq 3 "$(qemu_starts)" "QEMU is started three times at most"
t_eq 3 "$(grep -c "Could not set up host forwarding rule" "$(run_dirs)/output.log")" \
  "output.log keeps QEMU's messages"

interrupt_fake INT group
t_eq 130 "$status" "run.sh exits 130 on SIGINT"
t_ok "run.sh stops at once on SIGINT" test "$elapsed" -le 5
t_eq "" "$vms_at_exit" "every VM is gone when run.sh exits on SIGINT"
t_eq 2 "$(find "$FAKE_VM_STATE/terminated" -type f | wc -l)" "the VMs end on SIGTERM, not SIGKILL"
t_eq "" "$(leftovers)" "no VM, scenario or subshell outlives run.sh on SIGINT"
t_eq 2 "$(run_dirs | grep -c .)" "the runs stopped by SIGINT are kept, each in a directory of its own"

interrupt_fake TERM process
t_eq 143 "$status" "run.sh exits 143 on SIGTERM"
t_ok "run.sh stops at once on SIGTERM" test "$elapsed" -le 5
t_eq "" "$vms_at_exit" "every VM is gone when run.sh exits on SIGTERM"
t_eq "" "$(leftovers)" "no VM, scenario or subshell outlives run.sh on SIGTERM"
t_done
