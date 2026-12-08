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

mkdir -p "$tmp/out/fake-aaaaaaaaaaaa" "$tmp/out/fake-bbbbbbbbbbbb.tmp" "$tmp/out/other-aaaaaaaaaaaa"
touch "$tmp/out/fake-aaaaaaaaaaaa/manifest" "$tmp/out/fake-aaaaaaaaaaaa.lock"
VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh fake 2>/dev/null
t_fails "a ready image prunes an older image" test -e "$tmp/out/fake-aaaaaaaaaaaa"
t_fails "a ready image prunes the lock of an older image" test -e "$tmp/out/fake-aaaaaaaaaaaa.lock"
t_fails "a ready image prunes the work directory of an older image" test -e "$tmp/out/fake-bbbbbbbbbbbb.tmp"
t_ok "pruning leaves other images" test -d "$tmp/out/other-aaaaaaaaaaaa"
rm -rf "$tmp/out/fake-$h"
mkdir -p "$tmp/out/fake-aaaaaaaaaaaa"
touch "$tmp/out/fake-aaaaaaaaaaaa/manifest"
VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh fake 2>/dev/null
t_ok "a fetch keeps the image it fetched" test -f "$tmp/out/fake-$h/manifest"
t_fails "a fetch prunes an older image" test -e "$tmp/out/fake-aaaaaaaaaaaa"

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

# A registry that keeps packages: it lists them in pages and deletes their versions.
cat >"$tmp/packages.py" <<'EOF'
import http.server, json, os, sys
from urllib.parse import parse_qs, urlparse

packages = [tuple(line.split()) for line in open(sys.argv[2]).read().splitlines()]
log = open(sys.argv[3], "a", buffering=1)
failing = os.environ.get("FAILING_VERSION")


class Registry(http.server.BaseHTTPRequestHandler):
    def authorized(self):
        ok = self.headers.get("Authorization") == "token " + os.environ["TOKEN"]
        log.write("%s %s %s\n" % (self.command, self.path, 200 if ok else 401))
        if not ok:
            self.reply(401)
        return ok

    def reply(self, code, body=b""):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if not self.authorized():
            return
        query = parse_qs(urlparse(self.path).query)
        found = [p for p in packages if query["q"][0] in p[0]]
        limit = int(query["limit"][0])
        page = int(query["page"][0])
        chosen = found[(page - 1) * limit : page * limit]
        body = json.dumps([{"name": n, "version": v, "type": "generic"} for n, v in chosen])
        self.reply(200, body.encode())

    def do_DELETE(self):
        if not self.authorized():
            return
        parts = self.path.split("/")
        if parts[1:3] == ["api", "v1"]:
            key = (parts[6], parts[7])
            if key[1] == failing:
                return self.reply(500)
            if key not in packages:
                return self.reply(404)
            packages.remove(key)
            return self.reply(204)
        self.reply(404)

    def do_PUT(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if not self.authorized():
            return
        parts = self.path.split("/")
        key = (parts[5], parts[6])
        if key not in packages:
            packages.append(key)
        self.reply(201)

    def log_message(self, *args):
        pass


http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Registry).serve_forever()
EOF
mkdir -p "$tmp/pub"
for i in $(seq 1 120); do echo "limen-vm-fake old$i"; done >"$tmp/pub/seed"
{
  echo "limen-vm-fake-extra old1"
  echo "limen-vm-other old1"
  echo "limen-vm-fake $h"
} >>"$tmp/pub/seed"
mkdir -p "$tmp/out/fake-$h"
for f in disk.qcow2 ovmf-vars.fd id_ed25519 id_ed25519.pub known_hosts manifest; do
  echo "$f" >"$tmp/out/fake-$h/$f"
done
pport=$(free_port)
TOKEN=$token python3 "$tmp/packages.py" "$pport" "$tmp/pub/seed" "$tmp/pub/log" >/dev/null 2>&1 &
servers+=($!)
wait_port "$pport"
list() {
  curl --silent --config <(printf 'header = "Authorization: token %s"\n' "$token") \
    "http://127.0.0.1:$1/api/v1/packages/x?type=generic&q=limen-vm&page=1&limit=500" |
    python3 -c 'import json, sys; [print(p["name"], p["version"]) for p in json.load(sys.stdin)]'
}
status=0
msg=$(VM_IMAGE_TOKEN=$token FORGEJO_URL=http://127.0.0.1:$pport VM_IMAGE_OWNER=x VM_OUT=$tmp/out VM_RECIPES=$tmp \
  test/vm/publish.sh fake 2>&1) || status=$?
t_eq 0 "$status" "publish succeeds against a registry with older versions"
t_eq "limen-vm-fake $h
limen-vm-fake-extra old1
limen-vm-other old1" "$(list "$pport" | sort)" "publish keeps the new version and the other packages only"
t_ok "publish names each version it deletes" grep -qxF "[publish.sh] deleting version old120" <<<"$msg"
t_eq 120 "$(grep -c "deleting version" <<<"$msg")" "publish deletes every older version across pages"
t_fails "the token is sent on every request" grep -q ' 401$' "$tmp/pub/log"
t_ok "the listing goes through several pages" grep -q 'page=3' "$tmp/pub/log"
t_ok "versions are deleted through the package API" grep -qF 'DELETE /api/v1/packages/x/generic/limen-vm-fake/old1 ' "$tmp/pub/log"
status=0
msg=$(VM_IMAGE_TOKEN=wrong FORGEJO_URL=http://127.0.0.1:$pport VM_IMAGE_OWNER=x VM_OUT=$tmp/out VM_RECIPES=$tmp \
  test/vm/publish.sh fake 2>&1) || status=$?
t_eq 1 "$status" "publish with a wrong token exits 1"

echo "limen-vm-fake stuck" >"$tmp/pub/seed2"
pport2=$(free_port)
TOKEN=$token FAILING_VERSION=stuck python3 "$tmp/packages.py" "$pport2" "$tmp/pub/seed2" "$tmp/pub/log2" >/dev/null 2>&1 &
servers+=($!)
wait_port "$pport2"
status=0
msg=$(VM_IMAGE_TOKEN=$token FORGEJO_URL=http://127.0.0.1:$pport2 VM_IMAGE_OWNER=x VM_OUT=$tmp/out VM_RECIPES=$tmp \
  test/vm/publish.sh fake 2>&1) || status=$?
t_eq 1 "$status" "publish whose version delete fails exits 1"
t_ok "publish names the version it could not delete" grep -qxF "[publish.sh] deleting version stuck failed with HTTP status 500" <<<"$msg"
t_done
