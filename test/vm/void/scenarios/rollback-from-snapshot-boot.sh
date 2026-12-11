#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
O=$(void_repo_version linux6.12)
marker=/root/rollback-marker
conf=/boot/EFI/limine/limine.conf

# assert_finished <what> <deleted version>: limen rollback --finish deletes the version's kernel files and /@.broken.
assert_finished() {
  local finished path
  finished=$(vm_ok "limen rollback --finish") || return
  assert_eq "limen: deleted /boot/vmlinuz-$2 and /boot/initramfs-$2.img (no modules for $2)
limen: deleted the old root /@.broken" "$(sed -n 1,2p <<<"$finished")" "the first lines of limen rollback --finish $1" || return
  for path in "/boot/vmlinuz-$2" "/boot/initramfs-$2.img"; do
    vm_run "test -e $path" || return
    assert_eq 1 "$VM_STATUS" "the status of 'test -e $path' after limen rollback --finish $1" || return
  done
  vm_ok "mount -o subvolid=5 $device /mnt" || return
  vm_run "test -e /mnt/@.broken" || return
  assert_eq 1 "$VM_STATUS" "the status of 'test -e /mnt/@.broken' after limen rollback --finish $1" || return
  vm_ok "umount /mnt"
}

# assert_sync_unchanged <when>
assert_sync_unchanged() {
  vm_run "limen sync" || return
  assert_eq 0 "$VM_STATUS" "the status of limen sync $1: $VM_STDERR" || return
  [[ ${VM_STDOUT##*$'\n'} == *unchanged ]] || fail "limen sync $1 changed something:"$'\n'"$VM_STDOUT"
}

boot_snapshot_entry() {
  local entry
  entry=$(void_snapshot_entry "$N") || return
  [ -n "$entry" ] || fail "snapshot $N has no entry" || return
  void_set_default_entry "${entry%%$'\n'*}" || return
  vm_reboot || fail "the entry of snapshot $N did not boot, the console ends with:"$'\n'"$(console_tail)" || return
  void_assert_snapshot_root "$N"
}

void_install_snapshot_support
vm_ok "echo before >$marker"
N=$(vm_ok "snapper -c root create -p -d rollback")
vm_ok "echo after >$marker"
old_root_id=$(vm_ok "btrfs inspect-internal rootid /")
device=$(vm_ok "findmnt -n -v -o SOURCE /.snapshots")

void_replace_kernel "$V" "$O"

vm_ok "limen rollback $N"
undone=$(vm_ok "limen rollback --undo")
assert_eq "limen: exchanged /@ and /@.broken, /@ is the root from before the rollback
limen: kernel $O is the default, no older kernels
limen: $conf updated, previous version in limine.conf.old
limen: regenerate the initramfs of kernel $O, then run 'limen rollback --finish' to delete /@.broken" \
  "$undone" "the output of limen rollback --undo before the reboot"
mounts=$(vm_ok "cat /proc/self/mountinfo")
assert_eq /@ "$(mount_field "$mounts" / 4)" "the btrfs subvolume of / after limen rollback --undo before the reboot"
assert_sync_unchanged "after limen rollback --undo before the reboot"
assert_finished "after limen rollback --undo before the reboot" "$V"

boot_snapshot_entry
rolled_back=$(vm_ok "limen rollback")
assert_eq "limen: snapshot $N is the root now, the old root is /@.broken
limen: restored /boot/vmlinuz-$V and /boot/initramfs-$V.img from snapshot $N
limen: kernel $V is the default, no older kernels
limen: $conf updated, previous version in limine.conf.old
limen: reboot into the first entry now
limen: once the system works, regenerate the initramfs of kernel $V and run 'limen rollback --finish'" \
  "$rolled_back" "the output of limen rollback in a boot of snapshot $N"
void_clear_default_entry
vm_reboot || fail "the rolled-back root did not boot, the console ends with:"$'\n'"$(console_tail)"
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted after the rollback"
mounts=$(vm_ok "cat /proc/self/mountinfo")
assert_eq /@ "$(mount_field "$mounts" / 4)" "the btrfs subvolume of / after the rollback"
new_root_id=$(vm_ok "btrfs inspect-internal rootid /")
[ "$new_root_id" != "$old_root_id" ] || fail "/ after the rollback is still subvolume $old_root_id, the old root"
vm_ok "cat $marker"
assert_eq before "$VM_STDOUT" "$marker after the rollback"
assert_sync_unchanged "after the rollback"

boot_snapshot_entry
undone=$(vm_ok "limen rollback --undo")
assert_eq "limen: exchanged /@ and /@.broken, /@ is the root from before the rollback
limen: kernel $O is the default, no older kernels
limen: $conf updated, previous version in limine.conf.old
limen: reboot into the first entry, regenerate the initramfs of kernel $O, then run 'limen rollback --finish' to delete /@.broken" \
  "$undone" "the output of limen rollback --undo in a boot of snapshot $N"
void_clear_default_entry
vm_reboot || fail "the old root did not boot after limen rollback --undo, the console ends with:"$'\n'"$(console_tail)"
vm_ok "uname -r"
assert_eq "$O" "$VM_STDOUT" "the kernel booted after limen rollback --undo"
root_id=$(vm_ok "btrfs inspect-internal rootid /")
assert_eq "$old_root_id" "$root_id" "the subvolume id of / after limen rollback --undo"
vm_ok "cat $marker"
assert_eq after "$VM_STDOUT" "$marker after limen rollback --undo"
assert_finished "after limen rollback --undo" "$V"
assert_sync_unchanged "after limen rollback --finish"
[[ $VM_STDERR != *skipped* ]] || fail "limen sync after limen rollback --finish skipped a kernel:"$'\n'"$VM_STDERR"
