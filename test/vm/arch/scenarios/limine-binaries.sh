#!/bin/bash
set -euo pipefail

conf=/boot/limine.conf
package_efi=/usr/share/limine/BOOTX64.EFI
removable=/boot/EFI/BOOT/BOOTX64.EFI
installed=/boot/EFI/limine/limine_x64.efi
other=/boot/EFI/Linux/other.efi

arch_setup

vm_ok "mv /boot/EFI/limine/limine.conf $conf"
vm_ok "cp $package_efi /root/BOOTX64.EFI && printf x >>/root/BOOTX64.EFI &&
  install -D /root/BOOTX64.EFI $installed && install -D /root/BOOTX64.EFI $removable &&
  rm /boot/EFI/limine/BOOTX64.EFI"
vm_ok "install -D /boot/vmlinuz-linux $other"
other_before=$(vm_ok "b2sum $other")
vm_ok "efibootmgr --create --disk /dev/vda --part 1 --label limen-binaries --loader '\\EFI\\limine\\limine_x64.efi'" \
  >/dev/null
entry=$(vm_ok "efibootmgr" | sed -n 's/^Boot\([0-9A-F]\{4\}\)\* limen-binaries.*/\1/p')
[[ $entry =~ ^[0-9A-F]{4}$ ]] || fail "efibootmgr lists no entry for limen-binaries: '$entry'"

vm_run "limen verify"
assert_eq 1 "$VM_STATUS" "the status of limen verify before the update: $VM_STDOUT $VM_STDERR"
assert_eq "limen: /boot/EFI/BOOT/BOOTX64.EFI differs from $package_efi, the next sync replaces it
limen: /boot/EFI/limine/limine_x64.efi differs from $package_efi, the next sync replaces it
limen: checked 1 kernel and 2 EFI binaries: 2 problems, re-run with --repair" "$VM_STDOUT" \
  "the problems of limen verify before the update"
assert_eq "" "$VM_STDERR" "the errors of limen verify before the update"

arch_reinstall limine
arch_assert_hook_clean
transaction=$VM_STDOUT
for path in $removable $installed; do
  [[ $transaction == *"limen: updated $path from $package_efi"* ]] ||
    fail "the transaction did not update $path: $transaction"
  vm_ok "cmp $path $package_efi"
done
assert_eq "$other_before" "$(vm_ok "b2sum $other")" "$other after reinstalling limine"

vm_run "limen verify"
assert_eq 0 "$VM_STATUS" "the status of limen verify after the update: $VM_STDOUT $VM_STDERR"

vm_reboot
current=$(vm_ok "efibootmgr" | sed -n 's/^BootCurrent: //p')
assert_eq "$entry" "$current" "BootCurrent after the reboot"
vm_run "limen verify"
assert_eq 0 "$VM_STATUS" "the status of limen verify after the reboot: $VM_STDOUT $VM_STDERR"
