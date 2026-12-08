#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/lib.sh
source "$(dirname "$0")/lib.sh"

image=${1:?usage: publish.sh <image>}

if [ -z "${FORGEJO_URL:-}" ] || [ -z "${VM_IMAGE_OWNER:-}" ]; then
  fail "set FORGEJO_URL and VM_IMAGE_OWNER (the forge and owner that publish the images)" || exit 1
fi
[ -n "${VM_IMAGE_TOKEN:-}" ] || fail "VM_IMAGE_TOKEN is not set" || exit 1

dir=$(vm_image_dir "$image")
vm_image_ready "$dir" || fail "$dir is not a built image; run just vm build first" || exit 1
hash=${dir##*-}
base=$FORGEJO_URL/api/packages/$VM_IMAGE_OWNER/generic/limen-vm-$image/$hash

# The token goes through a config file descriptor so it never shows in the process list.
request() {
  curl --silent --show-error --config <(printf 'header = "Authorization: token %s"\n' "$VM_IMAGE_TOKEN") "$@"
}

# The registry answers 404 for a file it does not have, which is fine here.
delete() {
  local code
  code=$(request --request DELETE --output /dev/null --write-out '%{http_code}' "$base/$1") ||
    fail "deleting $1 failed" || exit 1
  case $code in
    2?? | 404) ;;
    *) fail "deleting $1 failed with HTTP status $code" || exit 1 ;;
  esac
}

upload() {
  echo "publish.sh: uploading $1"
  request --fail --request PUT --upload-file "$dir/$1" --output /dev/null "$base/$1" ||
    fail "uploading $1 failed" || exit 1
}

# The registry refuses to overwrite, so each file is deleted first. The manifest goes first and last: without
# it a half-published version is not taken for an image.
delete manifest
for file in disk.qcow2 ovmf-vars.fd id_ed25519 id_ed25519.pub known_hosts manifest; do
  delete "$file"
  upload "$file"
done
