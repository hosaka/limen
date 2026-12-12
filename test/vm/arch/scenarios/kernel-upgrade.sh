#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)
N=$(arch_repo_version linux)
conf=/boot/EFI/limine/limine.conf
after_init=$RUN_DIR/after-init.conf
upgraded=$RUN_DIR/expected-upgraded.conf
upgraded_trimmed=$RUN_DIR/expected-upgraded-trimmed.conf

[ "$V" != "$N" ] || fail "the local repository's linux is at $N, the installed one's version" || exit 1

arch_setup
vm_copy_out "$conf" "$after_init"
arch_fill_block linux "$N" <"$after_init" >"$upgraded"
sed '/^\/Arch Linux (hand-written)$/,$d' "$upgraded" >"$upgraded_trimmed"

arch_install_local linux
assert_eq "$N" "$(arch_kernel_version linux)" "the installed version of linux after the upgrade"
vm_copy_out "$conf" "$RUN_DIR/after-upgrade.conf"
assert_files_eq "$upgraded" "$RUN_DIR/after-upgrade.conf" "limine.conf after upgrading linux"
vm_ok "test -e /boot/vmlinuz-linux"
vm_ok "test -e /boot/initramfs-linux.img"

# The reboot must prove limen's own entry boots, not the hand-written one.
vm_ok "sed -i '/^\/Arch Linux (hand-written)\$/,\$d' $conf"
vm_copy_out "$conf" "$RUN_DIR/trimmed.conf"
assert_files_eq "$upgraded_trimmed" "$RUN_DIR/trimmed.conf" "limine.conf without the hand-written entry"

vm_reboot
vm_ok "uname -r"
assert_eq "$N" "$VM_STDOUT" "the kernel booted after upgrading linux"
