#!/bin/bash
# Runs a script of this directory in the pinned Arch image, the repository mounted read-only at /src.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
# shellcheck source=packaging/aur/lib.sh
. "$here/lib.sh"

[ $# -ge 1 ] || error "usage: container.sh <script> [<dir>]"
command -v podman >/dev/null || error "podman is required"

script=$1
pattern='^ +image: docker\.io/library/archlinux:base-devel@sha256:[0-9a-f]+( |$)'
lines=$(grep -E "$pattern" "$repo/.forgejo/workflows/ci.yml" || :)
[ "$(grep -c . <<<"$lines")" -eq 1 ] || error "ci.yml does not have exactly one pinned Arch image line"
image=${lines#*image: }
image=${image%% *}

mounts=(-v "$repo:/src:ro")
args=()
if [ $# -ge 2 ]; then
  mounts+=(-v "$(cd "$2" && pwd):/work")
  args=(/work)
fi

# A tmpfs for /tmp, because rootless Podman's fuse-overlayfs answers a name that is too long with ENOENT where the
# kernel's overlayfs, in CI, answers ENAMETOOLONG, which a unit test expects.
exec podman run --rm -e ARCH_MIRROR_URL --tmpfs /tmp:rw,exec,mode=1777 "${mounts[@]}" "$image" \
  bash "/src/packaging/aur/$script" "${args[@]}"
