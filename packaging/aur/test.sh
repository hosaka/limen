#!/bin/bash
# Runs as root in an Arch container, from any checkout, and leaves the checkout untouched.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
# shellcheck source=packaging/aur/lib.sh
. "$here/lib.sh"

aur_require_container
aur_prepare
version=$(aur_version "$repo/build.zig.zon")

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
tarball=$dir/limen-$version.tar.gz

# The S keeps symlink targets as they are, the Void kernel hook links to a sibling.
files=()
while IFS= read -r -d '' file; do
  [ -e "$repo/$file" ] || [ -L "$repo/$file" ] || continue
  files+=("$file")
done < <(git -c safe.directory="$repo" -C "$repo" ls-files -z)
printf '%s\0' "${files[@]}" | tar -C "$repo" --null -T - --transform 's,^,limen/,S' -czf "$tarball"

aur_fill "$here/PKGBUILD" "$version" 1 "$(sha256sum "$tarball" | cut -d' ' -f1)" >"$dir/PKGBUILD"
cp "$here/limen.install" "$here/limen-dracut.hook" "$here/LICENSE" "$dir"

"$here/check.sh" "$dir"

header ".SRCINFO"
cat "$dir/.SRCINFO" >&2
