#!/bin/bash
# The helpers of the AUR packaging scripts.
# shellcheck source=test/vm/log.sh
. "$(dirname "${BASH_SOURCE[0]}")/../../test/vm/log.sh"
tag=aur

aur_version() {
  local version
  version=$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' "$1")
  [ -n "$version" ] || fail "no version in $1" || return
  printf '%s\n' "$version"
}

# The result is built before anything is printed, so a failure prints nothing.
aur_fill() {
  local template=$1 pkgver=$2 pkgrel=$3 sha256=$4 placeholder content count
  content=$(<"$template")
  for placeholder in @PKGVER@ @PKGREL@ @SHA256@; do
    count=$(grep -oF "$placeholder" <<<"$content" | wc -l)
    [ "$count" -eq 1 ] || fail "$template has $count of $placeholder, expected 1" || return
  done
  content=${content//@PKGVER@/$pkgver}
  content=${content//@PKGREL@/$pkgrel}
  content=${content//@SHA256@/$sha256}
  printf '%s\n' "$content"
}

# Reads the line and never sources the file, since it also reads the AUR clone's PKGBUILD.
aur_field() {
  local lines
  lines=$(grep "^$2=" "$1" || :)
  [ "$(grep -c . <<<"$lines")" -eq 1 ] || fail "$1 does not have exactly one $2= line" || return
  printf '%s\n' "${lines#"$2"=}"
}

aur_source_url() {
  (
    # shellcheck source=packaging/aur/PKGBUILD
    . "$1"
    printf '%s\n' "${source[0]#*::}"
  )
}

aur_ssh_destination() {
  local rest
  [[ $1 =~ ^ssh://[^/@]+@[^/]+/ ]] || fail "$1 is not an ssh://user@host/path URL" || return
  rest=${1#ssh://}
  printf '%s\n' "${rest%%/*}"
}

aur_image() {
  local pattern='^ +image: docker\.io/library/archlinux:base-devel@sha256:[0-9a-f]+( |$)' lines image
  lines=$(grep -E "$pattern" "$1" || :)
  [ "$(grep -c . <<<"$lines")" -eq 1 ] || fail "$1 does not have exactly one pinned Arch image line" || return
  image=${lines#*image: }
  printf '%s\n' "${image%% *}"
}

aur_require_container() {
  [ -e /.dockerenv ] || [ -e /run/.containerenv ] ||
    { command -v systemd-detect-virt >/dev/null && systemd-detect-virt --container --quiet; } ||
    error "this replaces the system's initramfs generator, run it in a container: just aur test"
}

aur_prepare() {
  if [ -n "${ARCH_MIRROR_URL:-}" ]; then
    printf "Server = %s/\$repo/os/\$arch\n" "${ARCH_MIRROR_URL%/}" >/etc/pacman.d/mirrorlist
  fi
  pacman -Syu --noconfirm --needed git namcap zig linux mkinitcpio
  id builder >/dev/null 2>&1 || useradd -m builder
}
