#!/bin/bash
# Runs as root on Arch, builds the packages from the filled PKGBUILD in <dir> and checks them.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=packaging/aur/lib.sh
. "$here/lib.sh"

[ $# -eq 1 ] || error "usage: check.sh <dir>"
dir=$(cd "$1" && pwd)

namcap_clean() {
  local output
  output=$(namcap "$@")
  [ -z "$output" ] || printf '%s\n' "$output" >&2
  # makepkg checks only the top-level depends and the package functions need none of the split packages' depends.
  # Naming the generators as makedepends would install both on every build and rebuild the user's initramfs.
  local errors
  errors=$(grep ' E: ' <<<"$output" | grep -v 'Split PKGBUILD needs additional makedepends' || :)
  [ -z "$errors" ] || fail "namcap found errors in $*" || return
}

aur_prepare

pkgver=$(aur_field "$dir/PKGBUILD" pkgver)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$dir/PKGBUILD" "$dir/limen.install" "$dir/LICENSE" "$dir/limen-$pkgver.tar.gz" "$work"
chown -R builder: "$work"
cd "$work"

# The W: lines that stay, none of them is a defect of the packages:
# - lacks FULL RELRO and lacks PIE: Zig links limen as a static non-PIE executable
# - is unstripped: namcap looks for a .symtab, and makepkg strips a static executable with STRIP_STATIC, which removes
#   the .debug_* sections into limen-debug but keeps the symbol table. The packaged binary is stripped as usual.
# - 'sh' and 'bash' are uninstalled dependencies: they are in base, which every Arch install has
# - dependency included but may not be needed: namcap does not see that the hooks, the plugin and the configuration
#   files use limen, limine, mkinitcpio and dracut
# - no ELF files and not an "any" package: limen-mkinitcpio and limen-dracut hold only configuration
info "checking the PKGBUILD"
namcap_clean PKGBUILD

info "building the packages"
runuser -u builder -- makepkg --noconfirm

runuser -u builder -- makepkg --printsrcinfo >"$dir/.SRCINFO"

declare -A archive
while IFS= read -r path; do
  name=${path##*/}
  case $name in
    limen-debug-*) ;;
    limen-mkinitcpio-*) archive["limen-mkinitcpio"]=$path ;;
    limen-dracut-*) archive["limen-dracut"]=$path ;;
    limen-*) archive["limen"]=$path ;;
  esac
done < <(runuser -u builder -- makepkg --packagelist)
for package in limen limen-mkinitcpio limen-dracut; do
  [ -n "${archive[$package]:-}" ] || error "makepkg did not list a $package package"
done

for package in limen limen-mkinitcpio limen-dracut; do
  info "checking $package"
  namcap_clean "${archive[$package]}"
done

source_tree=$work/src/limen
table="limen usr/bin/limen 755 -
limen usr/share/libalpm/hooks/00-limen-guard.hook 644 dist/arch/hooks/00-limen-guard.hook
limen usr/share/libalpm/hooks/95-limen.hook 644 dist/arch/hooks/95-limen.hook
limen usr/lib/snapper/plugins/50-limen 755 dist/snapper/plugins/50-limen
limen etc/limen.conf 644 dist/limen.conf
limen usr/share/doc/limen/README.md 644 README.md
limen-mkinitcpio usr/lib/initcpio/install/limen-overlay 644 dist/arch/initcpio/install/limen-overlay
limen-mkinitcpio etc/mkinitcpio.conf.d/limen.conf 644 dist/arch/mkinitcpio.conf.d/limen.conf
limen-dracut usr/lib/dracut/dracut.conf.d/limen.conf 644 dist/dracut/limen.conf"
for doc in "$source_tree"/docs/*.md; do
  name=${doc##*/}
  table+=$'\n'"limen usr/share/doc/limen/docs/$name 644 docs/$name"
done

for package in limen limen-mkinitcpio limen-dracut; do
  mkdir "$work/extract-$package"
  bsdtar -xpf "${archive[$package]}" -C "$work/extract-$package"
  expected=$(awk -v p="$package" '$1 == p { print $2, $3 }' <<<"$table" | sort)
  found=$(cd "$work/extract-$package" && find . -type f -printf '%P %m\n' |
    grep -vE '^\.(PKGINFO|BUILDINFO|MTREE|INSTALL) ' | sort)
  if ! diff=$(diff <(printf '%s\n' "$expected") <(printf '%s\n' "$found")); then
    printf '%s\n' "$diff" >&2
    fail "$package holds other files than expected, see the diff above (< expected, > found)" || exit
  fi
done

while read -r package path _ source; do
  [ "$source" != - ] || continue
  cmp -s "$source_tree/$source" "$work/extract-$package/$path" ||
    fail "$package: $path differs from $source" || exit
done <<<"$table"

shipped=$(awk '$4 != "-" { print $4 }' <<<"$table")
while IFS= read -r file; do
  grep -qxF "$file" <<<"$shipped" || fail "$file is in no package" || exit
done < <(cd "$source_tree" && find dist/arch dist/snapper dist/dracut dist/limen.conf -type f | sort)

success "the packages build and hold the right files"
