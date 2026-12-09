#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)

vm_ok "sed -i '/^[^#[:space:]]*[[:space:]]\+\/boot[[:space:]]/ s/\bdefaults\b/defaults,shortname=lower/' /etc/fstab &&
  umount /boot && mount /boot"
options=,$(vm_ok "findmnt -no OPTIONS /boot"),
assert_contains "$options" ",shortname=lower," "the mount options of /boot after the remount"

# The image creates EFI as a short name only, which shortname=lower lists in lower case.
listing=$(vm_ok "ls /boot")
assert_contains $'\n'"$listing"$'\n' $'\n'efi$'\n' "the listing of /boot after the remount"
[[ $'\n'$listing$'\n' != *$'\n'EFI$'\n'* ]] || fail "the listing of /boot still shows EFI after the remount"

void_install_snapshot_support
block=$(vm_ok "sed -n '/^# BEGIN limen kernels\$/,/^# END limen kernels\$/p' /boot/EFI/limine/limine.conf")
assert_eq "$(void_expected_block "$V")" "$block" "the kernels block of limine.conf on the shortname=lower ESP"

N=$(vm_ok "snapper -c root create -p -d test")
entry=$(void_snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry on the shortname=lower ESP"
title=${entry%%$'\n'*}

vm_run "limen sync"
assert_eq 0 "$VM_STATUS" "the status of limen sync on the shortname=lower ESP"
list=$(vm_ok "limen list")
row=$(grep -m 1 "^  $N  " <<<"$list") || fail "limen list has no row for snapshot $N on the shortname=lower ESP"
assert_contains "$row" "   kernel $V" "the ESP record of snapshot $N in limen list on the shortname=lower ESP"

void_set_default_entry "$title"
vm_reboot || fail "the entry of snapshot $N did not boot from the shortname=lower ESP, the console ends with:"$'\n'"$(console_tail)"
assert_eq overlay "$(vm_ok "findmnt -no FSTYPE /")" "the file system type of / in a boot of snapshot $N from the shortname=lower ESP"
