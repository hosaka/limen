#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)
conf=/boot/EFI/limine/limine.conf
after_init=$RUN_DIR/after-init.conf
expected=$RUN_DIR/expected.conf
expected_trimmed=$RUN_DIR/expected-trimmed.conf

arch_setup
vm_copy_out "$conf" "$after_init"
arch_fill_block linux "$V" <"$after_init" >"$expected"
sed '/^\/Arch Linux (hand-written)$/,$d' "$expected" >"$expected_trimmed"

vm_run "journalctl -b -o cat | grep -c dracut-cmdline.service"
assert_eq 1 "$VM_STATUS" "the status of grepping dracut's units in the journal of the boot with mkinitcpio's initramfs"

# Linux depends on the virtual initramfs, which dracut provides as well, so mkinitcpio can go once dracut is in.
arch_install_local dracut
arch_remove mkinitcpio
# Without mkinitcpio's file, only dracut can have built the one the next lines check.
vm_ok "rm -f /boot/initramfs-linux.img"
runs_before=$(arch_hook_runs)
arch_reinstall linux
vm_ok "test -s /boot/initramfs-linux.img"
vm_copy_out "$conf" "$RUN_DIR/after-dracut.conf"
assert_files_eq "$expected" "$RUN_DIR/after-dracut.conf" "limine.conf after dracut built the initramfs"
# An unchanged limine.conf is also what a hook that never ran leaves.
assert_eq $((runs_before + 1)) "$(arch_hook_runs)" "the kernel-hook runs in limen's log after the reinstall"

# The reboot must prove limen's own entry boots, not the hand-written one.
vm_ok "sed -i '/^\/Arch Linux (hand-written)\$/,\$d' $conf"
vm_copy_out "$conf" "$RUN_DIR/trimmed.conf"
assert_files_eq "$expected_trimmed" "$RUN_DIR/trimmed.conf" "limine.conf without the hand-written entry"

vm_reboot
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted with dracut's initramfs"
# Only dracut's initramfs runs dracut-*.service units, mkinitcpio's has no such units.
vm_ok "journalctl -b -o cat | grep -c dracut-cmdline.service"
