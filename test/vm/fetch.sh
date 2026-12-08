#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/lib.sh
source "$(dirname "$0")/lib.sh"

image=${1:?usage: fetch.sh <image>}
dir=$(vm_image_dir "$image")
hash=${dir##*-}

if vm_image_ready "$dir"; then
  echo "fetch.sh: $dir is already here"
  exit 0
fi

if [ -z "${FETCH_BASE_URL:-}" ]; then
  if [ -z "${FORGEJO_URL:-}" ] || [ -z "${VM_IMAGE_OWNER:-}" ]; then
    fail "set FORGEJO_URL and VM_IMAGE_OWNER (the forge and owner that publish the images)" || exit 1
  fi
  FETCH_BASE_URL=$FORGEJO_URL/api/packages/$VM_IMAGE_OWNER/generic
fi
base=$FETCH_BASE_URL/limen-vm-$image/$hash

# The token goes through a config file descriptor so it never shows in the process list. The process
# substitution must sit in the curl command itself: bash closes it as soon as the command it belongs to ends.
download() {
  curl --fail --silent --show-error --location --config <(token_config) "$@"
}

token_config() {
  if [ -n "${VM_IMAGE_TOKEN:-}" ]; then
    printf 'header = "Authorization: token %s"\n' "$VM_IMAGE_TOKEN"
  fi
}

# build.sh holds the same lock, and both work in $dir.tmp.
mkdir -p "$(dirname "$dir")"
exec {lock}>"$dir.lock"
flock -n "$lock" || fail "another build or fetch of ${dir##*/} is running" || exit 1

tmpdir=$dir.tmp
rm -rf "$tmpdir"
mkdir -p "$tmpdir"
trap 'rm -rf "$tmpdir"' EXIT

code=$(download --write-out '%{http_code}' --output "$tmpdir/manifest" "$base/manifest") || {
  if [ "$code" = 404 ]; then
    fail "no published $image image for recipe $hash" || exit 3
  fi
  exit 1
}

for file in disk.qcow2 ovmf-vars.fd id_ed25519 id_ed25519.pub known_hosts; do
  download --output "$tmpdir/$file" "$base/$file" || fail "downloading $file failed" || exit 1
done
chmod 600 "$tmpdir/id_ed25519"
rm -rf --one-file-system "$dir"
mv -T "$tmpdir" "$dir"
