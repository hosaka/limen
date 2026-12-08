#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/lib.sh
source "$(dirname "$0")/lib.sh"

image=${1:?usage: publish.sh <image>}

if [ -z "${FORGEJO_URL:-}" ] || [ -z "${VM_IMAGE_OWNER:-}" ]; then
  error "set FORGEJO_URL and VM_IMAGE_OWNER (the forge and owner that publish the images)"
fi
[ -n "${VM_IMAGE_TOKEN:-}" ] || error "VM_IMAGE_TOKEN is not set"
command -v jq >/dev/null || error "jq is required"

dir=$(vm_image_dir "$image")
vm_image_ready "$dir" || error "$dir is not a built image; run just vm build first"
hash=${dir##*-}
package=limen-vm-$image
base=$FORGEJO_URL/api/packages/$VM_IMAGE_OWNER/generic/$package/$hash

# The token goes through a config file descriptor so it never shows in the process list.
request() {
  curl --silent --show-error --config <(printf 'header = "Authorization: token %s"\n' "$VM_IMAGE_TOKEN") "$@"
}

# The registry answers 404 for a file it does not have, which is fine here.
delete() {
  local code
  code=$(request --request DELETE --output /dev/null --write-out '%{http_code}' "$base/$1") ||
    error "deleting $1 failed"
  case $code in
    2?? | 404) ;;
    *) error "deleting $1 failed with HTTP status $code" ;;
  esac
}

upload() {
  info "uploading $1"
  request --fail --request PUT --upload-file "$dir/$1" --output /dev/null "$base/$1" ||
    error "uploading $1 failed"
}

# The registry refuses to overwrite, so each file is deleted first. The manifest goes first and last: without
# it a half-published version is not taken for an image.
delete manifest
for file in disk.qcow2 ovmf-vars.fd id_ed25519 id_ed25519.pub known_hosts manifest; do
  delete "$file"
  upload "$file"
done

# Every recipe hash is a version of the package, so the older ones are removed to keep a single image. They are
# all listed before the first is deleted, because deleting shifts the pages. The new image is complete by now, and
# a failure here fails the step so that a registry that keeps growing gets noticed.
older_versions() {
  local page=1 listing
  while :; do
    listing=$(request --fail --get --data-urlencode type=generic --data-urlencode "q=$package" \
      --data-urlencode "page=$page" --data-urlencode limit=50 \
      "$FORGEJO_URL/api/v1/packages/$VM_IMAGE_OWNER") || error "listing the versions of $package failed"
    [ "$(jq length <<<"$listing")" -gt 0 ] || return 0
    # q matches substrings, so limen-vm-void-extra is listed too.
    jq -r --arg name "$package" --arg hash "$hash" '.[] | select(.name == $name and .version != $hash) | .version' \
      <<<"$listing"
    page=$((page + 1))
  done
}

versions=$(older_versions)
while IFS= read -r version; do
  [ -n "$version" ] || continue
  info "deleting version $version"
  code=$(request --request DELETE --output /dev/null --write-out '%{http_code}' \
    "$FORGEJO_URL/api/v1/packages/$VM_IMAGE_OWNER/generic/$package/$version") ||
    error "deleting version $version failed"
  case $code in
    2?? | 404) ;;
    *) error "deleting version $version failed with HTTP status $code" ;;
  esac
done <<<"$versions"
