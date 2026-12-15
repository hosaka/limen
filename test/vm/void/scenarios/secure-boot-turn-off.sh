#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
binary=/boot/EFI/limine/BOOTX64.EFI
package=/usr/share/limine/BOOTX64.EFI
unenrolled=$(printf '%0128d' 0)

# next_limine <byte>: the next limine update, which a changed byte of the package's DOS header stands in for.
next_limine() {
  vm_ok "printf $1 | dd of=$package bs=1 seek=2 conv=notrunc status=none"
}

# switch_off: the last step of turning secure_boot off in SPEC section 7, after which the kernel entries name the
# kernels' own files again.
switch_off() {
  vm_ok "sed -i 's/^secure_boot = yes\$/secure_boot = no/' /etc/limen.conf" || return
  vm_ok "limen sync" || return
  assert_eq "$(void_expected_block "$V")" "$(vm_kernels_block)" "the kernels block after turning secure_boot off" ||
    return
  assert_eq "" "$(void_limen_files)" "the files in /boot/limen after turning secure_boot off"
}

assert_unchanged_after_reboot() {
  local synced
  assert_eq "$V" "$(vm_ok "uname -r")" "the kernel booted $1" || return
  synced=$(vm_ok "limen sync") || return
  assert_eq "limen: $conf unchanged" "${synced##*$'\n'}" "the last line of limen sync $1"
}

void_setup
vm_secure_boot_setup
vm_reboot_secure_boot "after the Secure Boot setup"

# The steps of SPEC section 7 for Secure Boot off for good, which undo the pending Secure Boot check of SPEC section 14
# on the reference machine. sbctl reset removes the platform key, which stands in for turning Secure Boot off in the
# firmware.
vm_ok "sbctl reset"
vm_reboot || fail "no boot after sbctl reset, the console ends with:"$'\n'"$(console_tail)"
secure_boot=$(vm_efi_variable SecureBoot)
assert_eq 0 "$secure_boot" "SecureBoot after sbctl reset"
listed=$(vm_ok "sbctl list-files 2>&1")
assert_contains "$listed" "$binary" "the files in sbctl's database before sbctl remove-file"
vm_ok "cp $package $binary.new && mv $binary.new $binary && sync && sbctl remove-file $binary"
listed=$(vm_ok "sbctl list-files 2>&1")
[[ $listed != *"$binary"* ]] || fail "sbctl's database still holds $binary:"$'\n'"$listed"
switch_off
vm_reboot || fail "no boot after turning Secure Boot off, the console ends with:"$'\n'"$(console_tail)"
assert_unchanged_after_reboot "after turning Secure Boot off"
verified=$(vm_ok "limen verify")
assert_eq "limen: checked 1 kernel and 1 EFI binary: no problems" "$verified" "the output of limen verify"
next_limine x
vm_ok "limen sync"
assert_contains "$VM_STDOUT" "limen: updated $binary from $package" "the output of limen sync after a limine update"
assert_eq "" "$VM_STDERR" "the errors of limen sync after a limine update"

# Secure Boot again, from the firmware's setup mode that sbctl reset left. efivarfs makes a variable that exists
# immutable, and the first setup left KEK and db.
vm_ok "chattr -i /sys/firmware/efi/efivars/KEK-* /sys/firmware/efi/efivars/db-*"
vm_secure_boot_setup
vm_reboot_secure_boot "after the second Secure Boot setup"

# The steps of SPEC section 7 with Secure Boot staying on. limine enroll-config --reset would leave a signature that
# no longer matches, which sbctl refuses to sign over, so the binary becomes a signed copy of the package instead.
vm_ok "sbctl sign -o $binary.new $package && mv $binary.new $binary && sync"
assert_eq "$unenrolled" "$(vm_enrolled_hash "$binary")" "the hash enrolled in $binary after replacing it"
verified=$(vm_ok "sbctl verify 2>&1")
assert_contains "$verified" "$binary is signed" "the output of sbctl verify after replacing $binary"
switch_off
# With no hash enrolled, Limine treats Secure Boot as inactive and boots the paths without a hash.
vm_reboot_secure_boot "after turning secure_boot off"
assert_unchanged_after_reboot "after turning secure_boot off"
next_limine y
vm_ok "limen sync"
assert_eq "limen: warning: $binary is signed, so it was not updated from $package, set secure_boot = yes in /etc/limen.conf to have limen sign it" \
  "$VM_STDERR" "the errors of limen sync after a limine update with the binary signed"

# Turning secure_boot on again from the signed copy that the steps leave, with sbctl's keys still enrolled.
vm_secure_boot_switch_on
vm_reboot_secure_boot "after turning secure_boot on again"
conf_hash=$(vm_ok "b2sum $conf | cut -d ' ' -f 1")
assert_eq "$conf_hash" "$(vm_enrolled_hash "$binary")" "the hash enrolled in $binary after turning secure_boot on again"
verified=$(vm_ok "sbctl verify 2>&1")
assert_contains "$verified" "$binary is signed" "the output of sbctl verify after turning secure_boot on again"
