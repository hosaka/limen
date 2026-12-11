#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
standin_loader='\EFI\MICROSOFT\BOOT\BOOTMGFW.EFI'

# efi_value <name>: a value efibootmgr lists, such as BootCurrent.
efi_value() {
  local listing
  listing=$(vm_ok efibootmgr) || return
  sed -n "s/^$1: //p" <<<"$listing"
}

boot_numbers() {
  local listing
  listing=$(vm_ok efibootmgr) || return
  sed -n 's/^Boot\([0-9A-F]\{4\}\).*/\1/p' <<<"$listing"
}

partuuid() {
  local guid
  guid=$(vm_ok "lsblk -no PARTUUID $1") || return
  [ -n "$guid" ] || fail "lsblk lists no PARTUUID for $1" || return
  echo "$guid"
}

# standin_entry <label>: adds a firmware entry for the stand-in's boot manager, with the path in capitals as Windows
# writes it, at the end of BootOrder, and prints its number. --create-only keeps it out of BootOrder, where --create
# would put it first and make every later reboot start the stand-in.
standin_entry() {
  local before order after number
  before=$(boot_numbers) || return
  order=$(efi_value BootOrder) || return
  vm_ok "efibootmgr --create-only --disk /dev/vda --part 3 --label $(printf %q "$1") --loader '$standin_loader'" \
    >/dev/null || return
  after=$(boot_numbers) || return
  number=$(grep -vxF -f <(printf '%s\n' "$before") <<<"$after" || true)
  [[ $number =~ ^[0-9A-F]{4}$ ]] || fail "efibootmgr --create-only added not one entry for '$1' but '$number'" || return
  vm_ok "efibootmgr --bootorder $order,$number" >/dev/null || return
  echo "$number"
}

# scan [<arguments>]: runs limen scan, which must succeed, and leaves its output in VM_STDOUT and VM_STDERR.
scan() {
  vm_run "limen scan${1:+ $1}" || return
  assert_eq 0 "$VM_STATUS" "the status of limen scan${1:+ $1}: $VM_STDERR"
}

boot_manager_entry() {
  printf '/Windows Boot Manager\n    comment: firmware entry Boot%s\n    protocol: efi_boot_entry\n    entry: Windows Boot Manager' "$1"
}

# boot_pasted <entries> <what>: pastes the entries at the end of limine.conf, as a user would, reboots into them and
# checks that the stand-in came up.
boot_pasted() {
  local cmdline
  vm_ok "cat >>$conf <<'EOF'

$1
EOF" || return
  void_set_default_path "Windows Boot Manager" || return
  vm_reboot || fail "the stand-in did not boot from $2, the console ends with:"$'\n'"$(console_tail)" || return
  cmdline=$(vm_ok "cat /proc/cmdline") || return
  [[ $cmdline == *" limen.standin" ]] || fail "the kernel booted from $2 is not the stand-in's: '$cmdline'"
}

vm_ok "cp $conf /root/limine.conf.orig"
C=$(efi_value BootCurrent)
[[ $C =~ ^[0-9A-F]{4}$ ]] || fail "efibootmgr lists no BootCurrent: '$C'"

esp_guid=$(partuuid /dev/vda1)
standin_guid=$(partuuid /dev/vda3)
proc_cmdline=$(vm_ok "cat /proc/cmdline")
vm_ok "mkdir -p /mnt/standin && mount /dev/vda3 /mnt/standin && mkdir -p /mnt/standin/EFI/Microsoft/Boot &&
  cp /usr/share/limine/BOOTX64.EFI /mnt/standin/EFI/Microsoft/Boot/bootmgfw.efi"
vm_ok "cat >/mnt/standin/EFI/Microsoft/Boot/limine.conf <<'EOF'
timeout: 0
serial: yes

/Stand-in
    protocol: linux
    path: guid($esp_guid):/vmlinuz-$V
    module_path: guid($esp_guid):/initramfs-$V.img
    cmdline: $proc_cmdline limen.standin
EOF"
vm_ok "umount /mnt/standin"

S=$(standin_entry "Windows Boot Manager")
scan
assert_eq "$(boot_manager_entry "$S")" "$VM_STDOUT" "the output of limen scan"
assert_eq "" "$VM_STDERR" "the errors of limen scan"

boot_pasted "$VM_STDOUT" "limen scan's entry"
current=$(efi_value BootCurrent)
assert_eq "$S" "$current" "BootCurrent after booting limen scan's entry, which the firmware starts"
vm_ok "cp /root/limine.conf.orig $conf"
# In the stand-in's boot BootCurrent is the stand-in's entry, which scan leaves out as the booted one.
vm_reboot || fail "the VM did not boot back from the stand-in, the console ends with:"$'\n'"$(console_tail)"
current=$(efi_value BootCurrent)
assert_eq "$C" "$current" "BootCurrent after the reboot from the stand-in"

efi_entry="/Windows Boot Manager
    comment: firmware entry Boot$S
    protocol: efi
    path: guid($standin_guid):"
scan "--protocol efi"
assert_eq "$efi_entry/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI" "$VM_STDOUT" \
  "the output of limen scan --protocol efi with the stand-in not mounted"
assert_eq "limen: warning: the case of /EFI/MICROSOFT/BOOT/BOOTMGFW.EFI (Boot$S) was not checked, its partition is not mounted. Limine matches long names by case: mount the partition and scan again, or check the path by hand" \
  "$VM_STDERR" "the errors of limen scan --protocol efi with the stand-in not mounted"
vm_ok "mount /dev/vda3 /mnt/standin"
scan "--protocol efi"
assert_eq "$efi_entry/EFI/Microsoft/Boot/bootmgfw.efi" "$VM_STDOUT" \
  "the output of limen scan --protocol efi with the stand-in mounted"
assert_eq "" "$VM_STDERR" "the errors of limen scan --protocol efi with the stand-in mounted"

boot_pasted "$VM_STDOUT" "limen scan --protocol efi's entry"
current=$(efi_value BootCurrent)
assert_eq "$C" "$current" "BootCurrent after booting limen scan --protocol efi's entry, which Limine loads"
vm_ok "cp /root/limine.conf.orig $conf"

D=$(standin_entry "Windows Boot Manager")
I=$(standin_entry "Inactive Entry")
vm_ok "efibootmgr --bootnum $I --inactive" >/dev/null
expected=$(boot_manager_entry "$S")$'\n\n'$(boot_manager_entry "$D")
scan
assert_eq "$expected" "$VM_STDOUT" "the output of limen scan with a second and an inactive entry"
assert_eq "" "$VM_STDERR" "the errors of limen scan with a second and an inactive entry"
scan -v
assert_eq "$expected" "$VM_STDOUT" "the output of limen scan -v"
assert_contains $'\n'"$VM_STDERR"$'\n' $'\n'"limen: skipped Boot$C \"Void Linux\": this system booted through it"$'\n' \
  "the errors of limen scan -v"
assert_contains $'\n'"$VM_STDERR"$'\n' $'\n'"limen: skipped Boot$I \"Inactive Entry\": it is not active"$'\n' \
  "the errors of limen scan -v"

void_install_snapshot_support
N=$(vm_ok "snapper -c root create -p -d test")
entry=$(void_snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry"
void_set_default_entry "${entry%%$'\n'*}"
vm_reboot || fail "the entry of snapshot $N did not boot, the console ends with:"$'\n'"$(console_tail)"
void_assert_snapshot_root "$N"
scan
assert_eq "$expected" "$VM_STDOUT" "the output of limen scan in a boot of snapshot $N"
