#!/bin/bash
# Sourced after test/vm/lib.sh by the Void image's scenarios.
set -euo pipefail

void_local_repo=/opt/limen-test/repo

void_kernel_version() {
  local pkgver
  pkgver=$(vm_ok "xbps-query -p pkgver $1") || return
  echo "${pkgver#"$1"-}"
}

void_repo_version() {
  local pkgver
  pkgver=$(vm_ok "xbps-query -i --repository=$void_local_repo -p pkgver $1") || return
  echo "${pkgver#"$1"-}"
}

void_install_hook() {
  vm_ok "install -D -m 755 /root/limen-dist/void/kernel.d/post-install/60-limen /etc/kernel.d/post-install/60-limen &&
    mkdir -p /etc/kernel.d/post-remove &&
    ln -s ../post-install/60-limen /etc/kernel.d/post-remove/60-limen"
}

void_install_local() {
  vm_ok "xbps-install -y -i -R $void_local_repo $1"
}

void_remove() {
  vm_ok "xbps-remove -y $1"
}

void_kernel_entry_body() {
  echo "    protocol: linux"
  echo "    path: boot():/vmlinuz-$1"
  echo "    module_path: boot():/initramfs-$1.img"
  echo "    cmdline: \${CMDLINE}"
}

# void_expected_block <version> [<older>...]
void_expected_block() {
  local version
  echo "# BEGIN limen kernels"
  echo "/Void Linux"
  echo "    comment: kernel $1"
  void_kernel_entry_body "$1"
  shift
  if [ $# -gt 0 ]; then
    echo "/Void Linux (older kernels)"
    for version in "$@"; do
      echo "//$version"
      void_kernel_entry_body "$version"
    done
  fi
  echo "# END limen kernels"
}

void_setup() {
  vm_ok "limen init" || return
  void_install_hook
}

# The reconfigure comes after init and the hook, so that the hook fills limen's blocks while dracut rebuilds the
# initramfs with the overlayfs module that snapshot entries boot with.
void_install_snapshot_support() {
  local version
  vm_ok "install -D -m 644 /root/limen-dist/dracut/limen.conf /etc/dracut.conf.d/limen.conf &&
    install -D -m 755 /root/limen-dist/snapper/plugins/50-limen /usr/lib/snapper/plugins/50-limen" || return
  void_setup || return
  vm_ok "xbps-reconfigure -f linux6.18" || return
  version=$(void_kernel_version linux6.18) || return
  vm_run "lsinitrd -m /boot/initramfs-$version.img | grep -qx overlayfs" || return
  [ "$VM_STATUS" -eq 0 ] || fail "dracut's overlayfs module is not in /boot/initramfs-$version.img"
}

# void_snapshot_entry <number>: the lines of the snapshot's entry in limine.conf, none if it has no entry.
void_snapshot_entry() {
  local text
  text=$(vm_ok "cat /boot/EFI/limine/limine.conf") || return
  awk -v title="//$1  " '
    index($0, title) == 1 { found = 1; print; next }
    found && /^(\/|# END limen snapshots$)/ { exit }
    found { print }' <<<"$text"
}

# The files limen keeps on the ESP: its records and store files.
void_limen_files() {
  vm_ok "find /boot/limen -type f | LC_ALL=C sort"
}

# The last line of the limen log, without its time.
void_last_log_line() {
  local line
  line=$(vm_ok "tail -n 1 /var/log/limen.log") || return
  echo "${line#* }"
}

void_strip_block() {
  sed '/^# BEGIN limen kernels$/,/^# END limen kernels$/d'
}

# The image has btrfs with /.snapshots, so init adds the snapshots pair too.
# void_after_init <cmdline>
void_after_init() {
  local text before
  read_all text || return
  # With a newline in front, the first line too starts after a newline.
  text=$'\n'$text
  [[ $text == *$'\n/'* ]] || {
    fail "no entry to insert the limen lines above"
    return
  }
  before=${text%%$'\n'/*}$'\n'
  printf '%s%s\n# BEGIN limen kernels\n# END limen kernels\n# BEGIN limen snapshots\n# END limen snapshots\n\n%s' "${before#$'\n'}" "\${CMDLINE}=$1" "${text#"$before"}"
}

# void_fill_block <version> [<older>...]
void_fill_block() {
  local text before
  read_all text || return
  # With a newline in front, the first line too starts after a newline.
  text=$'\n'$text
  [[ $text == *$'\n# BEGIN limen kernels'*$'\n# END limen kernels'* ]] || {
    fail "no limen kernels block to fill"
    return
  }
  before=${text%%$'\n# BEGIN limen kernels\n'*}$'\n'
  printf '%s%s%s' "${before#$'\n'}" "$(void_expected_block "$@")" "${text#*$'\n# END limen kernels'}"
}

# The end of the guest's console as text: the firmware and Limine draw their screens with escape sequences and
# padding, which bury their messages, such as Limine's panic on a hash mismatch.
console_tail() {
  sed 's/\x1b\[[0-9;?=]*[A-Za-z]//g' "$RUN_DIR/serial.log" | LC_ALL=C tr -cd '[:print:]\n' | tr -s ' ' | tail -c 1000
}

# void_set_default_entry <title>: makes the snapshot entry with this title the one Limine boots. Limine names a
# sub-entry by the titles of its directory and itself, and global options precede every entry.
void_set_default_entry() {
  local name=${1#//}
  [[ $name != */* ]] || fail "the title '$1' contains a slash, which Limine's entry path cannot name" || return
  vm_ok "{ printf 'default_entry: Void Linux snapshots/%s\\n' $(printf %q "$name") && cat /boot/EFI/limine/limine.conf; } >/root/limine.conf.new &&
    cat /root/limine.conf.new >/boot/EFI/limine/limine.conf"
}
