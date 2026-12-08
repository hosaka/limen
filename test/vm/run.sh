#!/bin/bash
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=test/vm/lib.sh
. "$repo/test/vm/lib.sh"

die() {
  echo "run.sh: $*" >&2
  exit 1
}

image=${1:?usage: run.sh <image> [<scenario>...]}
shift
# QEMU changes to / when it daemonizes, so every path it is given must be absolute.
VM_OUT=$(realpath -m "${VM_OUT:-$repo/out/vm}")
cd "$repo"

IMAGE_DIR=$(vm_image_dir "$image")
if ! vm_image_ready "$IMAGE_DIR"; then
  die "no $image image for recipe ${IMAGE_DIR##*-}, run test/vm/$image/build.sh or test/vm/fetch.sh $image"
fi
if [ ! -r "$IMAGE_DIR/id_ed25519" ]; then
  die "cannot read the image's ssh key $IMAGE_DIR/id_ed25519; an image built as root without doas or sudo belongs to root, chown -R it to your user"
fi

scenarios=("$@")
if [ "${#scenarios[@]}" -eq 0 ]; then
  for path in "test/vm/$image/scenarios"/*.sh; do
    [ -e "$path" ] || continue
    name=${path##*/}
    scenarios+=("${name%.sh}")
  done
  [ "${#scenarios[@]}" -gt 0 ] || die "no scenarios in test/vm/$image/scenarios"
fi
for scenario in "${scenarios[@]}"; do
  [ -f "test/vm/$image/scenarios/$scenario.sh" ] || die "no scenario test/vm/$image/scenarios/$scenario.sh"
done

"${ZIG:-zig}" build -Doptimize=ReleaseSafe

RUN_DIR=
kill_qemu() {
  local pid
  if [ -n "$RUN_DIR" ] && pid=$(vm_qemu_pid); then
    kill "$pid" 2>/dev/null || true
  fi
}
trap kill_qemu EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

boot_guest() {
  vm_start || return
  vm_wait_ssh || return
  vm_copy_in zig-out/bin/limen /usr/local/bin/limen || return
  vm_ok "chmod 755 /usr/local/bin/limen" || return
  vm_copy_in dist /root/limen-dist
}

print_tail() {
  echo "== $1 (last 40 lines)"
  # The firmware and Limine draw on the serial line with terminal control sequences, which must not reach the
  # terminal.
  tail -n 40 "$RUN_DIR/$1" 2>/dev/null | LC_ALL=C tr -cd '[:print:]\t\n' || true
}

failed=0
for scenario in "${scenarios[@]}"; do
  RUN_DIR=$VM_OUT/runs/$image-$scenario-$(date -u +%Y%m%dT%H%M%SZ)-$$
  mkdir -p "$RUN_DIR"
  status=0
  boot_guest >"$RUN_DIR/output.log" 2>&1 || status=$?
  if [ "$status" -eq 0 ]; then
    # A subshell whose status is tested runs with set -e ignored, even if it sets -e itself.
    set +e
    (
      set -euo pipefail
      # shellcheck source=test/vm/lib.sh
      . test/vm/lib.sh
      # shellcheck source=/dev/null
      . "test/vm/$image/lib.sh"
      # shellcheck source=/dev/null
      . "test/vm/$image/scenarios/$scenario.sh"
    ) </dev/null >>"$RUN_DIR/output.log" 2>&1
    status=$?
    set -e
  fi
  vm_stop >>"$RUN_DIR/output.log" 2>&1
  if [ "$status" -eq 0 ]; then
    echo "PASS $scenario"
    rm -rf "$RUN_DIR"
  else
    failed=1
    echo "FAIL $scenario (kept $RUN_DIR)"
    print_tail output.log
    print_tail serial.log
  fi
  RUN_DIR=
done

[ "$failed" -eq 0 ] || exit 1
