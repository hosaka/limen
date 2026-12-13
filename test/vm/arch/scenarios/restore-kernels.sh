#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)
U=$(arch_repo_version linux)
[ "$V" != "$U" ] || fail "the local repository's linux is at $U, the installed one's version" || exit 1
conf=/boot/EFI/limine/limine.conf
esp_files="$conf /boot/vmlinuz-linux /boot/initramfs-linux.img"

arch_install_snapshot_support
N=$(arch_create_snapshot restore)
arch_install_local linux
arch_assert_hook_clean

before=$(vm_ok "b2sum $esp_files")
vm_run "limen restore-kernels $N"
assert_eq 1 "$VM_STATUS" "the status of limen restore-kernels $N in a normal boot"
assert_eq "limen: restore-kernels runs in a snapshot boot, to roll back from this boot run 'limen rollback $N', nothing was changed" \
  "$VM_STDERR" "the errors of limen restore-kernels $N in a normal boot"
after=$(vm_ok "b2sum $esp_files")
assert_eq "$before" "$after" "limine.conf and the kernel files after limen restore-kernels $N in a normal boot"

arch_boot_snapshot "$N"
arch_assert_snapshot_root "$N"

before=$(vm_ok "b2sum $esp_files")
vm_run "limen restore-kernels $N"
assert_eq 1 "$VM_STATUS" "the status of limen restore-kernels $N in a boot of snapshot $N"
assert_eq "limen: /boot/vmlinuz-linux differs from snapshot $N's, re-run with --force to replace it, nothing was changed" \
  "$VM_STDERR" "the errors of limen restore-kernels $N in a boot of snapshot $N"
after=$(vm_ok "b2sum $esp_files")
assert_eq "$before" "$after" "limine.conf and the kernel files after limen restore-kernels $N in a boot of snapshot $N"

vm_copy_out "$conf" "$RUN_DIR/before-force.conf"
arch_fill_block linux "$V" <"$RUN_DIR/before-force.conf" >"$RUN_DIR/expected-restored.conf"
restored=$(vm_ok "limen restore-kernels --force $N")
assert_eq "limen: restored /boot/vmlinuz-linux and /boot/initramfs-linux.img from snapshot $N
limen: kernel $V is the default, no other kernels
limen: $conf updated, previous version in limine.conf.old" "$restored" "the output of limen restore-kernels --force $N"
record=$(vm_ok "cat /boot/limen/records/$N")
for pair in "vmlinuz /boot/vmlinuz-linux" "initramfs /boot/initramfs-linux.img"; do
  read -r kind path <<<"$pair"
  vm_ok "b2sum $path"
  assert_eq "$(awk -v kind="$kind" '$1 == kind { print $2 }' <<<"$record")" "${VM_STDOUT%% *}" \
    "the digest of $path after limen restore-kernels --force $N"
done
assert_eq "$V" "$(arch_header_version /boot/vmlinuz-linux)" \
  "the kernel version in the header of /boot/vmlinuz-linux after limen restore-kernels --force $N"
vm_copy_out "$conf" "$RUN_DIR/restored.conf"
assert_files_eq "$RUN_DIR/expected-restored.conf" "$RUN_DIR/restored.conf" \
  "limine.conf after limen restore-kernels --force $N"
