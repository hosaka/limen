#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
marker=/root/rollback-marker
binary=/boot/EFI/limine/BOOTX64.EFI
enrolled="limen: enrolled limine.conf in $binary and signed it"

# boot_again <when>: reboots, and checks that the firmware enforces Secure Boot in the new boot.
boot_again() {
  vm_reboot || fail "no boot $1, the console ends with:"$'\n'"$(console_tail)" || return
  void_secure_boot_active
}

void_install_snapshot_support
void_secure_boot_setup
boot_again "after the Secure Boot setup"

vm_ok "echo before >$marker"
N=$(vm_ok "snapper -c root create -p -d rollback")
vm_ok "echo after >$marker"
entry=$(snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry"
snapshot_initramfs=$(void_path_digest module_path <<<"$entry")
# With the initramfs rebuilt after the snapshot, the rollback restores the snapshot's and boots it.
void_vary_initramfs
vm_ok "xbps-reconfigure -f linux6.18"
[ "$(void_kernels_block | void_path_digest module_path)" != "$snapshot_initramfs" ] ||
  fail "the kernels block still boots the initramfs of snapshot $N after the kernel hook"

void_set_default_entry "${entry%%$'\n'*}"
vm_ok "limen sync"
boot_again "into the entry of snapshot $N"
void_assert_snapshot_root "$N"

# The rollback writes limine.conf, so it enrolls the text without the default entry.
void_clear_default_entry
rolled_back=$(vm_ok "limen rollback --yes")
assert_contains "$rolled_back" "limen: restored /boot/initramfs-$V.img from snapshot $N" "the output of limen rollback"
assert_contains "$rolled_back" "$enrolled" "the output of limen rollback"
boot_again "into the rolled-back root"
assert_eq before "$(vm_ok "cat $marker")" "$marker after the rollback"
assert_eq "$snapshot_initramfs" "$(void_kernels_block | void_path_digest module_path)" \
  "the initramfs digest in the kernels block after the rollback"

finished=$(vm_ok "limen rollback --finish --yes")
assert_contains "$finished" "limen: deleted the old root /@.old" "the output of limen rollback --finish"
boot_again "after limen rollback --finish"
synced=$(vm_ok "limen sync")
assert_eq "limen: /boot/EFI/limine/limine.conf unchanged" "${synced##*$'\n'}" \
  "the last line of limen sync after limen rollback --finish"
