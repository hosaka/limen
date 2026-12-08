#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"
# The caller's own token must neither reach the stand-in registries nor decide which cases send one.
unset VM_IMAGE_TOKEN

status=0
msg=$(env -u FETCH_BASE_URL -u FORGEJO_URL -u VM_IMAGE_OWNER VM_OUT="$tmp/out" test/vm/fetch.sh void 2>&1) || status=$?
t_eq 1 "$status" "fetch without a forge configured exits 1"
t_eq "[fetch.sh] set FORGEJO_URL and VM_IMAGE_OWNER (the forge and owner that publish the images)" "$msg" "fetch names the missing settings"
status=0
msg=$(env -u VM_IMAGE_TOKEN -u FORGEJO_URL -u VM_IMAGE_OWNER test/vm/publish.sh void 2>&1) || status=$?
t_eq 1 "$status" "publish without a forge configured exits 1"
t_eq "[publish.sh] set FORGEJO_URL and VM_IMAGE_OWNER (the forge and owner that publish the images)" "$msg" "publish names the missing settings"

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

free_port() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

wait_port() {
  for _ in {1..50}; do
    (: <"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return
    sleep 0.1
  done
}

servers=()
trap 'kill "${servers[@]}" 2>/dev/null || true; rm -rf "$tmp"' EXIT
port=$(free_port)
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$tmp/srv" >/dev/null 2>&1 &
servers+=($!)
wait_port "$port"

export FETCH_BASE_URL=http://127.0.0.1:$port
FETCH_BASE_URL=$FETCH_BASE_URL VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh fake
t_ok "fetched image is ready" test -f "$tmp/out/fake-$h/manifest"
t_eq 600 "$(stat -c %a "$tmp/out/fake-$h/id_ed25519")" "private key is 600"
t_eq 6 "$(find "$tmp/out/fake-$h" -type f | wc -l)" "fetched image has six files"
t_fails "no tmp directory is left after a fetch" test -e "$tmp/out/fake-$h.tmp"
t_eq "[fetch.sh] $tmp/out/fake-$h is already here" "$(VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh fake 2>&1)" "a ready image is not fetched again"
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

dead=$(free_port)
status=0
FETCH_BASE_URL=http://127.0.0.1:$dead VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh partial 2>/dev/null || status=$?
t_eq 1 "$status" "an unreachable registry exits 1"
t_fails "an unreachable registry leaves no image" test -e "$tmp/out/partial-$h3"

cp -R "$tmp/fake" "$tmp/stale"
echo e >"$tmp/stale/x"
h4=$(VM_RECIPES=$tmp test/vm/hash.sh stale)
mkdir -p "$tmp/srv/limen-vm-stale/$h4" "$tmp/out/stale-$h4"
for f in disk.qcow2 ovmf-vars.fd id_ed25519 id_ed25519.pub known_hosts manifest; do
  echo "$f" >"$tmp/srv/limen-vm-stale/$h4/$f"
done
echo junk >"$tmp/out/stale-$h4/disk.qcow2"
t_ok "fetch over a directory without manifest succeeds" env VM_OUT="$tmp/out" VM_RECIPES="$tmp" test/vm/fetch.sh stale
t_ok "fetch replaces a directory without manifest" test -f "$tmp/out/stale-$h4/manifest"
t_eq disk.qcow2 "$(cat "$tmp/out/stale-$h4/disk.qcow2")" "the stale directory's files are replaced"
t_eq 6 "$(find "$tmp/out/stale-$h4" -type f | wc -l)" "the replaced image has six files"
t_fails "no tmp dir is nested in the replaced directory" test -e "$tmp/out/stale-$h4/stale-$h4.tmp"

cp -R "$tmp/fake" "$tmp/busy"
echo g >"$tmp/busy/x"
h6=$(VM_RECIPES=$tmp test/vm/hash.sh busy)
mkdir -p "$tmp/srv/limen-vm-busy/$h6"
for f in disk.qcow2 ovmf-vars.fd id_ed25519 id_ed25519.pub known_hosts manifest; do
  echo "$f" >"$tmp/srv/limen-vm-busy/$h6/$f"
done
exec {busy}>"$tmp/out/busy-$h6.lock"
flock -n "$busy"
status=0
msg=$(VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh busy 2>&1) || status=$?
t_eq 1 "$status" "fetch while the recipe is locked exits 1"
t_eq "[fetch.sh] another build or fetch of busy-$h6 is running" "$msg" "fetch names the running build or fetch"
t_fails "a locked fetch leaves no tmp dir" test -e "$tmp/out/busy-$h6.tmp"
t_fails "a locked fetch leaves no image" test -e "$tmp/out/busy-$h6"
exec {busy}>&-
t_ok "fetch succeeds once the lock is released" env VM_OUT="$tmp/out" VM_RECIPES="$tmp" test/vm/fetch.sh busy

# A registry that wants a token: it serves files, has nothing to delete and refuses uploads.
cat >"$tmp/registry.py" <<'EOF'
import functools, http.server, os, sys


class Registry(http.server.SimpleHTTPRequestHandler):
    def authorized(self):
        if self.headers.get("Authorization") == "token " + os.environ["TOKEN"]:
            return True
        self.send_error(401)
        return False

    def do_GET(self):
        if self.authorized():
            super().do_GET()

    def do_DELETE(self):
        if self.authorized():
            self.send_error(404)

    def do_PUT(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.authorized():
            self.send_error(507)

    def log_message(self, *args):
        pass


handler = functools.partial(Registry, directory=sys.argv[2])
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), handler).serve_forever()
EOF
token=token-$RANDOM$RANDOM
rport=$(free_port)
TOKEN=$token python3 "$tmp/registry.py" "$rport" "$tmp/srv" >/dev/null 2>&1 &
servers+=($!)
wait_port "$rport"
registry=http://127.0.0.1:$rport

