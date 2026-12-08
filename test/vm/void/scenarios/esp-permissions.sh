#!/bin/bash
set -euo pipefail

void_setup

vm_ok "umount /boot && mount -t vfat -o dmask=077,fmask=177 /dev/vda1 /boot"

vm_run --as tester "limen sync --dry-run"
assert_eq 1 "$VM_STATUS" "the status of sync --dry-run as tester on a root-only ESP"
prefix="limen: could not read /boot"
suffix=": permission denied, nothing was changed"
assert_eq "$prefix" "${VM_STDERR:0:${#prefix}}" "the start of the errors of sync --dry-run as tester"
assert_eq "$suffix" "${VM_STDERR: -${#suffix}}" "the end of the errors of sync --dry-run as tester"

vm_ok "limen sync --dry-run"
