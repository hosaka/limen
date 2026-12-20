#!/bin/bash
# Prepares the AUR commit of the release in build.zig.zon, on the host as the user, and never pushes.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
# shellcheck source=packaging/aur/lib.sh
. "$here/lib.sh"

[ $# -eq 1 ] || error "usage: update.sh <clone of the AUR repository limen.git>"
clone=$(realpath "$1")
git -C "$clone" rev-parse --is-inside-work-tree >/dev/null 2>&1 || error "$clone is not a git work tree"

version=$(aur_version "$repo/build.zig.zon")
git -C "$repo" rev-parse -q --verify "refs/tags/v$version" >/dev/null ||
  error "the tag v$version is missing, fetch the tags first"

for key in user.name user.email; do
  git -C "$clone" config --local "$key" >/dev/null ||
    error "the clone has no local $key, set it up as described in .forgejo/README.md"
done

# The AUR builds only master.
[ "$(git -C "$clone" symbolic-ref --short HEAD)" = master ] ||
  error "the clone is not on master, which is the only branch the AUR takes"
[ -z "$(git -C "$clone" status --porcelain)" ] || error "the clone has uncommitted changes"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

zeros=$(printf '0%.0s' {1..64})
aur_fill "$here/PKGBUILD" "$version" 1 "$zeros" >"$work/PKGBUILD"
url=$(aur_source_url "$work/PKGBUILD")
info "downloading $url"
curl -fsSL -o "$work/limen-$version.tar.gz" "$url"
sha256=$(sha256sum "$work/limen-$version.tar.gz" | cut -d' ' -f1)

pkgrel=1
files=(limen.install limen-dracut.hook LICENSE)
if [ -f "$clone/PKGBUILD" ] && [ "$(aur_field "$clone/PKGBUILD" pkgver)" = "$version" ]; then
  current=$(aur_field "$clone/PKGBUILD" pkgrel)
  [[ $current =~ ^[0-9]+$ ]] || error "pkgrel '$current' in the clone's PKGBUILD is not a number, fix it first"
  aur_fill "$here/PKGBUILD" "$version" "$current" "$sha256" >"$work/PKGBUILD"
  same=1
  cmp -s "$work/PKGBUILD" "$clone/PKGBUILD" || same=0
  for file in "${files[@]}"; do
    cmp -s "$here/$file" "$clone/$file" || same=0
  done
  if [ "$same" -eq 1 ]; then
    success "$clone already has limen $version-$current"
    exit 0
  fi
  pkgrel=$((current + 1))
fi

aur_fill "$here/PKGBUILD" "$version" "$pkgrel" "$sha256" >"$work/PKGBUILD"
for file in "${files[@]}"; do
  cp "$here/$file" "$work/$file"
done
"$here/container.sh" check.sh "$work"
[ -s "$work/.SRCINFO" ] || error "the check wrote no .SRCINFO"

# The clone is touched only from here on, after the check passed.
cp "$work/PKGBUILD" "$work/.SRCINFO" "${files[@]/#/$work/}" "$clone"
git -C "$clone" add PKGBUILD .SRCINFO "${files[@]}"
git -C "$clone" commit -q -m "limen $version-$pkgrel"

git -C "$clone" show --stat >&2
info "review the commit, then push it: git -C $clone push origin master"
