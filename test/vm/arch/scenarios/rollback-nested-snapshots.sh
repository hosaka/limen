#!/bin/bash
set -euo pipefail

conf=/boot/EFI/limine/limine.conf
store=/boot/limen/store
nested_refusal="limen: rollback needs the snapshots in a subvolume of their own, outside /@, see limen's docs/rollback.md, nothing was changed"
inactive_refusal="limen: snapshot support is not active (/.snapshots is not a btrfs subvolume), nothing was changed"

# snapshots_block: limine.conf's snapshots block.
snapshots_block() {
  vm_ok "sed -n '/^# BEGIN limen snapshots\$/,/^# END limen snapshots\$/p' $conf"
}

# store_listing: every path in the store, with its size.
store_listing() {
  vm_ok "find $store -printf '%p %s\\n' | sort"
}

arch_replace_nested_subvolumes
arch_nest_snapshots
arch_install_snapshot_support
N=$(arch_create_snapshot before-move)
entry=$(snapshot_entry "$N")
[[ $entry == *"subvol=/@/.snapshots/$N/snapshot"* ]] || fail "snapshot $N has no entry with its nested subvolume: $entry"

vm_run "limen rollback --dry-run $N"
assert_eq 1 "$VM_STATUS" "the status of limen rollback --dry-run $N: $VM_STDOUT"
assert_eq "$nested_refusal" "$VM_STDERR" "the errors of limen rollback --dry-run $N"

arch_move_snapshots_out --stop-before-mount
block_before=$(snapshots_block)
store_before=$(store_listing)
vm_run "limen sync"
assert_eq 0 "$VM_STATUS" "the status of limen sync without /.snapshots mounted: $VM_STDERR"
assert_eq "$block_before" "$(snapshots_block)" "the snapshots block after limen sync without /.snapshots mounted"
assert_eq "$store_before" "$(store_listing)" "the store after limen sync without /.snapshots mounted"
vm_run "limen capture $N"
assert_eq 1 "$VM_STATUS" "the status of limen capture $N without /.snapshots mounted: $VM_STDOUT"
assert_eq "$inactive_refusal" "$VM_STDERR" "the errors of limen capture $N without /.snapshots mounted"

vm_ok "mount /.snapshots && umount /mnt"
vm_ok "limen sync"
entry=$(snapshot_entry "$N")
[[ $entry == *"subvol=/@snapshots/$N/snapshot"* ]] || fail "snapshot $N has no entry with the moved subvolume: $entry"

M=$(arch_create_snapshot after-move)
vm_run "limen rollback --yes $M"
assert_eq 0 "$VM_STATUS" "the status of limen rollback $M: $VM_STDERR"
assert_eq "" "$VM_STDERR" "the errors of limen rollback $M"

vm_reboot || fail "the rolled-back root did not boot, the console ends with:"$'\n'"$(console_tail)"
expected_marker=$(vm_ok "cat /.snapshots/$M/snapshot${arch_snapshot_marker:?}")
marker=$(vm_ok "cat $arch_snapshot_marker")
assert_eq "$expected_marker" "$marker" "$arch_snapshot_marker after the rollback"
vm_ok "findmnt -n -o FSROOT /.snapshots"
assert_eq "/@snapshots" "$VM_STDOUT" "the subvolume mounted at /.snapshots after the rollback"
arch_assert_no_nested_subvolumes "after the rollback's boot"

vm_ok "limen rollback --finish --yes"
arch_assert_old_root_gone "after limen rollback --finish"
