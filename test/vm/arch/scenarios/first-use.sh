#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)
conf=/boot/EFI/limine/limine.conf
proc_cmdline=$(vm_ok "cat /proc/cmdline")
read -ra cmdline_words <<<"$proc_cmdline"
C=${cmdline_words[*]}
assert_contains "$C" "root=UUID=" "the boot passed a root"

before=$RUN_DIR/before.conf
after_init=$RUN_DIR/expected-init.conf
after_setup=$RUN_DIR/expected-setup.conf
trimmed=$RUN_DIR/expected-trimmed.conf
vm_copy_out "$conf" "$before"
arch_after_init "$C" <"$before" >"$after_init"
arch_fill_block linux "$V" <"$after_init" >"$after_setup"
sed '/^\/Arch Linux (hand-written)$/,$d' "$after_setup" >"$trimmed"

arch_setup
vm_copy_out "$conf" "$RUN_DIR/setup.conf"
assert_files_eq "$after_setup" "$RUN_DIR/setup.conf" "limine.conf after init and sync"

# The reboot must prove limen's own entry boots, not the hand-written one.
vm_ok "sed -i '/^\/Arch Linux (hand-written)\$/,\$d' $conf"
vm_copy_out "$conf" "$RUN_DIR/trimmed.conf"
assert_files_eq "$trimmed" "$RUN_DIR/trimmed.conf" "limine.conf without the hand-written entry"

vm_reboot
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted from limen's entry"
proc_cmdline=$(vm_ok "cat /proc/cmdline")
read -ra cmdline_words <<<"$proc_cmdline"
assert_eq "$C" "${cmdline_words[*]}" "the command line of the boot from limen's entry"
