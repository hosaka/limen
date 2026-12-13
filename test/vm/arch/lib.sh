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
  vm_ok "install -D -m 644 /root/limen-dist/arch/hooks/95-limen.hook /etc/pacman.d/hooks/95-limen.hook"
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

# arch_after_init <cmdline>
arch_after_init() {
  local text before
  read_all text || return
  # With a newline in front, the first line too starts after a newline.
  text=$'\n'$text
  [[ $text == *$'\n/'* ]] || {
    fail "no entry to insert the limen lines above"
    return
  }
  before=${text%%$'\n'/*}$'\n'
  local lead=${before#$'\n'}
  # Like init, no blank line is added after one already there. Lines of only spaces are not counted as blank.
  [[ $before == $'\n' || $before == *$'\n\n' ]] || lead+=$'\n'
  printf '%s%s\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n%s' "$lead" "\${CMDLINE}=$1" "${text#"$before"}"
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
