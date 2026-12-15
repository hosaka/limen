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
    echo "/Void Linux (other kernels)"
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
  void_set_default_path "Void Linux (other kernels)/$2" || return
  vm_reboot || fail "the entry of kernel $2 did not boot, the console ends with:"$'\n'"$(console_tail)" || return
  vm_ok "uname -r" || return
  assert_eq "$2" "$VM_STDOUT" "the kernel booted from the other kernels entry" || return
  void_clear_default_entry || return
  void_remove linux6.18 || return
  vm_ok "vkpurge rm $1" || return
  for path in "/boot/vmlinuz-$1" "/boot/initramfs-$1.img" "/usr/lib/modules/$1"; do
    vm_run "test -e $path" || return
    assert_eq 1 "$VM_STATUS" "the status of 'test -e $path' after removing linux6.18" || return
  done
}

# void_secure_boot_setup: from the firmware's setup mode, makes and enrolls Secure Boot keys, then sets Limine and
# limen up as limen's README says. Secure Boot is on from the next boot.
void_secure_boot_setup() {
  local conf=/boot/EFI/limine/limine.conf binary=/boot/EFI/limine/BOOTX64.EFI synced
  vm_ok "sbctl create-keys && sbctl enroll-keys -m" || return
  # Enrolling changes bytes that the signature covers, so the binary is signed after it.
  vm_ok "limine enroll-config $binary \$(b2sum $conf | cut -d ' ' -f 1) &&
    sbctl sign -s $binary" || return
  vm_ok "echo 'secure_boot = yes' >>/etc/limen.conf" || return
  synced=$(vm_ok "limen sync") || return
  assert_contains "$synced" "limen: enrolled limine.conf in $binary and signed it" \
    "the output of limen sync after the Secure Boot setup"
}

# void_efi_variable <name>: the last byte of the EFI global variable, which holds the value of SecureBoot and
# SetupMode after the four bytes of the variable's attributes.
void_efi_variable() {
  local bytes values
  bytes=$(vm_ok "od -An -v -tu1 /sys/firmware/efi/efivars/$1-8be4df61-93ca-11d2-aa0d-00e098032b8c") || return
  read -ra values <<<"${bytes//$'\n'/ }"
  [ "${#values[@]}" -gt 0 ] || fail "the EFI variable $1 is empty" || return
  echo "${values[-1]}"
}

# Limine enforces Secure Boot only outside setup mode, so SecureBoot alone does not say it is active.
void_secure_boot_active() {
  local secure_boot setup_mode
  secure_boot=$(void_efi_variable SecureBoot) || return
  setup_mode=$(void_efi_variable SetupMode) || return
  [ "$secure_boot" = 1 ] && [ "$setup_mode" = 0 ] ||
    fail "Secure Boot is not active: SecureBoot is $secure_boot and SetupMode is $setup_mode"
}

# The BLAKE2b digest of every file on the ESP, with its path.
void_esp_digests() {
  vm_ok "cd /boot && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 b2sum"
}

# The lines of limen's kernels block in limine.conf.
void_kernels_block() {
  local text
  text=$(vm_ok "cat /boot/EFI/limine/limine.conf") || return
  sed -n '/^# BEGIN limen kernels$/,/^# END limen kernels$/p' <<<"$text"
}

# void_path_digest <option>: the hash suffix of the option's first path in the entry lines on stdin, as in
# `module_path: boot():/limen/store/<name>#<digest>`, or nothing for a path without one.
void_path_digest() {
  awk -v option="$1:" '$1 == option { at = index($2, "#"); if (at) print substr($2, at + 1); exit }'
}

# void_vary_initramfs: makes the next initramfs differ from the last, through a file that dracut includes.
void_vary_initramfs() {
  vm_ok "echo 'install_items+=\" /etc/limen-test-marker \"' >/etc/dracut.conf.d/90-limen-test.conf &&
    date +%s%N >/etc/limen-test-marker"
}
