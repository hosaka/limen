#!/bin/bash
set -euo pipefail

cachyos_readme_setup
N=$(arch_create_snapshot readme-rollback)

vm_run "limen rollback --yes $N"
assert_eq 0 "$VM_STATUS" "the status of limen rollback $N: $VM_STDERR"
assert_eq "" "$VM_STDERR" "the errors of limen rollback $N"

vm_reboot || fail "the rolled-back root did not boot, the console ends with:"$'\n'"$(console_tail)"
expected_marker=$(vm_ok "cat /.snapshots/$N/snapshot${arch_snapshot_marker:?}")
marker=$(vm_ok "cat $arch_snapshot_marker")
assert_eq "$expected_marker" "$marker" "$arch_snapshot_marker after the rollback"
arch_assert_no_nested_subvolumes "after the rollback's boot"

finished=$(vm_ok "limen rollback --finish --yes")
assert_contains "$finished" "limen: deleted the old root /@.old" "the output of limen rollback --finish"
arch_assert_old_root_gone "after limen rollback --finish"
