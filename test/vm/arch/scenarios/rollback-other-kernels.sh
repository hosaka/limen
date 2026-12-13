#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)
L=$(arch_repo_version linux-lts)
conf=/boot/EFI/limine/limine.conf
with_lts=$RUN_DIR/with-lts.conf
expected=$RUN_DIR/expected-rolled-back.conf

arch_replace_nested_subvolumes
arch_install_snapshot_support
N=$(arch_create_snapshot other-kernels)
arch_install_local linux-lts
arch_assert_hook_clean
vm_copy_out "$conf" "$with_lts"
grep -qx '//linux-lts' "$with_lts" || fail "limine.conf has no entry for linux-lts after installing it"
arch_fill_block linux "$V" <"$with_lts" >"$expected"

vm_run "limen rollback --yes $N"
assert_eq 0 "$VM_STATUS" "the status of limen rollback $N: $VM_STDERR"
assert_eq "limen: snapshot $N is the root now, the old root is /@.old
limen: /boot/vmlinuz-linux and /boot/initramfs-linux.img already match snapshot $N
limen: kernel $V is the default, no other kernels
limen: $conf updated, previous version in limine.conf.old
limen: reboot into the Arch Linux entry now, changes made before the reboot stay in /@.old
limen: once you have checked the rolled-back system, run 'limen rollback --finish' to delete /@.old, or 'limen rollback --undo' to put it back" \
  "$VM_STDOUT" "the output of limen rollback $N"
assert_eq "limen: warning: skipped /boot/vmlinuz-linux-lts: no modules for $L" "$VM_STDERR" "the errors of limen rollback $N"
vm_copy_out "$conf" "$RUN_DIR/rolled-back.conf"
assert_files_eq "$expected" "$RUN_DIR/rolled-back.conf" "limine.conf after limen rollback $N"

vm_reboot || fail "the rolled-back root did not boot, the console ends with:"$'\n'"$(console_tail)"
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted after the rollback"
expected_marker=$(vm_ok "cat /.snapshots/$N/snapshot${arch_snapshot_marker:?}")
marker=$(vm_ok "cat $arch_snapshot_marker")
assert_eq "$expected_marker" "$marker" "$arch_snapshot_marker after the rollback"
vm_run "pacman -Q linux-lts"
assert_eq 1 "$VM_STATUS" "the status of 'pacman -Q linux-lts' after the rollback"
arch_assert_no_nested_subvolumes "after the rollback's boot"

finished=$(vm_ok "limen rollback --finish --yes")
assert_eq "limen: deleted /boot/vmlinuz-linux-lts and /boot/initramfs-linux-lts.img (no modules for $L)
limen: deleted the old root /@.old" "$(sed -n 1,2p <<<"$finished")" "the first lines of limen rollback --finish"
for path in /boot/vmlinuz-linux-lts /boot/initramfs-linux-lts.img; do
  vm_run "test -e $path"
  assert_eq 1 "$VM_STATUS" "the status of 'test -e $path' after limen rollback --finish"
done
arch_assert_old_root_gone "after limen rollback --finish"
vm_run "limen sync"
assert_eq 0 "$VM_STATUS" "the status of limen sync after limen rollback --finish: $VM_STDERR"
[[ ${VM_STDOUT##*$'\n'} == *unchanged ]] || fail "limen sync after limen rollback --finish changed something:"$'\n'"$VM_STDOUT"
assert_eq "" "$VM_STDERR" "the errors of limen sync after limen rollback --finish"
