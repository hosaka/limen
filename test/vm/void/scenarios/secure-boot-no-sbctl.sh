#!/bin/bash
set -euo pipefail

conf=/boot/EFI/limine/limine.conf
binary=/boot/EFI/limine/BOOTX64.EFI

void_setup
void_secure_boot_setup

sbctl=$(vm_ok "command -v sbctl")
vm_ok "mv $sbctl /root/sbctl"

# The sync puts limen's block back as it was, and the binary is enrolled for that text already.
vm_ok "sed -i '/^# BEGIN limen kernels\$/a # edited by hand' $conf"
synced=$(vm_ok "limen sync")
assert_eq "limen: $conf updated, previous version in limine.conf.old" "${synced##*$'\n'}" \
  "the last line of limen sync after a hand edit inside the block"
[[ $synced != *enrolled* ]] || fail "limen sync enrolled the binary again after a hand edit inside the block:"$'\n'"$synced"

# An edit outside the block stays, so the binary needs a new hash and with it a new signature.
vm_ok "echo '# edited by hand' >>$conf"
before=$(void_esp_digests)
vm_run "limen sync"
assert_eq 1 "$VM_STATUS" "the status of limen sync without sbctl"
assert_eq "limen: could not sign $binary with sbctl: sbctl was not found, nothing was changed" \
  "$VM_STDERR" "the errors of limen sync without sbctl"
assert_eq "$before" "$(void_esp_digests)" "the digests of the ESP's files after limen sync without sbctl"

vm_ok "mv /root/sbctl $sbctl"
synced=$(vm_ok "limen sync")
assert_contains "$synced" "limen: enrolled limine.conf in $binary and signed it" "the output of limen sync with sbctl back"
vm_reboot || fail "no boot after limen sync with sbctl back, the console ends with:"$'\n'"$(console_tail)"
void_secure_boot_active
