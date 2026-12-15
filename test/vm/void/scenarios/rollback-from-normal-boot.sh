#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
O=$(void_repo_version linux6.12)
marker=/root/rollback-marker
conf=/boot/EFI/limine/limine.conf

# limine.conf, the ESP root and the subvolumes, compared around a run that changes nothing. Every write to a
# subvolume moves its generation, the limen log's line included, so the listing leaves the generation out.
esp_and_subvolumes() {
  vm_ok "sha256sum $conf && ls -l /boot && btrfs subvolume list / | sed -E 's/ gen [0-9]+ / /'"
}

void_install_snapshot_support
vm_ok "btrfs subvolume create /var/lib/machines"
vm_ok "echo before >$marker"
N=$(vm_ok "snapper -c root create -p -d rollback")
vm_ok "echo after >$marker"
old_root_id=$(vm_ok "btrfs inspect-internal rootid /")
device=$(vm_ok "findmnt -n -v -o SOURCE /.snapshots")

# With a subvolume of /@ at /.snapshots instead of the @snapshots mount, a snapshot of / in it is the nested layout.
vm_ok "umount /.snapshots && rmdir /.snapshots && btrfs subvolume create /.snapshots"
vm_ok "mkdir /.snapshots/$N && btrfs subvolume snapshot -r / /.snapshots/$N/snapshot"
before=$(esp_and_subvolumes)
vm_run "limen rollback $N"
assert_eq 1 "$VM_STATUS" "the status of limen rollback $N with the nested layout"
assert_eq "limen: rollback needs the snapshots in a subvolume of their own, outside /@, see limen's docs/rollback.md, nothing was changed" \
  "$VM_STDERR" "the errors of limen rollback $N with the nested layout"
after=$(esp_and_subvolumes)
assert_eq "$before" "$after" "limine.conf, /boot and the subvolumes after limen rollback $N with the nested layout"
vm_ok "btrfs subvolume delete /.snapshots/$N/snapshot && btrfs subvolume delete /.snapshots && mkdir /.snapshots && mount /.snapshots"

void_replace_kernel "$V" "$O"

before=$(esp_and_subvolumes)
vm_run "limen rollback --dry-run $N"
assert_eq 0 "$VM_STATUS" "the status of limen rollback --dry-run $N: $VM_STDERR"
assert_contains $'\n'"$VM_STDOUT"$'\n' \
  $'\n'"limen: would replace /@ with a writable copy of /@snapshots/$N/snapshot and keep the old root as /@.old"$'\n' \
  "the output of limen rollback --dry-run $N"
assert_contains $'\n'"$VM_STDOUT"$'\n' \
  $'\n'"limen: would restore /boot/vmlinuz-$V and /boot/initramfs-$V.img from snapshot $N"$'\n' \
  "the output of limen rollback --dry-run $N"
assert_contains $'\n'"$VM_STDERR"$'\n' \
  $'\n'"limen: warning: /@/var/lib/machines is a subvolume, which snapshot $N does not contain, it stays in /@.old"$'\n' \
  "the errors of limen rollback --dry-run $N"
after=$(esp_and_subvolumes)
assert_eq "$before" "$after" "limine.conf, /boot and the subvolumes after limen rollback --dry-run $N"

# A directory in place of limine.conf.old fails the run after the exchange, when it writes limine.conf.
conf_before=$(vm_ok "sha256sum $conf")
vm_ok "mv $conf.old $conf.old.aside && mkdir $conf.old"
vm_run "limen rollback --yes $N"
assert_eq 1 "$VM_STATUS" "the status of limen rollback $N with limine.conf.old a directory"
assert_eq "limen: could not write $conf.old: is a directory, restored /boot/vmlinuz-$V and /boot/initramfs-$V.img already, $conf is unchanged and /@ is the old root again" \
  "${VM_STDERR##*$'\n'}" "the last error of limen rollback $N with limine.conf.old a directory"
