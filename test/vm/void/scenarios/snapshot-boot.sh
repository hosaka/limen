#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)

# Every file on the ESP with its digest, except the initramfs: reconfiguring the kernel package rebuilds it, in a
# snapshot boot too, and that is dracut's doing, not limen's.
esp_digests() {
  vm_ok "find /boot -type f -exec b2sum {} + | awk '\$2 != \"/boot/initramfs-$V.img\"' | LC_ALL=C sort -k 2"
}

void_install_snapshot_support
N=$(vm_ok "snapper -c root create -p -d test")
entry=$(void_snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry"
title=${entry%%$'\n'*}
void_set_default_entry "$title"
esp_before=$(esp_digests)

vm_reboot || fail "the entry of snapshot $N did not boot, the console ends with:"$'\n'"$(console_tail)"
void_assert_snapshot_root "$N"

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
