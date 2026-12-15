#!/bin/bash
# Builds limen at the version in build.zig.zon and writes the archive a release
# attaches to <out dir>:
#
#   limen-<version>-x86_64-linux.tar.gz   bin/ and share/, to unpack into /usr/local
#
# The Void kernel hook looks for the binary at /usr/local/bin/limen. ci.yml runs
# this too, so a broken build or archive shows up before a release.
#
# Usage: package.sh <out dir>
set -euo pipefail
# The archive's directory modes come from the packager's umask.
umask 022

out=${1:?usage: $0 <out dir>}
version=$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' build.zig.zon)
if [ -z "$version" ]; then
  echo "No version in build.zig.zon" >&2
  exit 1
fi

mkdir -p "$out"
out=$(cd "$out" && pwd)
name=limen-$version-x86_64-linux
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stage=$work/$name

# An explicit target gives the baseline CPU and a binary without libc, which
# runs on any x86_64 Linux.
"${ZIG:-zig}" build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux --prefix "$stage"

headers=$(readelf -lW "$stage/bin/limen")
if grep -qE 'INTERP|DYNAMIC' <<<"$headers"; then
  echo "bin/limen is not statically linked" >&2
  exit 1
fi

mkdir -p "$stage/share/limen" "$stage/share/doc/limen"
# -a keeps the post-remove hook a symlink
cp -a dist/. "$stage/share/limen/"
cp README.md LICENSE "$stage/share/doc/limen/"
mkdir -p "$stage/share/doc/limen/docs"
cp docs/*.md "$stage/share/doc/limen/docs/"

tar --create --gzip --owner=0 --group=0 --numeric-owner \
  --file "$out/$name.tar.gz" --directory "$work" "$name"
echo "Wrote $out/$name.tar.gz"
