#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"

status=0
msg=$(env -u FETCH_BASE_URL -u FORGEJO_URL -u VM_IMAGE_OWNER VM_OUT="$tmp/out" test/vm/fetch.sh void 2>&1) || status=$?
t_eq 1 "$status" "fetch without a forge configured exits 1"
t_eq "fetch.sh: set FORGEJO_URL and VM_IMAGE_OWNER (the forge and owner that publish the images)" "$msg" "fetch names the missing settings"
status=0
msg=$(env -u VM_IMAGE_TOKEN -u FORGEJO_URL -u VM_IMAGE_OWNER test/vm/publish.sh void 2>&1) || status=$?
t_eq 1 "$status" "publish without a forge configured exits 1"
t_eq "publish.sh: set FORGEJO_URL and VM_IMAGE_OWNER (the forge and owner that publish the images)" "$msg" "publish names the missing settings"

if ! command -v python3 >/dev/null; then
  echo "SKIP fetch_test: no python3"
  t_done
  exit
fi

mkdir -p "$tmp/fake" "$tmp/srv"
echo a >"$tmp/fake/build.sh"
echo b >"$tmp/fake/x"
cp -R "$tmp/fake" "$tmp/other"
echo c >"$tmp/other/x"
h=$(VM_RECIPES=$tmp test/vm/hash.sh fake)
h2=$(VM_RECIPES=$tmp test/vm/hash.sh other)
mkdir -p "$tmp/srv/limen-vm-fake/$h"
for f in disk.qcow2 ovmf-vars.fd id_ed25519 id_ed25519.pub known_hosts manifest; do
  echo "$f" >"$tmp/srv/limen-vm-fake/$h/$f"
done

port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$tmp/srv" >/dev/null 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true; rm -rf "$tmp"' EXIT
for _ in {1..50}; do
  (: <"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break
  sleep 0.1
done

export FETCH_BASE_URL=http://127.0.0.1:$port
FETCH_BASE_URL=$FETCH_BASE_URL VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh fake
t_ok "fetched image is ready" test -f "$tmp/out/fake-$h/manifest"
t_eq 600 "$(stat -c %a "$tmp/out/fake-$h/id_ed25519")" "private key is 600"
t_eq 6 "$(find "$tmp/out/fake-$h" -type f | wc -l)" "fetched image has six files"
t_fails "no tmp directory is left after a fetch" test -e "$tmp/out/fake-$h.tmp"
t_eq "fetch.sh: $tmp/out/fake-$h is already here" "$(VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh fake)" "a ready image is not fetched again"
mkdir -p "$tmp/out/other-$h2.tmp"
echo junk >"$tmp/out/other-$h2.tmp/disk.qcow2"
status=0
VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh other 2>/dev/null || status=$?
t_eq 3 "$status" "an unpublished recipe exits 3"
t_fails "fetch into an existing tmp dir starts over and leaves no image" test -e "$tmp/out/other-$h2"
t_fails "the stale tmp dir is gone" test -e "$tmp/out/other-$h2.tmp/disk.qcow2"
cp -R "$tmp/fake" "$tmp/partial"
echo d >"$tmp/partial/x"
h3=$(VM_RECIPES=$tmp test/vm/hash.sh partial)
mkdir -p "$tmp/srv/limen-vm-partial/$h3"
for f in ovmf-vars.fd id_ed25519 id_ed25519.pub known_hosts manifest; do
  echo "$f" >"$tmp/srv/limen-vm-partial/$h3/$f"
done
status=0
msg=$(VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh partial 2>&1) || status=$?
t_eq 1 "$status" "a missing image file exits 1"
t_ok "the error names the file" grep -q "disk.qcow2" <<<"$msg"
t_fails "a failed download leaves no image" test -e "$tmp/out/partial-$h3"
t_fails "a failed download leaves no tmp dir" test -e "$tmp/out/partial-$h3.tmp"

dead=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
status=0
FETCH_BASE_URL=http://127.0.0.1:$dead VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh partial 2>/dev/null || status=$?
t_eq 1 "$status" "an unreachable registry exits 1"
t_fails "an unreachable registry leaves no image" test -e "$tmp/out/partial-$h3"
t_done
