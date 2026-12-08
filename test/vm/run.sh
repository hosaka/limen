#!/bin/bash
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=test/vm/lib.sh
. "$repo/test/vm/lib.sh"

if ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] < 501)); then
  error "run.sh needs bash 5.1 or later"
fi

image=${1:?usage: run.sh <image> [<scenario>...]}
shift
# QEMU changes to / when it daemonizes, so every path it is given must be absolute.
VM_OUT=$(realpath -m "${VM_OUT:-$repo/out/vm}")
cd "$repo"
recipes=${VM_RECIPES:-test/vm}

IMAGE_DIR=$(vm_image_dir "$image")
if ! vm_image_ready "$IMAGE_DIR"; then
  error "no $image image for recipe ${IMAGE_DIR##*-}, run test/vm/$image/build.sh or test/vm/fetch.sh $image"
fi
if [ ! -r "$IMAGE_DIR/id_ed25519" ]; then
  error "cannot read the image's ssh key $IMAGE_DIR/id_ed25519; an image built as root without doas or sudo belongs to root, chown -R it to your user"
fi

scenarios=("$@")
if [ "${#scenarios[@]}" -eq 0 ]; then
  for path in "$recipes/$image/scenarios"/*.sh; do
    [ -e "$path" ] || continue
    name=${path##*/}
    scenarios+=("${name%.sh}")
  done
  [ "${#scenarios[@]}" -gt 0 ] || error "no scenarios in $recipes/$image/scenarios"
fi
for scenario in "${scenarios[@]}"; do
  [ -f "$recipes/$image/scenarios/$scenario.sh" ] || error "no scenario $recipes/$image/scenarios/$scenario.sh"
done

if [ -n "${VM_JOBS:-}" ]; then
  [[ $VM_JOBS =~ ^[1-9][0-9]*$ ]] || error "VM_JOBS must be a positive integer, not '$VM_JOBS'"
  vm_jobs=$VM_JOBS
else
  vm_jobs=$(nproc)
  available=$(awk '$1 == "MemAvailable:" { print $2 }' /proc/meminfo)
  # Each VM takes one vCPU and 2 GiB, plus memory for QEMU itself: 2.5 GiB is 2621440 KiB, the unit of /proc/meminfo.
  if ((${available:-0} / 2621440 < vm_jobs)); then
    vm_jobs=$((${available:-0} / 2621440))
  fi
  if ((vm_jobs < 1)); then
    vm_jobs=1
  fi
