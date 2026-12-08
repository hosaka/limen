#!/bin/bash
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=test/vm/lib.sh
. "$repo/test/vm/lib.sh"

image=${1:?usage: shell.sh <image>}
# QEMU changes to / when it daemonizes, so every path it is given must be absolute.
VM_OUT=$(realpath -m "${VM_OUT:-$repo/out/vm}")

IMAGE_DIR=$(vm_image_dir "$image")
if ! vm_image_ready "$IMAGE_DIR"; then
  echo "shell.sh: no $image image for recipe ${IMAGE_DIR##*-}, run test/vm/$image/build.sh or test/vm/fetch.sh $image" >&2
  exit 1
fi

RUN_DIR=$VM_OUT/runs/$image-shell-$(date -u +%Y%m%dT%H%M%SZ)-$$
mkdir -p "$RUN_DIR"
clean_up() {
  local pid
  if pid=$(vm_qemu_pid); then
    kill "$pid" 2>/dev/null || true
  fi
  rm -rf "$RUN_DIR"
}
trap clean_up EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

VM_DISPLAY=${QEMU_DISPLAY:-gtk} vm_start
vm_ssh_options
printf '%q ' ssh "${VM_SSH_OPTIONS[@]}" -p "$(vm_port)"
echo root@127.0.0.1
while vm_qemu_pid >/dev/null; do
  sleep 1
done
