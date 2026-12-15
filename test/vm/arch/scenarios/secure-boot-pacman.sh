#!/bin/bash
set -euo pipefail

conf=/boot/EFI/limine/limine.conf
binary=/boot/EFI/limine/BOOTX64.EFI
package_efi=/usr/share/limine/BOOTX64.EFI

# boot_again <when>: reboots, and checks that the firmware enforces Secure Boot in the new boot.
boot_again() {
  vm_reboot || fail "no boot $1, the console ends with:"$'\n'"$(console_tail)" || return
  vm_secure_boot_active
}

# assert_enrolled_and_signed <when>: the binary holds the hash of limine.conf, and sbctl finds it signed.
assert_enrolled_and_signed() {
  local digest slot verified
  digest=$(vm_ok "b2sum $conf | cut -d ' ' -f 1") || return
  slot=$(vm_enrolled_hash "$binary") || return
  assert_eq "$digest" "$slot" "the hash enrolled in $binary $1" || return
  verified=$(vm_ok "sbctl verify 2>&1") || return
  assert_contains "$verified" "$binary is signed" "the output of sbctl verify $1"
}

# A stand-in for the previous Limine, so that reinstalling limine is an upgrade. Byte 2, e_cblp, is a DOS header
# field the firmware ignores, and the first sync puts the binary on the ESP.
vm_ok "printf x | dd of=$package_efi bs=1 seek=2 conv=notrunc status=none"
arch_install_snapshot_support
vm_secure_boot_setup
arch_snap_pac_on
boot_again "after the Secure Boot setup"

arch_reinstall limine
arch_assert_hook_clean
assert_contains "$VM_STDOUT" "limen: updated $binary from $package_efi, enrolled limine.conf and signed it" \
  "the output of reinstalling limine"
assert_enrolled_and_signed "after reinstalling limine"
boot_again "after reinstalling limine"

# mkinitcpio's hook rebuilds the initramfs, and limen's own hook does not run. snap-pac's post snapshot comes after
# mkinitcpio's hook, so the snapper plugin names the rebuilt initramfs before the transaction ends.
arch_vary_initramfs
booted=$(vm_kernels_block | vm_path_digest module_path)
runs=$(arch_hook_runs)
arch_reinstall mkinitcpio
arch_assert_hook_clean
assert_eq "$runs" "$(arch_hook_runs)" "the kernel-hook runs after reinstalling mkinitcpio"
rebuilt=$(vm_ok "b2sum /boot/initramfs-linux.img | cut -d ' ' -f 1")
[ "$rebuilt" != "$booted" ] || fail "reinstalling mkinitcpio left /boot/initramfs-linux.img as it was"
assert_eq "$rebuilt" "$(vm_kernels_block | vm_path_digest module_path)" \
  "the initramfs digest in the kernels block after reinstalling mkinitcpio"
assert_enrolled_and_signed "after reinstalling mkinitcpio"
boot_again "on the rebuilt initramfs"

# sbctl's pacman hook fires on kernel files, not on limine's or mkinitcpio's. In a kernel transaction it signs the
# files in its database after limen's hook has enrolled the binary again and signed it.
arch_vary_initramfs
arch_reinstall linux
arch_assert_hook_clean
assert_contains "$VM_STDOUT" "limen: enrolled limine.conf in $binary and signed it" "the output of reinstalling linux"
assert_contains "$VM_STDOUT" "Signing EFI binaries..." "the output of reinstalling linux"
assert_enrolled_and_signed "after reinstalling linux"
boot_again "after reinstalling linux"