fi
if ((vm_jobs > ${#scenarios[@]})); then
  vm_jobs=${#scenarios[@]}
fi

"${ZIG:-zig}" build -Doptimize=ReleaseSafe

boot_guest() {
  vm_start || return
  vm_wait_ssh || return
  vm_copy_in zig-out/bin/limen /usr/local/bin/limen || return
  vm_ok "chmod 755 /usr/local/bin/limen" || return
  vm_copy_in dist /root/limen-dist
}

# run_scenario <scenario>: a job, from the boot to the power-off of its VM.
run_scenario() {
  local scenario=$1 status=0
  boot_guest || status=$?
  if [ "$status" -eq 0 ]; then
    # A subshell whose status is tested runs with set -e ignored, even if it sets -e itself.
    set +e
    (
      set -euo pipefail
      # shellcheck source=test/vm/lib.sh
      . test/vm/lib.sh
      # shellcheck source=/dev/null
      . "$recipes/$image/lib.sh"
      # shellcheck source=/dev/null
      . "$recipes/$image/scenarios/$scenario.sh"
    )
    status=$?
    set -e
  fi
  vm_stop
  return "$status"
}

print_tail() {
  header "$1 (last 40 lines)"
  # The firmware and Limine draw on the serial line with terminal control sequences, which must not reach the
  # terminal.
  tail -n 40 "$RUN_DIR/$1" 2>/dev/null | LC_ALL=C tr -cd '[:print:]\t\n' >&2 || true
}

declare -A job_scenario=() job_run_dir=() starts=()
# Recorded before each job starts, for stop_jobs.
run_dirs=()
failed=()

start_job() {
  starts[$1]=$((${starts[$1]:-0} + 1))
  RUN_DIR=$VM_OUT/runs/$image-$1-$(date -u +%Y%m%dT%H%M%SZ)-$$
  # A scenario named twice can start twice within the same second, and both runs would get one directory.
  if [ "${starts[$1]}" -gt 1 ]; then
    RUN_DIR+=-${starts[$1]}
  fi
  mkdir -p "$RUN_DIR"
  run_dirs+=("$RUN_DIR")
  # Job control gives the job a process group of its own, which stop_jobs signals to reach every command the job
  # runs.
  set -m
  run_scenario "$1" </dev/null >"$RUN_DIR/output.log" 2>&1 &
  set +m
  job_scenario[$!]=$1
  job_run_dir[$!]=$RUN_DIR
}

# finish_job <pid> <status>
finish_job() {
  local scenario=${job_scenario[$1]}
  RUN_DIR=${job_run_dir[$1]}
  unset "job_scenario[$1]" "job_run_dir[$1]"
  if [ "$2" -eq 0 ]; then
    success "PASS $scenario"
    rm -rf "$RUN_DIR"
  else
    failed+=("$scenario")
    fail "FAIL $scenario (kept $RUN_DIR)" || true
    print_tail output.log
    print_tail serial.log
  fi
}

# Bash may drop a job killed by a signal from its list once it has reported the death itself, and wait -n then
# has no job to return: every job still recorded is such a job, whose status wait <pid> may still know.
finish_lost_jobs() {
  local pid status
  for pid in "${!job_run_dir[@]}"; do
    status=0
    wait "$pid" 2>/dev/null || status=$?
    finish_job "$pid" "$status"
  done
}

# The QEMUs still running in this run's directories.
qemu_pids() {
  local RUN_DIR
  for RUN_DIR in "${run_dirs[@]}"; do
    vm_qemu_pid || true
  done
}

# The jobs cannot stop themselves: a Ctrl-C does not reach their process groups, a shell runs no trap while it
# waits for a command, and QEMU runs in a session of its own.
stop_jobs() {
  local pid
  # A second Ctrl-C must not cut this short and leave a VM running.
  trap '' INT TERM HUP
  for pid in $(qemu_pids); do
    kill "$pid" 2>/dev/null || true
  done
  # The shell's list of running jobs also holds one that a signal kept start_job from recording.
  for pid in $(jobs -p); do
    kill -TERM -- "-$pid" 2>/dev/null || true
  done
  wait
  # A job stopped while it started QEMU leaves a VM whose pid file the first pass did not find.
  for pid in $(qemu_pids); do
    kill "$pid" 2>/dev/null || true
  done
  # QEMU takes a moment to exit, and none may outlive run.sh.
  for _ in {1..50}; do
    [ -n "$(qemu_pids)" ] || return 0
    sleep 0.1
  done
  for pid in $(qemu_pids); do
    kill -KILL "$pid" 2>/dev/null || true
  done
}
trap stop_jobs EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "${#scenarios[@]}" -eq 1 ]; then
  header "1 scenario, 1 at a time"
else
  header "${#scenarios[@]} scenarios, $vm_jobs at a time"
fi
next=0
while [ "$next" -lt "${#scenarios[@]}" ] || [ "${#job_run_dir[@]}" -gt 0 ]; do
  if [ "$next" -lt "${#scenarios[@]}" ] && [ "${#job_run_dir[@]}" -lt "$vm_jobs" ]; then
    start_job "${scenarios[next]}"
    next=$((next + 1))
  else
    status=0
    wait -n -p pid || status=$?
    if [ -n "${pid-}" ]; then
      finish_job "$pid" "$status"
    else
      finish_lost_jobs
    fi
  fi
done

if [ "${#failed[@]}" -eq 0 ]; then
  success "${#scenarios[@]} passed"
else
  failed_names=$(printf ', %s' "${failed[@]}")
  error "${#failed[@]} of ${#scenarios[@]} failed: ${failed_names#, }"
fi
