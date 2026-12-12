#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)
L=$(arch_repo_version linux-lts)
conf=/boot/EFI/limine/limine.conf
after_init=$RUN_DIR/after-init.conf
both=$RUN_DIR/expected-both.conf
both_trimmed=$RUN_DIR/expected-both-trimmed.conf
only_linux=$RUN_DIR/expected-linux.conf

arch_setup
vm_copy_out "$conf" "$after_init"
arch_fill_block linux "$V" linux-lts "$L" <"$after_init" >"$both"
sed '/^\/Arch Linux (hand-written)$/,$d' "$both" >"$both_trimmed"
arch_fill_block linux "$V" <"$both_trimmed" >"$only_linux"

arch_install_local linux-lts
vm_copy_out "$conf" "$RUN_DIR/after-install.conf"
assert_files_eq "$both" "$RUN_DIR/after-install.conf" "limine.conf after installing linux-lts"
vm_ok "test -e /boot/vmlinuz-linux-lts"
vm_ok "test -e /boot/initramfs-linux-lts.img"

# The reboots must prove limen's own entries boot, not the hand-written one.
vm_ok "sed -i '/^\/Arch Linux (hand-written)\$/,\$d' $conf"
vm_copy_out "$conf" "$RUN_DIR/trimmed.conf"
assert_files_eq "$both_trimmed" "$RUN_DIR/trimmed.conf" "limine.conf without the hand-written entry"

arch_set_default_path "Arch Linux (other kernels)/linux-lts"
vm_reboot
vm_ok "uname -r"
assert_eq "$L" "$VM_STDOUT" "the kernel booted from the other kernels entry"
arch_clear_default_entry

arch_remove linux-lts
vm_copy_out "$conf" "$RUN_DIR/after-remove.conf"
assert_files_eq "$only_linux" "$RUN_DIR/after-remove.conf" "limine.conf after removing linux-lts"
for path in /boot/vmlinuz-linux-lts /boot/initramfs-linux-lts.img /usr/lib/modules/$L; do
  vm_run "test -e $path"
  assert_eq 1 "$VM_STATUS" "the status of 'test -e $path' after removing linux-lts"
done

vm_reboot
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted after removing linux-lts"
