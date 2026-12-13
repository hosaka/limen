#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)

arch_install_snapshot_support
N=$(arch_create_snapshot verify)
entry=$(snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry" || exit 1
line=$(grep -m 1 '^ *path: boot():/limen/store/' <<<"$entry") || fail "the entry of snapshot $N names no store kernel" || exit 1
store_vmlinuz=/boot/${line#*boot():/}
store_vmlinuz=${store_vmlinuz%%#*}
record=$(vm_ok "cat /boot/limen/records/$N")
digest=$(awk '$1 == "vmlinuz" { print $2 }' <<<"$record")

vm_ok "byte=\$(dd if=$store_vmlinuz bs=1 skip=4096 count=1 status=none | od -An -tu1 | tr -d ' ') &&
  printf \"\$(printf '\\\\%03o' \$(( (byte + 1) % 256 )))\" | dd of=$store_vmlinuz bs=1 seek=4096 count=1 conv=notrunc status=none &&
  sync"
vm_ok "b2sum $store_vmlinuz"
[ "${VM_STDOUT%% *}" != "$digest" ] || fail "changing a byte of $store_vmlinuz left its digest as it was" || exit 1

vm_run "limen verify"
assert_eq 1 "$VM_STATUS" "the status of limen verify with a damaged store kernel"
assert_contains $'\n'"$VM_STDOUT"$'\n' \
  $'\n'"limen: $store_vmlinuz is damaged (vmlinuz of snapshot $N, kernel $V), /boot/vmlinuz-linux can restore it"$'\n' \
  "the output of limen verify with a damaged store kernel"

repaired=$(vm_ok "limen verify --repair")
assert_contains $'\n'"$repaired"$'\n' $'\n'"limen: restored $store_vmlinuz from /boot/vmlinuz-linux"$'\n' \
  "the output of limen verify --repair"
vm_ok "b2sum $store_vmlinuz"
assert_eq "$digest" "${VM_STDOUT%% *}" "the digest of $store_vmlinuz after limen verify --repair"
vm_run "limen verify"
assert_eq 0 "$VM_STATUS" "the status of limen verify after the repair: $VM_STDOUT"
[[ $VM_STDOUT == *": no problems" ]] || fail "limen verify after the repair does not end in ': no problems':"$'\n'"$VM_STDOUT"

# Limine checks the hash of the store kernel when it loads it.
arch_boot_snapshot "$N"
arch_assert_snapshot_root "$N"
