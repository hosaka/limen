#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
O=$(void_repo_version linux6.12)

store_file() {
  local prefix=$1 line
  line=$(grep -m 1 "^ *$prefix: boot():/limen/store/" <<<"$entry") || fail "the entry of snapshot $N has no $prefix line"
  line=/boot/${line#*boot():/}
  printf '%s\n' "${line%%#*}"
}

void_install_snapshot_support
N=$(vm_ok "snapper -c root create -p -d verify")
entry=$(void_snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry"
title=${entry%%$'\n'*}
vmlinuz=$(store_file path)
initramfs=$(store_file module_path)

vm_run "limen verify"
assert_eq 0 "$VM_STATUS" "the status of limen verify after capture: $VM_STDERR"
[[ $VM_STDOUT == *": no problems" ]] || fail "limen verify after capture does not end in ': no problems':"$'\n'"$VM_STDOUT"

# Limine checks the store file's hash when it loads it, so the byte has to change on the device. It is written through
# /dev/vda1 with O_DIRECT, and the file is read first, so the page cache still holds it as captured.
vm_ok "cat $initramfs >/dev/null"
vm_ok "filefrag -e -b512 $initramfs"
sector=$(awk -F'[ .:]+' '$2 == 0 && $3 == 0 { print $5; exit }' <<<"$VM_STDOUT")
[[ $sector =~ ^[0-9]+$ ]] || fail "filefrag could not map $initramfs:"$'\n'"$VM_STDOUT"
vm_ok "dd if=/dev/vda1 iflag=direct bs=512 skip=$sector count=1 of=/root/sector status=none &&
  byte=\$(od -An -tu1 -N1 /root/sector | tr -d ' ') &&
  printf \"\$(printf '\\\\%03o' \$(( (byte + 1) % 256 )))\" | dd of=/root/sector bs=1 count=1 conv=notrunc status=none &&
  dd if=/root/sector of=/dev/vda1 oflag=direct conv=notrunc bs=512 seek=$sector count=1 status=none"
record=$(vm_ok "cat /boot/limen/records/$N")
digest=$(awk '$1 == "initramfs" { print $2 }' <<<"$record")
vm_ok "b2sum $initramfs"
assert_eq "$digest" "${VM_STDOUT%% *}" "the digest of $initramfs read through the page cache"

vm_run "limen verify"
assert_eq 1 "$VM_STATUS" "the status of limen verify with a damaged store file"
assert_contains $'\n'"$VM_STDOUT"$'\n' \
  $'\n'"limen: $initramfs is damaged (initramfs of snapshot $N, kernel $V), /boot/initramfs-$V.img can restore it"$'\n' \
  "the output of limen verify with a damaged store file"

repaired=$(vm_ok "limen verify --repair")
assert_contains $'\n'"$repaired"$'\n' $'\n'"limen: restored $initramfs from /boot/initramfs-$V.img"$'\n' \
  "the output of limen verify --repair"
vm_run "limen verify"
assert_eq 0 "$VM_STATUS" "the status of limen verify after the repair: $VM_STDOUT"

void_set_default_entry "$title"
vm_reboot || fail "the entry of snapshot $N did not boot, the console ends with:"$'\n'"$(console_tail)"
void_assert_snapshot_root "$N"
vm_run "limen verify"
assert_eq 0 "$VM_STATUS" "the status of limen verify in a boot of snapshot $N: $VM_STDOUT"
vm_run "limen verify --repair"
assert_eq 1 "$VM_STATUS" "the status of limen verify --repair in a boot of snapshot $N"
assert_eq "limen: booted into snapshot $N, the ESP was not changed" "$VM_STDERR" \
  "the errors of limen verify --repair in a boot of snapshot $N"

void_clear_default_entry
vm_reboot || fail "the live system did not boot, the console ends with:"$'\n'"$(console_tail)"
void_install_local linux6.12
void_set_default_path "Void Linux (older kernels)/$O"
vm_reboot || fail "the entry of kernel $O did not boot, the console ends with:"$'\n'"$(console_tail)"
vm_ok "uname -r"
assert_eq "$O" "$VM_STDOUT" "the kernel booted from the older kernels entry"
void_clear_default_entry
void_remove linux6.18
vm_ok "vkpurge rm $V"
[ -n "$(void_snapshot_entry "$N")" ] || fail "snapshot $N has no entry after removing linux6.18"

vm_ok "truncate -s 4096 $vmlinuz"
repaired=$(vm_ok "limen verify --repair")
assert_contains $'\n'"$repaired"$'\n' $'\n'"limen: dropped the entry of snapshot $N: store file damaged"$'\n' \
  "the output of limen verify --repair without a source"
for path in "/boot/limen/records/$N" "$vmlinuz" "$initramfs"; do
  vm_run "test -e $path"
  assert_eq 1 "$VM_STATUS" "the status of 'test -e $path' after the repair dropped the entry"
done
vm_run "limen sync"
assert_eq 0 "$VM_STATUS" "the status of limen sync after the repair: $VM_STDERR"
[[ ${VM_STDOUT##*$'\n'} == *unchanged ]] || fail "limen sync after the repair changed something:"$'\n'"$VM_STDOUT"
[[ $VM_STDOUT != *dropped* && $VM_STDOUT != *removed* ]] || fail "limen sync after the repair dropped or removed something:"$'\n'"$VM_STDOUT"

empty="limen: /boot/initramfs-$O.img is empty, regenerate it"
vm_ok ": >/boot/initramfs-$O.img"
vm_run "limen verify"
assert_eq 1 "$VM_STATUS" "the status of limen verify with an empty initramfs"
assert_contains $'\n'"$VM_STDOUT"$'\n' $'\n'"$empty"$'\n' "the output of limen verify with an empty initramfs"
vm_run "limen verify --repair"
assert_eq 1 "$VM_STATUS" "the status of limen verify --repair with an empty initramfs"
assert_eq "$empty" "${VM_STDOUT##*$'\n'}" "the last line of limen verify --repair with an empty initramfs"
vm_ok "stat -c %s /boot/initramfs-$O.img"
assert_eq 0 "$VM_STDOUT" "the size of /boot/initramfs-$O.img after limen verify --repair"
