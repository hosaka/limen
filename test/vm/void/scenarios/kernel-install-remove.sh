#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
O=$(void_repo_version linux6.12)
conf=/boot/EFI/limine/limine.conf
after_init=$RUN_DIR/after-init.conf
both=$RUN_DIR/expected-both.conf
both_trimmed=$RUN_DIR/expected-both-trimmed.conf
only_current=$RUN_DIR/expected-current.conf

void_setup
vm_copy_out "$conf" "$after_init"
void_fill_block "$V" "$O" <"$after_init" >"$both"
sed '/^\/Void Linux (hand-written)$/,$d' "$both" >"$both_trimmed"
void_fill_block "$V" <"$both_trimmed" >"$only_current"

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
assert_files_eq "$only_current" "$RUN_DIR/after-remove.conf" "limine.conf after removing linux6.12"
vm_run "test -e /boot/vmlinuz-$O"
assert_eq 1 "$VM_STATUS" "the status of 'test -e /boot/vmlinuz-$O' after the removal"

vm_reboot
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted after removing linux6.12"
