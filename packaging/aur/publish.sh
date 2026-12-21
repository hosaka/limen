#!/bin/bash
# Publishes the release in build.zig.zon to the AUR, run by CI as root in the Arch container.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
# shellcheck source=packaging/aur/lib.sh
. "$here/lib.sh"

[ $# -eq 0 ] || error "usage: publish.sh, with AUR_SSH_KEY and FORGEJO_URL in the environment"
[ -n "${AUR_SSH_KEY:-}" ] || error "AUR_SSH_KEY is not set"
[ -n "${FORGEJO_URL:-}" ] || error "FORGEJO_URL is not set"
remote=${AUR_REMOTE:-ssh://aur@aur.archlinux.org/limen.git}
destination=$(aur_ssh_destination "$remote")
host=${FORGEJO_URL#*://}
host=${host%%/*}
host=${host%%:*}

version=$(aur_version "$repo/build.zig.zon")
git -C "$repo" rev-parse -q --verify "refs/tags/v$version" >/dev/null ||
  error "the tag v$version is missing, fetch the tags first"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# ssh refuses a key file without a final newline, which Forgejo may strip from a secret.
(
  umask 077
  printf '%s\n' "$AUR_SSH_KEY" >"$work/key"
)
# check.sh runs makepkg and the package scriptlets, which must not inherit the key.
unset AUR_SSH_KEY
ssh_options=(
  -i "$work/key"
  -o IdentitiesOnly=yes
  -o "UserKnownHostsFile=$here/known_hosts"
  -o StrictHostKeyChecking=yes
  -o UpdateHostKeys=no
  -o BatchMode=yes
)
GIT_SSH_COMMAND="ssh $(printf '%q ' "${ssh_options[@]}")"
export GIT_SSH_COMMAND

clone=$work/aur
git -c init.defaultBranch=master clone -q "$remote" "$clone"

if [ -f "$clone/PKGBUILD" ]; then
  [ "$(aur_field "$clone/PKGBUILD" pkgbase)" = limen ] || error "the AUR's PKGBUILD is not for limen"
  aur_version_now=$(aur_field "$clone/PKGBUILD" pkgver)
  [ "$(printf '%s\n' "$aur_version_now" "$version" | sort -V | tail -n1)" = "$version" ] ||
    error "the AUR has limen $aur_version_now, newer than $version"
fi

build=$work/build
mkdir "$build"
zeros=$(printf '0%.0s' {1..64})
aur_fill "$here/PKGBUILD" "$version" 1 "$zeros" >"$build/PKGBUILD"
url=$(aur_source_url "$build/PKGBUILD")
info "downloading $url"
curl -fsSL -o "$build/limen-$version.tar.gz" "$url"
sha256=$(sha256sum "$build/limen-$version.tar.gz" | cut -d' ' -f1)

set_keywords() {
  local keywords
  mapfile -t keywords <"$here/keywords"
  info "setting the keywords on the AUR"
  ssh "${ssh_options[@]}" -- "$destination" set-keywords limen "${keywords[@]}"
}

pkgrel=1
files=(limen.install limen-dracut.hook LICENSE)
if [ -f "$clone/PKGBUILD" ] && [ "$(aur_field "$clone/PKGBUILD" pkgver)" = "$version" ]; then
  current=$(aur_field "$clone/PKGBUILD" pkgrel)
  [[ $current =~ ^[0-9]+$ ]] || error "pkgrel '$current' in the AUR's PKGBUILD is not a number, fix it first"
  aur_fill "$here/PKGBUILD" "$version" "$current" "$sha256" >"$build/PKGBUILD"
  same=1
  cmp -s "$build/PKGBUILD" "$clone/PKGBUILD" || same=0
  for file in "${files[@]}"; do
    cmp -s "$here/$file" "$clone/$file" || same=0
  done
  if [ "$same" -eq 1 ]; then
    success "the AUR already has limen $version-$current"
    set_keywords
    exit 0
  fi
  pkgrel=$((10#$current + 1))
fi

aur_fill "$here/PKGBUILD" "$version" "$pkgrel" "$sha256" >"$build/PKGBUILD"
for file in "${files[@]}"; do
  cp "$here/$file" "$build/$file"
done
"$here/check.sh" "$build"
[ -s "$build/.SRCINFO" ] || error "the check wrote no .SRCINFO"

cp "$build/PKGBUILD" "$build/.SRCINFO" "${files[@]/#/$build/}" "$clone"
git -C "$clone" config user.name "limen[bot]"
git -C "$clone" config user.email "noreply@$host"
git -C "$clone" add PKGBUILD .SRCINFO "${files[@]}"
# CI has no signing key and the commit is always limen[bot]'s, so the runner's own identity and signing settings must not apply.
env -u GIT_AUTHOR_NAME -u GIT_AUTHOR_EMAIL -u GIT_COMMITTER_NAME -u GIT_COMMITTER_EMAIL \
  git -C "$clone" -c commit.gpgsign=false commit -q -m "limen $version-$pkgrel"
git -C "$clone" push -q origin master

git -C "$clone" show --stat --format=fuller >&2
set_keywords
