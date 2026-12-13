#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)
U=$(arch_repo_version linux)
[ "$V" != "$U" ] || fail "the local repository's linux is at $U, the installed one's version" || exit 1
refusal="limen: kernel packages cannot change in a snapshot boot, they would replace the kernel the normal entry boots, boot that entry first"

arch_install_snapshot_support
N=$(arch_create_snapshot guard)
arch_boot_snapshot "$N"
arch_assert_snapshot_root "$N"

package_before=$(vm_ok "pacman -Q linux")
digest_before=$(vm_ok "b2sum /boot/vmlinuz-linux")
vm_run "pacman -S --noconfirm --config ${arch_local_conf:?} linux"
assert_eq 1 "$VM_STATUS" "the status of the linux upgrade in a boot of snapshot $N"
# pacman prints the output of its hooks on stdout.
assert_contains $'\n'"$VM_STDOUT"$'\n' $'\n'"$refusal"$'\n' "the output of the linux upgrade in a boot of snapshot $N"
package_after=$(vm_ok "pacman -Q linux")
assert_eq "$package_before" "$package_after" "the installed linux after the refused upgrade"
digest_after=$(vm_ok "b2sum /boot/vmlinuz-linux")
assert_eq "$digest_before" "$digest_after" "/boot/vmlinuz-linux after the refused upgrade"

# A transaction without a kernel package does not run the guard.
arch_install_local tree
vm_ok "pacman -Q tree"

arch_clear_default_entry
vm_reboot
mounts=$(vm_ok "cat /proc/self/mountinfo")
assert_eq btrfs "$(mount_field "$mounts" / -3)" "the file system type of / after the reboot into the normal entry"

# The guard lets a kernel package change when it cannot read limen's config, while the kernel hook after the
# transaction fails on it, which pacman reports without failing the transaction.
vm_ok "echo 'this is not a setting' >/etc/limen.conf"
arch_install_local linux
assert_contains "$VM_STDOUT" "Checking that the kernel packages may change..." \
  "the output of the linux upgrade with a broken /etc/limen.conf"
assert_contains "$VM_STDOUT" "limen: /etc/limen.conf:1: expected 'key = value'" \
  "the output of the linux upgrade with a broken /etc/limen.conf"
installed=$(arch_kernel_version linux)
assert_eq "$U" "$installed" "the installed version of linux after the upgrade with a broken /etc/limen.conf"
digest_after=$(vm_ok "b2sum /boot/vmlinuz-linux")
[ "$digest_before" != "$digest_after" ] ||
  fail "/boot/vmlinuz-linux did not change in the upgrade with a broken /etc/limen.conf" || exit 1
