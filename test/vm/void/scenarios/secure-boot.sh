#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
binary=/boot/EFI/limine/BOOTX64.EFI
enrolled="limen: enrolled limine.conf in $binary and signed it"

# boot_again <when>: reboots, and checks that the firmware enforces Secure Boot in the new boot.
boot_again() {
  vm_reboot || fail "no boot $1, the console ends with:"$'\n'"$(console_tail)" || return
  void_secure_boot_active
}

# sync_ms: runs limen sync, keeps its output in /root/sync.out and prints the milliseconds it took.
sync_ms() {
  vm_ok "start=\$(date +%s%N) && limen sync >/root/sync.out && echo \$(( (\$(date +%s%N) - start) / 1000000 ))"
}

void_install_snapshot_support
void_secure_boot_setup
boot_again "after the Secure Boot setup"

cold_ms=$(sync_ms)
before=$(void_esp_digests)
warm_ms=$(sync_ms)
assert_eq "limen: $conf unchanged" "$(vm_ok "tail -n 1 /root/sync.out")" "the last line of the second limen sync"
assert_eq "$before" "$(void_esp_digests)" "the digests of the ESP's files after the second limen sync"
image_bytes=$(vm_ok "stat -c %s /boot/vmlinuz-* /boot/initramfs-*.img | awk '{ n += \$1 } END { print n }'")
info "limen sync with secure_boot = yes and nothing to change took $cold_ms ms after a reboot and $warm_ms ms" \
  "right after, hashing $((image_bytes / 1048576)) MiB of kernels and initramfs images"

void_vary_initramfs
vm_ok "xbps-reconfigure -f linux6.18"
assert_contains "$VM_STDOUT$VM_STDERR" "$enrolled" "the output of the kernel hook"
boot_again "after the kernel hook"

void_vary_initramfs
booted=$(void_kernels_block | void_path_digest module_path)
vm_ok "cd / && /usr/libexec/xbps-triggers/initramfs-regenerate run post-install limen-test 1_1 no"
assert_eq "$booted" "$(void_kernels_block | void_path_digest module_path)" \
  "the initramfs digest in the kernels block after the initramfs-regenerate trigger"
rebuilt=$(vm_ok "b2sum /boot/initramfs-$V.img | cut -d ' ' -f 1")
[ "$rebuilt" != "$booted" ] || fail "the initramfs-regenerate trigger left /boot/initramfs-$V.img as it was"
# Limine checks the digest under Secure Boot, so this boot loads the store copy of the previous initramfs.
boot_again "on the previous initramfs after the initramfs-regenerate trigger"
vm_ok "limen sync"
assert_eq "$rebuilt" "$(void_kernels_block | void_path_digest module_path)" \
  "the initramfs digest in the kernels block after limen sync"
boot_again "on the rebuilt initramfs"

vm_ok "echo '# edited by hand' >>$conf"
synced=$(vm_ok "limen sync")
assert_contains "$synced" "$enrolled" "the output of limen sync after a hand edit"
assert_eq "limen: $conf unchanged" "${synced##*$'\n'}" "the last line of limen sync after a hand edit"
boot_again "after a hand edit and limen sync"

N=$(vm_ok "snapper -c root create -p -d secure-boot")
entry=$(snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry"
void_set_default_entry "${entry%%$'\n'*}"
synced=$(vm_ok "limen sync")
assert_contains "$synced" "$enrolled" "the output of limen sync after setting the default entry"
boot_again "into the entry of snapshot $N"
void_assert_snapshot_root "$N"

# A hand edit without a sync, which a snapshot boot would refuse anyway. The guest stays in Limine's panic, so the
# scenario reads the console instead of waiting for ssh, and stops QEMU itself because the guest cannot power off.
void_clear_default_entry
vm_probe reboot >/dev/null 2>&1 || true
deadline=$((SECONDS + 120))
until grep -qF "CHECKSUM MISMATCH FOR CONFIG FILE" <<<"$(console_tail)"; do
  [ "$SECONDS" -lt "$deadline" ] ||
    fail "Limine did not stop on the checksum of limine.conf within 120 s, the console ends with:"$'\n'"$(console_tail)"
  sleep 2
done
pid=$(vm_qemu_pid)
kill "$pid"
for _ in {1..30}; do
  vm_is_qemu "$pid" || break
  sleep 1
done
vm_is_qemu "$pid" && kill -9 "$pid"
true