conf_after=$(vm_ok "sha256sum $conf")
assert_eq "$conf_before" "$conf_after" "limine.conf after the failed rollback"
mounts=$(vm_ok "cat /proc/self/mountinfo")
assert_eq /@ "$(mount_field "$mounts" / 4)" "the btrfs subvolume of / after the failed rollback"
vm_ok "mount -o subvolid=5 $device /mnt"
vm_run "test -e /mnt/@.old"
assert_eq 1 "$VM_STATUS" "the status of 'test -e /mnt/@.old' after the failed rollback"
top_root_id=$(vm_ok "btrfs inspect-internal rootid /mnt/@")
assert_eq "$old_root_id" "$top_root_id" "the subvolume id of /@ after the failed rollback"
vm_ok "umount /mnt"
vm_ok "rmdir $conf.old && mv $conf.old.aside $conf.old && rm /boot/vmlinuz-$V /boot/initramfs-$V.img"
vm_run "limen sync"
assert_eq 0 "$VM_STATUS" "the status of limen sync after the failed rollback: $VM_STDERR"
[[ ${VM_STDOUT##*$'\n'} == *unchanged ]] || fail "limen sync after the failed rollback changed something:"$'\n'"$VM_STDOUT"

# ssh gives limen no terminal on stdin, so it cannot ask.
before=$(esp_and_subvolumes)
vm_run "limen rollback $N"
assert_eq 2 "$VM_STATUS" "the status of limen rollback $N without a terminal"
assert_eq "limen: stdin is not a terminal, add --yes to roll back without asking, nothing was changed" \
  "${VM_STDERR##*$'\n'}" "the last error of limen rollback $N without a terminal"
after=$(esp_and_subvolumes)
assert_eq "$before" "$after" "limine.conf, /boot and the subvolumes after limen rollback $N without a terminal"

rolled_back=$(vm_ok "limen rollback --yes $N")
assert_eq "limen: snapshot $N is the root now, the old root is /@.old
limen: restored /boot/vmlinuz-$V and /boot/initramfs-$V.img from snapshot $N
limen: kernel $V is the default, no other kernels
limen: $conf updated, previous version in limine.conf.old
limen: reboot into the Void Linux entry now, changes made before the reboot stay in /@.old
limen: once you have checked the rolled-back system, run 'limen rollback --finish' to delete /@.old, or 'limen rollback --undo' to put it back" \
  "$rolled_back" "the output of limen rollback $N"
mounts=$(vm_ok "cat /proc/self/mountinfo")
assert_eq /@.old "$(mount_field "$mounts" / 4)" "the btrfs subvolume of / after limen rollback $N"
log=$(void_last_log_line)
[[ $log == "rollback: rolled back to $N, the old root is /@.old"* ]] ||
  fail "the log line of limen rollback $N: '$log'"
conf_rolled_back=$(vm_ok "sha256sum $conf")

replaced="the running root is /@.old now, reboot first, the ESP was not changed"
vm_run "limen sync"
assert_eq 1 "$VM_STATUS" "the status of limen sync before the reboot"
assert_eq "limen: $replaced" "$VM_STDERR" "the errors of limen sync before the reboot"
vm_run "limen kernel-hook"
assert_eq 0 "$VM_STATUS" "the status of limen kernel-hook before the reboot"
assert_eq "limen: warning: $replaced" "$VM_STDERR" "the errors of limen kernel-hook before the reboot"
list=$(vm_ok "limen list")
assert_eq "booted   normal (kernel $O), the root was replaced, reboot first" "${list%%$'\n'*}" \
  "the first line of limen list before the reboot"
vm_run "limen rollback --finish"
assert_eq 1 "$VM_STATUS" "the status of limen rollback --finish before the reboot"
assert_eq "limen: $replaced" "$VM_STDERR" "the errors of limen rollback --finish before the reboot"
conf_now=$(vm_ok "sha256sum $conf")
assert_eq "$conf_rolled_back" "$conf_now" "limine.conf before the reboot"

vm_reboot || fail "the rolled-back root did not boot, the console ends with:"$'\n'"$(console_tail)"
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted after the rollback"
mounts=$(vm_ok "cat /proc/self/mountinfo")
assert_eq /@ "$(mount_field "$mounts" / 4)" "the btrfs subvolume of / after the rollback"
new_root_id=$(vm_ok "btrfs inspect-internal rootid /")
[ "$new_root_id" != "$old_root_id" ] || fail "/ after the rollback is still subvolume $old_root_id, the old root"
vm_ok "cat $marker"
assert_eq before "$VM_STDOUT" "$marker after the rollback"
# btrfs serves the empty directory a snapshot holds in place of a nested subvolume without its ioctls, so rootid
# fails on it. The top directory of a subvolume is always inode 256.
vm_ok "test -d /var/lib/machines && stat -c %i /var/lib/machines"
[ "$VM_STDOUT" != 256 ] || fail "/var/lib/machines in the rolled-back root is a subvolume, not a directory"
vm_run "limen sync"
assert_eq 0 "$VM_STATUS" "the status of limen sync after the rollback: $VM_STDERR"
[[ ${VM_STDOUT##*$'\n'} == *unchanged ]] || fail "limen sync after the rollback changed something:"$'\n'"$VM_STDOUT"

before=$(esp_and_subvolumes)
vm_run "limen rollback $N"
assert_eq 1 "$VM_STATUS" "the status of limen rollback $N with /@.old present"
assert_eq "limen: /@.old exists from an earlier rollback, run 'limen rollback --finish' to delete it, or 'limen rollback --undo' to swap it back, nothing was changed" \
  "$VM_STDERR" "the errors of limen rollback $N with /@.old present"
after=$(esp_and_subvolumes)
assert_eq "$before" "$after" "limine.conf, /boot and the subvolumes after limen rollback $N with /@.old present"

vm_run "limen rollback --finish"
assert_eq 1 "$VM_STATUS" "the status of limen rollback --finish with a subvolume in /@.old"
assert_eq "limen: /@.old/var/lib/machines is a subvolume, move it into /@ or delete it, nothing was changed" \
  "$VM_STDERR" "the errors of limen rollback --finish with a subvolume in /@.old"
# Inside one mount, btrfs renames a subvolume from one parent subvolume into another.
vm_ok "mount -o subvolid=5 $device /mnt && rmdir /mnt/@/var/lib/machines &&
  mv /mnt/@.old/var/lib/machines /mnt/@/var/lib/machines"
old_id=$(vm_ok "btrfs inspect-internal rootid /mnt/@.old")
vm_ok "btrfs subvolume set-default $old_id /mnt"
vm_run "limen rollback --finish"
assert_eq 1 "$VM_STATUS" "the status of limen rollback --finish with /@.old the default subvolume"
assert_eq "limen: /@.old is the default subvolume of the file system, make /@ the default first with 'btrfs subvolume set-default /', nothing was changed" \
  "$VM_STDERR" "the errors of limen rollback --finish with /@.old the default subvolume"
for path in "/boot/vmlinuz-$O" "/boot/initramfs-$O.img"; do
  vm_run "test -e $path"
  assert_eq 0 "$VM_STATUS" "the status of 'test -e $path' after limen rollback --finish refused"
done
vm_ok "btrfs subvolume set-default 5 /mnt && umount /mnt"

finished=$(vm_ok "limen rollback --finish --yes")
assert_eq "limen: deleted /boot/vmlinuz-$O and /boot/initramfs-$O.img (no modules for $O)
limen: deleted the old root /@.old" "$(sed -n 1,2p <<<"$finished")" "the first lines of limen rollback --finish"
for path in "/boot/vmlinuz-$O" "/boot/initramfs-$O.img"; do
  vm_run "test -e $path"
  assert_eq 1 "$VM_STATUS" "the status of 'test -e $path' after limen rollback --finish"
done
vm_ok "mount -o subvolid=5 $device /mnt"
vm_run "test -e /mnt/@.old"
assert_eq 1 "$VM_STATUS" "the status of 'test -e /mnt/@.old' after limen rollback --finish"
vm_ok "umount /mnt"
vm_run "limen sync"
assert_eq 0 "$VM_STATUS" "the status of limen sync after limen rollback --finish: $VM_STDERR"
[[ ${VM_STDOUT##*$'\n'} == *unchanged ]] || fail "limen sync after limen rollback --finish changed something:"$'\n'"$VM_STDOUT"
[[ $VM_STDERR != *skipped* ]] || fail "limen sync after limen rollback --finish skipped a kernel:"$'\n'"$VM_STDERR"
