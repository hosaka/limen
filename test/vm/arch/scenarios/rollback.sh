#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)
U=$(arch_repo_version linux)
[ "$V" != "$U" ] || fail "the local repository's linux is at $U, the installed one's version" || exit 1
conf=/boot/EFI/limine/limine.conf
rollback_marker=/boot/limen/rollback
root_marker=/root/rollback-marker
kernel_files="/boot/vmlinuz-linux /boot/initramfs-linux.img"
files="/boot/vmlinuz-linux and /boot/initramfs-linux.img"

# digest <path>
digest() {
  local line
  line=$(vm_ok "b2sum $1") || return
  echo "${line%% *}"
}

# assert_rolled_back <N>: limen rollback --yes <N> from a normal boot keeps the kernel files of linux in the store and
# writes snapshot N's.
assert_rolled_back() {
  local marker
  vm_run "limen rollback --yes $1" || return
  assert_eq 0 "$VM_STATUS" "the status of limen rollback $1: $VM_STDERR" || return
  assert_eq "limen: snapshot $1 is the root now, the old root is /@.old
limen: kept $files in the store for rollback --undo
limen: restored $files from snapshot $1
limen: kernel $V is the default, no other kernels
limen: $conf updated, previous version in limine.conf.old
limen: reboot into the Arch Linux entry now, changes made before the reboot stay in /@.old
limen: once you have checked the rolled-back system, run 'limen rollback --finish' to delete /@.old, or 'limen rollback --undo' to put it back" \
    "$VM_STDOUT" "the output of limen rollback $1" || return
  assert_eq "$(arch_nested_warnings "$1")" "$VM_STDERR" "the errors of limen rollback $1" || return
  assert_eq "$V" "$(arch_header_version /boot/vmlinuz-linux)" \
    "the kernel version in the header of /boot/vmlinuz-linux after limen rollback $1" || return
  marker=$(vm_ok "cat $rollback_marker") || return
  assert_eq "limen rollback 1
replaced vmlinuz-linux $vmlinuz_upgraded
replaced initramfs-linux.img $initramfs_upgraded" "$marker" "$rollback_marker after limen rollback $1"
}

# assert_booted <kernel> <root marker> <when>
assert_booted() {
  vm_ok "uname -r" || return
  assert_eq "$1" "$VM_STDOUT" "the kernel booted $3" || return
  assert_eq "$1" "$(arch_kernel_version linux)" "the installed linux $3" || return
  vm_ok "cat $root_marker" || return
  assert_eq "$2" "$VM_STDOUT" "$root_marker $3"
}

arch_install_snapshot_support
arch_snap_pac_on
vm_ok "echo before >$root_marker"
arch_install_local linux
arch_assert_hook_clean
vm_ok "echo after >$root_marker"
snapshots=$(vm_ok "snapper -c root --csvout list --columns number,type")
pre=$(awk -F , '$2 == "pre" { print $1 }' <<<"$snapshots")
[[ $pre =~ ^[0-9]+$ ]] || fail "no single pre snapshot in: $snapshots" || exit 1
old_root_id=$(vm_ok "btrfs inspect-internal rootid /")
vmlinuz_upgraded=$(digest /boot/vmlinuz-linux)
initramfs_upgraded=$(digest /boot/initramfs-linux.img)

assert_rolled_back "$pre"

# The running root is still the upgraded one until the reboot, and a reinstall would put its kernel back.
restored=$(vm_ok "pacman -Q linux && b2sum $kernel_files")
vm_run "pacman -S --noconfirm --config ${arch_local_conf:?} linux"
assert_eq 1 "$VM_STATUS" "the status of reinstalling linux before the reboot"
# pacman prints the output of its hooks on stdout.
assert_contains $'\n'"$VM_STDOUT"$'\n' \
  $'\n'"limen: kernel packages cannot change before the reboot that finishes the rollback, reboot first"$'\n' \
  "the output of reinstalling linux before the reboot"
refused=$(vm_ok "pacman -Q linux && b2sum $kernel_files")
assert_eq "$restored" "$refused" "linux and its kernel files after the refused reinstall"

vm_reboot || fail "the rolled-back root did not boot, the console ends with:"$'\n'"$(console_tail)"
assert_booted "$V" before "after the rollback"
root_id=$(vm_ok "btrfs inspect-internal rootid /")
[ "$root_id" != "$old_root_id" ] || fail "/ after the rollback is still subvolume $old_root_id, the old root"

undone=$(vm_ok "limen rollback --undo")
assert_eq "limen: /@ is the root that was /@.old, and /@.old is the root it replaced
limen: put back $files from the store
limen: kernel $U is the default, no other kernels
limen: $conf updated, previous version in limine.conf.old
limen: reboot into the Arch Linux entry, then run 'limen rollback --finish' to delete /@.old" \
  "$undone" "the output of limen rollback --undo"
assert_eq "$vmlinuz_upgraded" "$(digest /boot/vmlinuz-linux)" "the digest of /boot/vmlinuz-linux after limen rollback --undo"
assert_eq "$initramfs_upgraded" "$(digest /boot/initramfs-linux.img)" \
  "the digest of /boot/initramfs-linux.img after limen rollback --undo"
vm_run "test -e $rollback_marker"
assert_eq 1 "$VM_STATUS" "the status of 'test -e $rollback_marker' after limen rollback --undo"

vm_reboot || fail "the old root did not boot after limen rollback --undo, the console ends with:"$'\n'"$(console_tail)"
assert_booted "$U" after "after limen rollback --undo"
root_id=$(vm_ok "btrfs inspect-internal rootid /")
assert_eq "$old_root_id" "$root_id" "the subvolume id of / after limen rollback --undo"

# After an undo, /@.old holds the copy of the snapshot, and only --finish makes way for the next rollback.
vm_run "limen rollback --yes $pre"
assert_eq 1 "$VM_STATUS" "the status of limen rollback $pre before finishing the undone one"
assert_eq "limen: /@.old exists from an earlier rollback, run 'limen rollback --finish' to delete it, or 'limen rollback --undo' to swap it back, nothing was changed" \
  "$VM_STDERR" "the errors of limen rollback $pre before finishing the undone one"
finished=$(vm_ok "limen rollback --finish --yes")
assert_eq "limen: deleted the old root /@.old" "${finished%%$'\n'*}" "the first line of limen rollback --finish after the undo"
arch_assert_old_root_gone "after limen rollback --finish after the undo"

assert_rolled_back "$pre"
vm_reboot || fail "the rolled-back root did not boot the second time, the console ends with:"$'\n'"$(console_tail)"
assert_booted "$V" before "after the second rollback"
arch_move_nested_subvolumes
finished=$(vm_ok "limen rollback --finish --yes")
assert_eq "limen: deleted the old root /@.old" "${finished%%$'\n'*}" "the first line of limen rollback --finish"
vm_run "test -e $rollback_marker"
assert_eq 1 "$VM_STATUS" "the status of 'test -e $rollback_marker' after limen rollback --finish"
arch_assert_old_root_gone "after limen rollback --finish"
vm_run "limen sync"
assert_eq 0 "$VM_STATUS" "the status of limen sync after limen rollback --finish: $VM_STDERR"
[[ ${VM_STDOUT##*$'\n'} == *unchanged ]] || fail "limen sync after limen rollback --finish changed something:"$'\n'"$VM_STDOUT"
assert_eq "" "$VM_STDERR" "the errors of limen sync after limen rollback --finish"
