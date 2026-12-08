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

# void_block <begin> <end>
void_block() {
  local conf
  conf=$(vm_ok "cat /boot/EFI/limine/limine.conf") || return
  begin=$1 end=$2 awk '
    $0 == ENVIRON["begin"] { inside = 1 }
    inside { print }
    $0 == ENVIRON["end"] { inside = 0 }' <<<"$conf"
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

void_strip_block() {
  sed '/^# BEGIN limen kernels$/,/^# END limen kernels$/d'
}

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
  printf '%s%s\n# BEGIN limen kernels\n# END limen kernels\n\n%s' "${before#$'\n'}" "\${CMDLINE}=$1" "${text#"$before"}"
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
