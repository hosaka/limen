#!/bin/bash
# Runs as root in an Arch container, builds the packages from the filled PKGBUILD in <dir> and checks them.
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
  errors=$(grep ' E: ' <<<"$output" |
    grep -vF "Split PKGBUILD needs additional makedepends ['dracut', 'limine', 'mkinitcpio']" || :)
  [ -z "$errors" ] || error "namcap found errors in $*:"$'\n'"$errors"
}

aur_require_container
aur_prepare

pkgver=$(aur_field "$dir/PKGBUILD" pkgver)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$dir/PKGBUILD" "$dir/limen.install" "$dir/limen-dracut.hook" "$dir/LICENSE" "$dir/limen-$pkgver.tar.gz" "$work"
chown -R builder: "$work"
cd "$work"

# The W: lines that stay, none of them is a defect of the packages:
# - lacks FULL RELRO and lacks PIE: Zig links limen as a static non-PIE executable
# - is unstripped: namcap looks for a .symtab, and makepkg strips a static executable with STRIP_STATIC, which moves
#   the .debug_* sections into limen-debug and keeps the symbol table.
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
limen-dracut usr/lib/dracut/dracut.conf.d/limen.conf 644 dist/dracut/limen.conf
limen-dracut usr/share/libalpm/hooks/90-limen-dracut.hook 644 -"
for doc in "$source_tree"/docs/*.md; do
  name=${doc##*/}
  table+=$'\n'"limen usr/share/doc/limen/docs/$name 644 docs/$name"
done

for package in limen limen-mkinitcpio limen-dracut; do
  mkdir "$work/extract-$package"
  bsdtar -xpf "${archive[$package]}" -C "$work/extract-$package"
  expected=$(awk -v p="$package" '$1 == p { print $2, $3 }' <<<"$table" | sort)
  found=$(cd "$work/extract-$package" && find . ! -type d -printf '%P %m\n' |
    grep -vE '^\.(PKGINFO|BUILDINFO|MTREE|INSTALL) ' | sort)
  if ! diff=$(diff <(printf '%s\n' "$expected") <(printf '%s\n' "$found")); then
    printf '%s\n' "$diff" >&2
    error "$package holds other files than expected, see the diff above (< expected, > found)"
  fi
done

while read -r package path _ source; do
  [ "$source" != - ] || continue
  cmp -s "$source_tree/$source" "$work/extract-$package/$path" ||
    error "$package: $path differs from $source"
done <<<"$table"

cmp -s "$work/limen-dracut.hook" "$work/extract-limen-dracut/usr/share/libalpm/hooks/90-limen-dracut.hook" ||
  error "limen-dracut: the hook differs from limen-dracut.hook"

shipped=$(awk '$4 != "-" { print $4 }' <<<"$table")
while IFS= read -r file; do
  grep -qxF "$file" <<<"$shipped" || error "$file is in no package"
done < <(cd "$source_tree" && find dist/arch dist/snapper dist/dracut dist/limen.conf ! -type d | sort)

success "the packages build and hold the right files"

img=/boot/initramfs-linux.img
generator=mkinitcpio

# The listing is read whole, since grep -q closing the pipe early makes the lister fail under pipefail.
has_overlay() {
  local listing
  if [ "$generator" = mkinitcpio ]; then
    listing=$(lsinitcpio "$img") || error "lsinitcpio could not read $img"
    grep -qx usr/lib/systemd/systemd-volatile-root <<<"$listing"
  else
    listing=$(lsinitrd -m "$img") || error "lsinitrd could not read $img"
    grep -qx overlayfs <<<"$listing"
  fi
}

assert_overlay() {
  [ -f "$img" ] || error "$img does not exist $1"
  has_overlay || error "$img built by $generator has no overlay $1"
}

assert_no_overlay() {
  [ -f "$img" ] || error "$img does not exist $1"
  ! has_overlay || error "$img built by $generator has the overlay $1"
}

assert_backup() {
  local listing
  listing=$(pacman -Qii "$1")
  grep -qE "(:|[[:space:]])/$2 \[unmodified\]$" <<<"$listing" ||
    error "$1 does not list /$2 as an unmodified backup file: $(grep 'Backup Files' <<<"$listing" || :)"
}

info "installing limen alone"
assert_no_overlay "before limen is installed"
before=$(sha256sum "$img")
pacman -U --noconfirm "${archive[limen]}"
version=$(limen --version)
[ "$version" = "limen $pkgver" ] || error "limen --version printed '$version', expected 'limen $pkgver'"
installed_conflicts=$(pacman -Qi limen | sed -n 's/^Conflicts With *: *//p' | tr -s ' ')
expected_conflicts="limine-entry-tool limine-mkinitcpio-hook limine-dracut-support limine-snapper-sync limine-snapper-sync-git limine-snapper-cli"
[ "$installed_conflicts" = "$expected_conflicts" ] || error "limen conflicts with '$installed_conflicts', expected '$expected_conflicts'"
assert_backup limen etc/limen.conf
[ "$(sha256sum "$img")" = "$before" ] || error "limen alone changed $img"

info "installing limen-mkinitcpio"
pacman -U --noconfirm "${archive["limen-mkinitcpio"]}"
assert_overlay "after limen-mkinitcpio is installed"
assert_backup limen-mkinitcpio etc/mkinitcpio.conf.d/limen.conf

info "removing limen-mkinitcpio"
pacman -R --noconfirm limen-mkinitcpio
assert_no_overlay "after limen-mkinitcpio is removed"

# linux needs an initramfs, which dracut provides as well, so mkinitcpio can go once dracut is in.
info "switching to dracut"
generator=dracut
pacman -S --noconfirm --needed dracut
pacman -R --noconfirm mkinitcpio

# Arch's dracut hook script rebuilds only for a kernel's pkgbase line, which is what a kernel upgrade gives it.
run_arch_dracut_script() {
  rm -f "$img"
  printf '%s\n' /usr/lib/modules/*/pkgbase | sed 's|^/||' | /usr/share/libalpm/scripts/dracut-install
}

run_arch_dracut_script
assert_no_overlay "after dracut built it without limen-dracut"
rm -f "$img"

info "installing limen-dracut"
pacman -U --noconfirm "${archive["limen-dracut"]}"
assert_overlay "after limen-dracut is installed"

info "removing limen-dracut"
before=$(sha256sum "$img")
pacman -R --noconfirm limen-dracut
# The hook leaves with the package, and the leftover overlayfs module does nothing without rd.overlay. If Arch's
# script ever rebuilds for a changed snippet, this fails and the docs need updating.
[ "$(sha256sum "$img")" = "$before" ] || error "removing limen-dracut rebuilt $img"

success "the packages install and rebuild the initramfs"
