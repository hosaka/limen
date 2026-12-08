#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
after_init=$RUN_DIR/after-init.conf
expected=$RUN_DIR/expected.conf

void_setup
vm_copy_out "$conf" "$after_init"
void_fill_block "$V" <"$after_init" >"$expected"

vm_ok "xbps-reconfigure -f linux6.18"
assert_contains "$VM_STDOUT$VM_STDERR" "limen: kernel $V is the default, no older kernels" "the output of the kernel hook"
vm_copy_out "$conf" "$RUN_DIR/after-hook.conf"
assert_files_eq "$expected" "$RUN_DIR/after-hook.conf" "limine.conf after the kernel hook"

vm_ok "limen sync"
assert_eq "limen: $conf unchanged" "${VM_STDOUT##*$'\n'}" "the last line of sync after the hook"

log=$(vm_ok "cat /var/log/limen.log")
assert_contains "$log"$'\n' "kernel-hook: default $V, 0 older, 0 EFI updated, limine.conf updated, 0 snapshot entries"$'\n' "the limen log"
