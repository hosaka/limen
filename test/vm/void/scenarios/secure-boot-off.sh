#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
binary=/boot/EFI/limine/BOOTX64.EFI

void_setup
vm_ok "limen sync"
vm_ok "limine enroll-config $binary \$(b2sum $conf | cut -d ' ' -f 1)"
before=$(vm_ok "b2sum $conf $binary")

# The new kernel's entry would change limine.conf, which the enrolled hash would then not match.
vm_run "xbps-install -y -i -R /opt/limen-test/repo linux6.12"
assert_eq 0 "$VM_STATUS" "the status of xbps-install after the kernel hook refused: $VM_STDERR"
assert_contains "$VM_STDOUT$VM_STDERR" \
  "limen: $binary has a hash of limine.conf enrolled, which this change would break, set secure_boot = yes in /etc/limen.conf, nothing was changed" \
  "the output of the kernel hook"
assert_eq "$before" "$(vm_ok "b2sum $conf $binary")" \
  "the digests of limine.conf and the Limine binary after the kernel hook refused"

vm_reboot || fail "no boot after the kernel hook refused, the console ends with:"$'\n'"$(console_tail)"
assert_eq "$V" "$(vm_ok "uname -r")" "the kernel booted after the kernel hook refused"
