#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf

# Every file on the ESP with its digest, except the initramfs: reconfiguring the kernel package rebuilds it, in a
# snapshot boot too, and that is dracut's doing, not limen's.
esp_digests() {
  vm_ok "find /boot -type f -exec b2sum {} + | awk '\$2 != \"/boot/initramfs-$V.img\"' | LC_ALL=C sort -k 2"
}

# The end of the guest's console as text: the firmware and Limine draw their screens with escape sequences and
# padding, which bury their messages, such as Limine's panic on a hash mismatch.
console_tail() {
  sed 's/\x1b\[[0-9;?=]*[A-Za-z]//g' "$RUN_DIR/serial.log" | LC_ALL=C tr -cd '[:print:]\n' | tr -s ' ' | tail -c 1000
}

# mount_field <mountinfo> <mount point> <field>: the field of the topmost mount at the mount point, counted from the
# start of the line or, when negative, from the end of the line.
mount_field() {
  awk -v point="$2" -v field="$3" '$5 == point { line = $0; n = field > 0 ? field : NF + 1 + field }
    END { if (line != "") { $0 = line; print $n } }' <<<"$1"
}

void_install_snapshot_support
N=$(vm_ok "snapper -c root create -p -d test")
entry=$(void_snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry"
title=${entry%%$'\n'*}
# Limine names a sub-entry by the titles of its directory and itself, and global options precede every entry.
vm_ok "sed -i '1i default_entry: Void Linux snapshots/${title#//}' $conf"
esp_before=$(esp_digests)

vm_reboot || fail "the entry of snapshot $N did not boot, the console ends with:"$'\n'"$(console_tail)"
mounts=$(vm_ok "cat /proc/self/mountinfo")
assert_eq overlay "$(mount_field "$mounts" / -3)" "the file system type of / in a boot of snapshot $N"
options=,$(mount_field "$mounts" / -1),
lower=${options#*,lowerdir=}
lower=${lower%%,*}
[ -n "$lower" ] || fail "the overlay at / has no lowerdir option in a boot of snapshot $N"
assert_eq "/@snapshots/$N/snapshot" "$(mount_field "$mounts" "$lower" 4)" \
  "the btrfs subvolume of the overlay's lower layer $lower in a boot of snapshot $N"

vm_run "limen sync"
assert_eq 1 "$VM_STATUS" "the status of limen sync in a boot of snapshot $N"
assert_eq "limen: booted into snapshot $N, the ESP was not changed" "$VM_STDERR" \
  "the errors of limen sync in a boot of snapshot $N"

vm_run "xbps-reconfigure -f linux6.18"
assert_eq 0 "$VM_STATUS" "the status of xbps-reconfigure in a boot of snapshot $N"
assert_contains $'\n'"$VM_STDERR"$'\n' $'\n'"limen: warning: booted into snapshot $N, the ESP was not changed"$'\n' \
  "the errors of xbps-reconfigure in a boot of snapshot $N"
log=$(void_last_log_line)
assert_eq "kernel-hook: booted into snapshot $N, the ESP was not changed" "$log" \
  "the log line of the kernel hook in a boot of snapshot $N"

list=$(vm_ok "limen list")
assert_eq "booted   snapshot $N (kernel $V)" "${list%%$'\n'*}" "the first line of limen list in a boot of snapshot $N"

esp_after=$(esp_digests)
assert_eq "$esp_before" "$esp_after" "the files on the ESP after limen ran in a boot of snapshot $N"
