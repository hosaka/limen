#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)

vm_ok "install -D -m 644 /root/limen-dist/dracut/limen.conf /etc/dracut.conf.d/limen.conf"
# Linux depends on the virtual initramfs, which dracut provides as well, so mkinitcpio can go once dracut is in.
arch_install_local dracut
arch_remove mkinitcpio
# Without mkinitcpio's file, only dracut can have built the one the snapshot captures.
vm_ok "rm -f /boot/initramfs-linux.img"
arch_reinstall linux
listing=$(vm_ok "lsinitrd /boot/initramfs-linux.img")
arch_assert_overlay_files /boot/initramfs-linux.img "$listing"
arch_install_snapper_plugin
arch_setup

N=$(arch_create_snapshot dracut)
arch_boot_snapshot "$N"
arch_assert_snapshot_boot "$N" "$V"
# Only dracut's initramfs runs dracut-*.service units, mkinitcpio's has no such units.
vm_ok "journalctl -b -o cat | grep -c dracut-cmdline.service"