cp -R "$tmp/fake" "$tmp/secret"
echo f >"$tmp/secret/x"
h5=$(VM_RECIPES=$tmp test/vm/hash.sh secret)
mkdir -p "$tmp/srv/limen-vm-secret/$h5"
for f in disk.qcow2 ovmf-vars.fd id_ed25519 id_ed25519.pub known_hosts manifest; do
  echo "$f" >"$tmp/srv/limen-vm-secret/$h5/$f"
done
status=0
FETCH_BASE_URL=$registry VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh secret 2>/dev/null || status=$?
t_eq 1 "$status" "fetch without the registry's token exits 1"
status=0
VM_IMAGE_TOKEN=wrong FETCH_BASE_URL=$registry VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh secret 2>/dev/null ||
  status=$?
t_eq 1 "$status" "fetch with a wrong token exits 1"
t_fails "a refused fetch leaves no image" test -e "$tmp/out/secret-$h5"
# A stand-in curl that records its arguments
mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$@" >>"$tmp/curl-args"
exec "$(command -v curl)" "\$@"
EOF
chmod 755 "$tmp/bin/curl"
status=0
PATH=$tmp/bin:$PATH VM_IMAGE_TOKEN=$token FETCH_BASE_URL=$registry VM_OUT=$tmp/out VM_RECIPES=$tmp \
  test/vm/fetch.sh secret || status=$?
t_eq 0 "$status" "fetch with the registry's token succeeds"
t_ok "fetch with the registry's token yields an image" test -f "$tmp/out/secret-$h5/manifest"
t_ok "fetch ran curl through the stand-in" test -s "$tmp/curl-args"
t_fails "the token is not on curl's command line" grep -qF "$token" "$tmp/curl-args"

status=0
msg=$(VM_IMAGE_TOKEN=wrong FORGEJO_URL=$registry VM_IMAGE_OWNER=x VM_OUT=$tmp/out VM_RECIPES=$tmp \
  test/vm/publish.sh secret 2>&1) || status=$?
t_eq 1 "$status" "publish with a refused delete exits 1"
t_ok "publish names the file it could not delete" grep -qxF "[publish.sh] deleting manifest failed with HTTP status 401" <<<"$msg"
status=0
msg=$(VM_IMAGE_TOKEN=$token FORGEJO_URL=$registry VM_IMAGE_OWNER=x VM_OUT=$tmp/out VM_RECIPES=$tmp \
  test/vm/publish.sh secret 2>&1) || status=$?
t_eq 1 "$status" "publish with a refused upload exits 1"
t_ok "publish names the file it could not upload" grep -qxF "[publish.sh] uploading disk.qcow2 failed" <<<"$msg"
status=0
msg=$(VM_IMAGE_TOKEN=$token FORGEJO_URL=http://127.0.0.1:$dead VM_IMAGE_OWNER=x VM_OUT=$tmp/out VM_RECIPES=$tmp \
  test/vm/publish.sh secret 2>&1) || status=$?
t_eq 1 "$status" "publish to an unreachable registry exits 1"
t_ok "publish to an unreachable registry names the file" grep -qxF "[publish.sh] deleting manifest failed" <<<"$msg"
t_done
