#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
O=$(void_repo_version linux6.12)
marker=/root/rollback-marker

void_install_snapshot_support
vm_ok "echo before >$marker"
N=$(vm_ok "snapper -c root create -p -d rollback")
entry=$(snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry"
record=$(vm_ok "cat /boot/limen/records/$N")
assert_contains $'\n'"$record"$'\n' $'\n'"kernel $V"$'\n' "records/$N"
vm_ok "echo after >$marker"
old_root_id=$(vm_ok "btrfs inspect-internal rootid /")

void_replace_kernel "$V" "$O"

before=$(vm_ok "sha256sum /boot/EFI/limine/limine.conf && ls -l /boot")
vm_run "limen restore-kernels $N"
assert_eq 1 "$VM_STATUS" "the status of limen restore-kernels $N in a normal boot"
assert_eq "limen: restore-kernels runs in a snapshot boot, to roll back from this boot run 'limen rollback $N', nothing was changed" \
  "$VM_STDERR" "the errors of limen restore-kernels $N in a normal boot"
after=$(vm_ok "sha256sum /boot/EFI/limine/limine.conf && ls -l /boot")
assert_eq "$before" "$after" "limine.conf and /boot after limen restore-kernels $N in a normal boot"

entry=$(snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry after removing linux6.18"
void_set_default_entry "${entry%%$'\n'*}"
vm_reboot || fail "the entry of snapshot $N did not boot, the console ends with:"$'\n'"$(console_tail)"
void_assert_snapshot_root "$N"

planned=$(vm_ok "limen --dry-run restore-kernels $N")
assert_contains $'\n'"$planned"$'\n' \
  $'\n'"limen: would restore /boot/vmlinuz-$V and /boot/initramfs-$V.img from snapshot $N"$'\n' \
  "the output of limen --dry-run restore-kernels $N"

# The procedure of appendix 17.5: the snapshot becomes the new @, and the old root stays aside as @.old.
device=$(vm_ok "findmnt -n -v -o SOURCE /.snapshots")
vm_ok "mount -o subvolid=5 $device /mnt"
vm_ok "mv /mnt/@ /mnt/@.old && btrfs subvolume snapshot /mnt/@snapshots/$N/snapshot /mnt/@"
restored=$(vm_ok "limen restore-kernels $N")
assert_contains $'\n'"$restored"$'\n' \
  $'\n'"limen: restored /boot/vmlinuz-$V and /boot/initramfs-$V.img from snapshot $N"$'\n' \
  "the output of limen restore-kernels $N"
assert_contains $'\n'"$restored"$'\n' $'\n'"limen: kernel $V is the default, no other kernels"$'\n' \
  "the output of limen restore-kernels $N"
vm_ok "umount /mnt"

void_clear_default_entry
vm_reboot || fail "the restored root did not boot, the console ends with:"$'\n'"$(console_tail)"
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted after the rollback"
mounts=$(vm_ok "cat /proc/self/mountinfo")
assert_eq /@ "$(mount_field "$mounts" / 4)" "the btrfs subvolume of / after the rollback"
new_root_id=$(vm_ok "btrfs inspect-internal rootid /")
[ "$new_root_id" != "$old_root_id" ] || fail "/ after the rollback is still subvolume $old_root_id, the old root"
vm_ok "cat $marker"
assert_eq before "$VM_STDOUT" "$marker after the rollback"
vm_run "limen sync"
assert_eq 0 "$VM_STATUS" "the status of limen sync after the rollback"
[[ ${VM_STDOUT##*$'\n'} == *unchanged ]] || fail "limen sync after the rollback changed something:"$'\n'"$VM_STDOUT"
# No package of the restored root owns the files of kernel O, so they stay on the ESP until they are deleted by hand.
assert_contains $'\n'"$VM_STDERR"$'\n' $'\n'"limen: warning: skipped /boot/vmlinuz-$O: no modules for $O"$'\n' \
  "the errors of limen sync after the rollback"
list=$(vm_ok "limen list")
assert_eq "booted   normal (kernel $V)" "${list%%$'\n'*}" "the first line of limen list after the rollback"
vm_ok "rm /boot/vmlinuz-$O /boot/initramfs-$O.img"
vm_run "limen sync"
assert_eq 0 "$VM_STATUS" "the status of limen sync after deleting the files of kernel $O"
assert_eq "" "$VM_STDERR" "the errors of limen sync after deleting the files of kernel $O"

vm_ok "xbps-reconfigure -f linux6.18"
vm_reboot || fail "the system did not boot with the regenerated initramfs, the console ends with:"$'\n'"$(console_tail)"
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted with the regenerated initramfs"
mounts=$(vm_ok "cat /proc/self/mountinfo")
assert_eq /@ "$(mount_field "$mounts" / 4)" "the btrfs subvolume of / with the regenerated initramfs"
