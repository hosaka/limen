#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
O=$(void_repo_version linux6.12)
conf=/boot/EFI/limine/limine.conf
after_init=$RUN_DIR/after-init.conf
both=$RUN_DIR/expected-both.conf
both_trimmed=$RUN_DIR/expected-both-trimmed.conf
only_current=$RUN_DIR/expected-current.conf
removed=$RUN_DIR/expected-removed.conf

void_setup
vm_copy_out "$conf" "$after_init"
void_fill_block "$V" "$O" <"$after_init" >"$both"
sed '/^\/Void Linux (hand-written)$/,$d' "$both" >"$both_trimmed"
void_fill_block "$V" <"$both_trimmed" >"$only_current"
# Kernel packages are preserved, so xbps-remove keeps the old kernel's files while dracut's hook deletes its initramfs.
sed "\\|^    module_path: boot():/initramfs-$O.img\$|d" "$both_trimmed" >"$removed"

void_install_local linux6.12
vm_copy_out "$conf" "$RUN_DIR/after-install.conf"
assert_files_eq "$both" "$RUN_DIR/after-install.conf" "limine.conf after installing linux6.12"

# The reboots must prove limen's own entry boots, not the hand-written one.
vm_ok "sed -i '/^\/Void Linux (hand-written)\$/,\$d' $conf"
vm_copy_out "$conf" "$RUN_DIR/trimmed.conf"
assert_files_eq "$both_trimmed" "$RUN_DIR/trimmed.conf" "limine.conf without the hand-written entry"

vm_reboot
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted after installing linux6.12"

void_remove linux6.12
vm_copy_out "$conf" "$RUN_DIR/after-remove.conf"
assert_files_eq "$removed" "$RUN_DIR/after-remove.conf" "limine.conf after xbps-remove of linux6.12"
vm_ok "test -e /boot/vmlinuz-$O"
vm_run "test -e /boot/initramfs-$O.img"
assert_eq 1 "$VM_STATUS" "the status of 'test -e /boot/initramfs-$O.img' after xbps-remove"

vm_ok "vkpurge rm $O"
vm_copy_out "$conf" "$RUN_DIR/after-purge.conf"
assert_files_eq "$only_current" "$RUN_DIR/after-purge.conf" "limine.conf after vkpurge of $O"
vm_run "test -e /boot/vmlinuz-$O"
assert_eq 1 "$VM_STATUS" "the status of 'test -e /boot/vmlinuz-$O' after vkpurge"
vm_run "test -e /usr/lib/modules/$O"
assert_eq 1 "$VM_STATUS" "the status of 'test -e /usr/lib/modules/$O' after vkpurge"

vm_reboot
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted after removing linux6.12"
