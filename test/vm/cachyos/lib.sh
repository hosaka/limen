#!/bin/bash
# Sourced after test/vm/lib.sh by the CachyOS image's scenarios. CachyOS is set up like Arch, so the Arch image's
# helpers apply.
set -euo pipefail

# shellcheck source=test/vm/arch/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../arch/lib.sh"

cachyos_conf=/boot/limine.conf
# cachyos-hooks gives /etc/os-release this PRETTY_NAME, which titles limen's entries.
cachyos_title=CachyOS
# /root is the subvolume @root, which a snapshot of / does not contain.
# shellcheck disable=SC2034 # arch_create_snapshot and arch_assert_snapshot_root use it
arch_snapshot_marker=/etc/limen-snapshot-marker

# cachyos_install_snapshot_support: Arch's step for snapshot entries, on CachyOS's kernels.
cachyos_install_snapshot_support() {
  local listing
  vm_ok "install -D -m 644 /root/limen-dist/arch/initcpio/install/limen-overlay /etc/initcpio/install/limen-overlay &&
    install -D -m 644 /root/limen-dist/arch/mkinitcpio.conf.d/limen.conf /etc/mkinitcpio.conf.d/limen.conf &&
    mkinitcpio -P" || return
  arch_install_snapper_plugin || return
  listing=$(vm_ok "lsinitcpio /boot/initramfs-linux-cachyos.img") || return
  arch_assert_overlay_files /boot/initramfs-linux-cachyos.img "$listing"
}

# cachyos_readme_setup: the README's setup on CachyOS, its own commands verbatim without sudo, as the scenarios run as
# root. pacman takes its answers from stdin, which the harness's ssh leaves empty, so yes gives them.
cachyos_readme_setup() {
  vm_ok "systemctl disable --now limine-snapper-sync.service" || return
  vm_ok "rm /etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf" || return
  vm_ok "yes | pacman -R limine-snapper-sync limine-mkinitcpio-hook" || return
  arch_assert_hook_clean || return
  # The removal rebuilds the initramfs with Arch's hook, which fails while a drop-in names a hook that is gone.
  [[ $VM_STDOUT$VM_STDERR != *ERROR* ]] || fail "removing the packages printed an error: $VM_STDOUT $VM_STDERR" || return
  vm_ok "yes | pacman -S linux-cachyos linux-cachyos-lts" || return
  # shellcheck disable=SC2034 # readme-setup.sh checks it
  cachyos_reinstall_output=$VM_STDOUT$'\n'$VM_STDERR
  arch_move_snapshots_out || return
  arch_install_hook || return
  vm_ok "limen init" || return
  vm_ok "limen sync" || return
  vm_ok "sed -i -e '/^default_entry:/d' -e '/^remember_last_entry:/d' /boot/limine.conf" || return
  cachyos_install_snapshot_support || return
  arch_replace_nested_subvolumes
}

# cachyos_kernels_block <linux-cachyos version> <linux-cachyos-lts version>: the kernels block with both kernels, of
# which linux-cachyos is the newer.
cachyos_kernels_block() {
  echo "# BEGIN limen kernels"
  echo "/$cachyos_title"
  echo "    comment: kernel $1 (linux-cachyos)"
  arch_kernel_entry_body linux-cachyos
  echo "/$cachyos_title (other kernels)"
  echo "//linux-cachyos-lts"
  echo "    comment: kernel $2"
  arch_kernel_entry_body linux-cachyos-lts
  echo "# END limen kernels"
}

# cachyos_snapshot_entry <number>: the lines of the snapshot's entry in limine.conf, none if it has no entry.
cachyos_snapshot_entry() {
  local text
  text=$(vm_ok "cat $cachyos_conf") || return
  awk -v title="//$1  " '
    index($0, title) == 1 { found = 1; print; next }
    found && /^(\/|# END limen snapshots$)/ { exit }
    found { print }' <<<"$text"
}

# cachyos_boot_snapshot <number>: reboots into the snapshot's entry. Limine names a sub-entry by the titles of its
# directory and itself, and global options precede every entry.
cachyos_boot_snapshot() {
  local entry name
  entry=$(cachyos_snapshot_entry "$1") || return
  [ -n "$entry" ] || fail "snapshot $1 has no entry" || return
  name=${entry%%$'\n'*}
  name=${name#//}
  [[ $name != */* ]] || fail "the title '$name' contains a slash, which Limine's entry path cannot name" || return
  vm_ok "{ printf 'default_entry: %s\\n' $(printf %q "$cachyos_title snapshots/$name") && cat $cachyos_conf; } >/root/limine.conf.new &&
    cat /root/limine.conf.new >$cachyos_conf" || return
  vm_reboot || fail "the entry of snapshot $1 did not boot, the console ends with:"$'\n'"$(console_tail)"
}
