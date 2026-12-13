#!/bin/bash
# Sourced after test/vm/lib.sh by the Arch image's scenarios.
set -euo pipefail

# The image's local repository alone, as the scenarios have no network.
arch_local_conf=/opt/limen-test/pacman.conf

# arch_vmlinuz_version: the kernel version, as uname -r prints it, from a kernel package's file list on stdin.
arch_vmlinuz_version() {
  local path
  path=$(grep -x '/usr/lib/modules/[^/]*/vmlinuz') || {
    fail "the file list has no /usr/lib/modules/<version>/vmlinuz"
    return
  }
  path=${path#/usr/lib/modules/}
  echo "${path%/vmlinuz}"
}

# arch_kernel_version <pkgbase>: the version, as uname -r prints it, of the installed kernel package.
arch_kernel_version() {
  local files
  files=$(vm_ok "pacman -Qlq $1") || return
  arch_vmlinuz_version <<<"$files"
}

# arch_repo_version <pkg>: the version, as uname -r prints it, of the kernel package in the local repository.
arch_repo_version() {
  local files
  files=$(vm_ok "package=\$(pacman -Sddp --config $arch_local_conf $1) && pacman -Qlpq \"\${package#file://}\"") ||
    return
  arch_vmlinuz_version <<<"$files"
}

arch_install_hook() {
  vm_ok "install -D -m 644 /root/limen-dist/arch/hooks/00-limen-guard.hook /etc/pacman.d/hooks/00-limen-guard.hook && install -D -m 644 /root/limen-dist/arch/hooks/95-limen.hook /etc/pacman.d/hooks/95-limen.hook"
}

# arch_install_local <pkg>...: installs the packages, or upgrades them, from the local repository.
arch_install_local() {
  vm_ok "pacman -S --noconfirm --config $arch_local_conf $*"
}

# arch_remove <pkg>...
arch_remove() {
  vm_ok "pacman -R --noconfirm $*"
}

# arch_reinstall <pkg>: installs the installed version of the package again, from pacman's cache. The image keeps
# the package of its linux there.
arch_reinstall() {
  vm_ok "pacman -U --noconfirm /var/cache/pacman/pkg/\$(pacman -Q $1 | tr ' ' -)-*.pkg.tar.zst"
}

# arch_assert_hook_clean: pacman exits 0 whatever a PostTransaction hook returns, so a failed hook shows only in the
# output of the transaction vm_ok ran last.
arch_assert_hook_clean() {
  [[ $VM_STDOUT$VM_STDERR != *"command failed to execute correctly"* ]] ||
    fail "a pacman hook failed: $VM_STDOUT $VM_STDERR"
}

# arch_hook_runs: how many kernel-hook runs limen's log holds.
arch_hook_runs() {
  vm_ok "grep -c ' kernel-hook: ' /var/log/limen.log 2>/dev/null || true"
}

# arch_snap_pac_on: the image's snap-pac takes no snapshot until this. Its ini is read by the hook script itself, so
# every later pacman run takes them, whatever environment it starts in.
arch_snap_pac_on() {
  vm_ok "printf '[root]\\nsnapshot = True\\n' >/etc/snap-pac.ini"
}

arch_setup() {
  vm_ok "limen init" || return
  vm_ok "limen sync" || return
  arch_install_hook
}

arch_kernel_entry_body() {
  echo "    protocol: linux"
  echo "    path: boot():/vmlinuz-$1"
  echo "    module_path: boot():/initramfs-$1.img"
  echo "    cmdline: \${CMDLINE}"
}

# arch_expected_block <pkgbase> <version> [<pkgbase> <version>]...: the default kernel, then the other kernels in
# their order in the menu.
arch_expected_block() {
  if [ $# -eq 0 ] || [ $(($# % 2)) -ne 0 ]; then
    fail "arch_expected_block takes pairs of a pkgbase and a version"
    return
  fi
  echo "# BEGIN limen kernels"
  echo "/Arch Linux"
  echo "    comment: kernel $2 ($1)"
  arch_kernel_entry_body "$1"
  shift 2
  if [ $# -gt 0 ]; then
    echo "/Arch Linux (other kernels)"
    while [ $# -gt 0 ]; do
      echo "//$1"
      echo "    comment: kernel $2"
      arch_kernel_entry_body "$1"
      shift 2
    done
  fi
  echo "# END limen kernels"
}

# arch_fill_block <pkgbase> <version> [<pkgbase> <version>]...
arch_fill_block() {
  local text before block
  read_all text || return
  block=$(arch_expected_block "$@") || return
  # With a newline in front, the first line too starts after a newline.
  text=$'\n'$text
  [[ $text == *$'\n# BEGIN limen kernels'*$'\n# END limen kernels'* ]] || {
    fail "no limen kernels block to fill"
    return
  }
  before=${text%%$'\n# BEGIN limen kernels\n'*}$'\n'
  printf '%s%s%s' "${before#$'\n'}" "$block" "${text#*$'\n# END limen kernels'}"
}

# arch_set_default_path <path>: makes the entry at this Limine entry path the one Limine boots. Limine names a
# sub-entry by the titles of its directory and itself, and global options precede every entry.
arch_set_default_path() {
  vm_ok "{ printf 'default_entry: %s\\n' $(printf %q "$1") && cat /boot/EFI/limine/limine.conf; } >/root/limine.conf.new &&
    cat /root/limine.conf.new >/boot/EFI/limine/limine.conf"
}

arch_clear_default_entry() {
  vm_ok "sed -i '/^default_entry: /d' /boot/EFI/limine/limine.conf"
}

arch_install_snapper_plugin() {
  vm_ok "install -D -m 755 /root/limen-dist/snapper/plugins/50-limen /usr/lib/snapper/plugins/50-limen"
}

# arch_assert_overlay_files <initramfs> <listing>: the initramfs has what a snapshot entry's overlay needs, systemd's
# volatile root with its unit and the overlay module. The listing is lsinitcpio's or lsinitrd's, which both end a
# line with the path.
arch_assert_overlay_files() {
  local paths pattern
  paths=$(awk '{ print $NF }' <<<"$2")
  for pattern in 'usr/lib/systemd/system/systemd-volatile-root\.service' 'usr/lib/systemd/systemd-volatile-root' \
    'usr/lib/modules/[^/]+/kernel/fs/overlayfs/overlay\.ko(\.[a-z]+)?'; do
    grep -Eqx "$pattern" <<<"$paths" || fail "$1 has no file matching $pattern" || return
  done
}

arch_install_snapshot_support() {
  local listing
  vm_ok "install -D -m 644 /root/limen-dist/arch/initcpio/install/limen-overlay /etc/initcpio/install/limen-overlay &&
    install -D -m 644 /root/limen-dist/arch/mkinitcpio.conf.d/limen.conf /etc/mkinitcpio.conf.d/limen.conf &&
    mkinitcpio -P" || return
  arch_install_snapper_plugin || return
  arch_setup || return
  listing=$(vm_ok "lsinitcpio /boot/initramfs-linux.img") || return
  arch_assert_overlay_files /boot/initramfs-linux.img "$listing"
}

# In a boot with systemd's volatile root, mountinfo shows the overlay at / but not the snapshot's btrfs mount below
# it, so only the files tell a snapshot from the live root. arch_create_snapshot leaves a different marker in each.
arch_snapshot_marker=/root/snapshot-marker

# arch_create_snapshot <description>: a snapper snapshot of /, whose number it prints.
arch_create_snapshot() {
  local number
  vm_ok "cat /proc/sys/kernel/random/uuid >$arch_snapshot_marker" || return
  number=$(vm_ok "snapper -c root create -p -d $(printf %q "$1")") || return
  vm_ok "echo live >$arch_snapshot_marker" || return
  echo "$number"
}

# arch_assert_snapshot_root <number>: / is systemd's volatile overlay over the files of the snapshot, which
# arch_create_snapshot took, as in a boot of its entry.
arch_assert_snapshot_root() {
  local mounts options expected actual
  mounts=$(vm_ok "cat /proc/self/mountinfo") || return
  assert_eq overlay "$(mount_field "$mounts" / -3)" "the file system type of / in a boot of snapshot $1" || return
  options=,$(mount_field "$mounts" / -1),
  assert_contains "$options" ",upperdir=/run/systemd/overlay-sysroot/upper," \
    "the options of the overlay at / in a boot of snapshot $1" || return
  expected=$(vm_ok "cat /.snapshots/$1/snapshot$arch_snapshot_marker") || return
  actual=$(vm_ok "cat $arch_snapshot_marker") || return
  assert_eq "$expected" "$actual" "$arch_snapshot_marker in a boot of snapshot $1"
}

# arch_set_default_entry <title>: makes the snapshot entry with this title the one Limine boots.
arch_set_default_entry() {
  local name=${1#//}
  [[ $name != */* ]] || fail "the title '$1' contains a slash, which Limine's entry path cannot name" || return
  arch_set_default_path "Arch Linux snapshots/$name"
}

# arch_boot_snapshot <number>: reboots into the snapshot's entry.
arch_boot_snapshot() {
  local entry
  entry=$(snapshot_entry "$1") || return
  [ -n "$entry" ] || fail "snapshot $1 has no entry" || return
  arch_set_default_entry "${entry%%$'\n'*}" || return
  vm_reboot || fail "the entry of snapshot $1 did not boot, the console ends with:"$'\n'"$(console_tail)"
}

# arch_assert_snapshot_boot <number> <kernel version>: the boot of the snapshot's entry runs as a whole system.
arch_assert_snapshot_boot() {
  local written list
  arch_assert_snapshot_root "$1" || return
  # sshd answers before the boot is over, and --wait reports the state once it is.
  vm_run "systemctl is-system-running --wait" || return
  assert_eq running "$VM_STDOUT" "the state of the system in a boot of snapshot $1" || return
  written=$(vm_ok "echo written >/limen-write-test && cat /limen-write-test") || return
  assert_eq written "$written" "a file written to / in a boot of snapshot $1" || return
  list=$(vm_ok "limen list") || return
  assert_eq "booted   snapshot $1 (kernel $2)" "${list%%$'\n'*}" "the first line of limen list in a boot of snapshot $1"
}
