#!/bin/bash
set -euo pipefail

conf=/boot/limine.conf
package_efi=/usr/share/limine/BOOTX64.EFI
binaries="/boot/EFI/BOOT/BOOTX64.EFI /boot/EFI/limine/limine_x64.efi"

# An installed CachyOS that has had a kernel upgrade lacks them, so the README's reinstall has to write them.
vm_ok "rm -f /boot/vmlinuz-linux-cachyos* /boot/initramfs-linux-cachyos*.img /etc/mkinitcpio.d/linux-cachyos*.preset"
cachyos_readme_setup

# pacman prints a failed hook as an error line and still exits 0.
reinstall_errors=$(grep -i error <<<"${cachyos_reinstall_output:?}" || true)
assert_eq "" "$reinstall_errors" "the error lines of the kernels' reinstall"

vm_run "mkinitcpio -P 2>&1"
assert_eq 0 "$VM_STATUS" "the status of mkinitcpio -P: $VM_STDOUT"
errors=$(grep -e ERROR -e 'cannot be found' <<<"$VM_STDOUT" || true)
assert_eq "" "$errors" "the errors of mkinitcpio -P"

for file in vmlinuz-linux-cachyos initramfs-linux-cachyos.img vmlinuz-linux-cachyos-lts initramfs-linux-cachyos-lts.img; do
  vm_ok "test -f /boot/$file"
done

V=$(arch_kernel_version linux-cachyos)
L=$(arch_kernel_version linux-cachyos-lts)
block=$(vm_ok "sed -n '/^# BEGIN limen kernels\$/,/^# END limen kernels\$/p' $conf")
assert_eq "$(cachyos_kernels_block "$V" "$L")" "$block" "limine.conf's kernels block after limen sync"

# The installer's entries boot the same kernel with the same command line, so only a parameter that ${CMDLINE} alone
# has proves that the reboot went through limen's entry.
cmdline=$(vm_ok "sed -n 's/^\${CMDLINE}=//p' $conf")
[ -n "$cmdline" ] || fail "limine.conf has no \${CMDLINE} with a value"
vm_ok "sed -i 's/^\${CMDLINE}=.*/& limen.vmtest=1/' $conf"
vm_reboot || fail "limen's entry did not boot, the console ends with:"$'\n'"$(console_tail)"
vm_ok "uname -r"
assert_eq "$V" "$VM_STDOUT" "the kernel booted from limen's entry"
proc_cmdline=$(vm_ok "cat /proc/cmdline")
read -ra expected_words <<<"$cmdline limen.vmtest=1"
read -ra cmdline_words <<<"$proc_cmdline"
assert_eq "${expected_words[*]}" "${cmdline_words[*]}" "the command line of the boot from limen's entry"

# The snapshots of a snap-pac transaction come last, the latest pre with its post.
vm_ok "pacman -S --noconfirm limine"
arch_assert_hook_clean
snapshots=$(vm_ok "snapper -c root --csvout list --columns number,type,pre-number")
pre=$(awk -F , '$2 == "pre" { number = $1 } END { print number }' <<<"$snapshots")
[[ $pre =~ ^[0-9]+$ ]] || fail "no pre snapshot in: $snapshots"
post=$(awk -F , -v pre="$pre" '$2 == "post" && $3 == pre { print $1 }' <<<"$snapshots")
[[ $post =~ ^[0-9]+$ ]] || fail "no single post snapshot of pre snapshot $pre in: $snapshots"
for number in "$pre" "$post"; do
  [ -n "$(cachyos_snapshot_entry "$number")" ] || fail "snapshot $number of pacman's transaction has no entry"
done

vm_ok "for path in $binaries; do printf x >>\$path; done"
for path in $binaries; do
  vm_run "cmp $path $package_efi"
  assert_eq 1 "$VM_STATUS" "the status of cmp on $path before reinstalling limine"
done
log_lines=$(vm_ok "wc -l </var/log/limen.log")
vm_ok "pacman -S --noconfirm limine"
arch_assert_hook_clean
# snap-pac's pre snapshot runs limen's snapper plugin, which replaces the changed binaries before limen's pacman hook
# runs, so the update shows in limen's log and not in pacman's output.
updates=$(vm_ok "tail -n +$((log_lines + 1)) /var/log/limen.log | grep -c ', 2 EFI updated,' || true")
assert_eq 1 "$updates" "the runs of limen that updated both Limine binaries while reinstalling limine"
for path in $binaries; do
  vm_ok "cmp $path $package_efi"
done

# Last, as limen leaves the ESP alone in a snapshot boot.
N=$(arch_create_snapshot readme-setup)
cachyos_boot_snapshot "$N"
arch_assert_snapshot_boot "$N" "$V"
