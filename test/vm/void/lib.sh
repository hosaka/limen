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
  local lead=${before#$'\n'}
  # Like init, no blank line is added after one already there. Lines of only spaces are not counted as blank.
  [[ $before == $'\n' || $before == *$'\n\n' ]] || lead+=$'\n'
  printf '%s%s\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n%s' "$lead" "\${CMDLINE}=$1" "${text#"$before"}"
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

# mount_field <mountinfo> <mount point> <field>: the field of the topmost mount at the mount point, counted from the
# start of the line or, when negative, from the end of the line.
mount_field() {
  awk -v point="$2" -v field="$3" '$5 == point { line = $0; n = field > 0 ? field : NF + 1 + field }
    END { if (line != "") { $0 = line; print $n } }' <<<"$1"
}

# void_assert_snapshot_root <number>: / is the overlay over the snapshot's subvolume, as in a boot of its entry.
void_assert_snapshot_root() {
  local mounts options lower
  mounts=$(vm_ok "cat /proc/self/mountinfo") || return
  assert_eq overlay "$(mount_field "$mounts" / -3)" "the file system type of / in a boot of snapshot $1" || return
  options=,$(mount_field "$mounts" / -1),
  lower=${options#*,lowerdir=}
  lower=${lower%%,*}
  [ -n "$lower" ] || fail "the overlay at / has no lowerdir option in a boot of snapshot $1" || return
  assert_eq "/@snapshots/$1/snapshot" "$(mount_field "$mounts" "$lower" 4)" \
    "the btrfs subvolume of the overlay's lower layer $lower in a boot of snapshot $1"
}

# The end of the guest's console as text: the firmware and Limine draw their screens with escape sequences and
# padding, which bury their messages, such as Limine's panic on a hash mismatch.
console_tail() {
  sed 's/\x1b\[[0-9;?=]*[A-Za-z]//g' "$RUN_DIR/serial.log" | LC_ALL=C tr -cd '[:print:]\n' | tr -s ' ' | tail -c 1000
}

# void_set_default_path <path>: makes the entry at this Limine entry path the one Limine boots. Limine names a
# sub-entry by the titles of its directory and itself, as in `Void Linux snapshots/<title>`, and global options
# precede every entry.
void_set_default_path() {
  vm_ok "{ printf 'default_entry: %s\\n' $(printf %q "$1") && cat /boot/EFI/limine/limine.conf; } >/root/limine.conf.new &&
    cat /root/limine.conf.new >/boot/EFI/limine/limine.conf"
}

# void_set_default_entry <title>: makes the snapshot entry with this title the one Limine boots.
void_set_default_entry() {
  local name=${1#//}
  [[ $name != */* ]] || fail "the title '$1' contains a slash, which Limine's entry path cannot name" || return
  void_set_default_path "Void Linux snapshots/$name"
}

void_clear_default_entry() {
  vm_ok "sed -i '/^default_entry: /d' /boot/EFI/limine/limine.conf"
}

# void_replace_kernel <version> <older>: the live system moves from linux6.18, at <version>, to linux6.12 of the local
# repository, at <older>. Kernel <version> leaves the ESP and its modules leave /, so a snapshot taken before keeps
# the only copy of them.
void_replace_kernel() {
  local path
  void_install_local linux6.12 || return
  void_set_default_path "Void Linux (older kernels)/$2" || return
  vm_reboot || fail "the entry of kernel $2 did not boot, the console ends with:"$'\n'"$(console_tail)" || return
  vm_ok "uname -r" || return
  assert_eq "$2" "$VM_STDOUT" "the kernel booted from the older kernels entry" || return
  void_clear_default_entry || return
  void_remove linux6.18 || return
  vm_ok "vkpurge rm $1" || return
  for path in "/boot/vmlinuz-$1" "/boot/initramfs-$1.img" "/usr/lib/modules/$1"; do
    vm_run "test -e $path" || return
    assert_eq 1 "$VM_STATUS" "the status of 'test -e $path' after removing linux6.18" || return
  done
}
