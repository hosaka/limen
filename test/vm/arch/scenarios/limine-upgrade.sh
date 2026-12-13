#!/bin/bash
set -euo pipefail

conf=/boot/EFI/limine/limine.conf
esp_efi=/boot/EFI/limine/BOOTX64.EFI
package_efi=/usr/share/limine/BOOTX64.EFI

arch_setup

vm_ok "cp $package_efi /root/BOOTX64.EFI && printf x >>/root/BOOTX64.EFI && install /root/BOOTX64.EFI $esp_efi"
vm_run "cmp $esp_efi $package_efi"
assert_eq 1 "$VM_STATUS" "the status of cmp on the ESP's BOOTX64.EFI before the upgrade"

runs=$(arch_hook_runs)
arch_reinstall limine
arch_assert_hook_clean
[[ $VM_STDOUT == *"Updating limen's boot entries..."* ]] || fail "the transaction did not run limen's hook: $VM_STDOUT"
assert_eq "$((runs + 1))" "$(arch_hook_runs)" "the kernel-hook runs after reinstalling limine"
vm_ok "cmp $esp_efi $package_efi"

esp_before=$(vm_ok "b2sum $esp_efi")
vm_copy_out "$conf" "$RUN_DIR/before-second.conf"
arch_reinstall limine
arch_assert_hook_clean
assert_eq "$esp_before" "$(vm_ok "b2sum $esp_efi")" "the ESP's BOOTX64.EFI after a second reinstall"
vm_copy_out "$conf" "$RUN_DIR/after-second.conf"
assert_files_eq "$RUN_DIR/before-second.conf" "$RUN_DIR/after-second.conf" "limine.conf after a second reinstall"

vm_reboot
