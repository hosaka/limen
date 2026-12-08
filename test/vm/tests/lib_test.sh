#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"
# shellcheck source=test/vm/lib.sh
. test/vm/lib.sh

mkdir -p "$tmp/img"
t_fails "image without manifest is not ready" vm_image_ready "$tmp/img"
touch "$tmp/img/manifest"
t_ok "image with manifest is ready" vm_image_ready "$tmp/img"
t_ok "assert_eq passes on equal" assert_eq a a "x"
t_fails "assert_eq fails on different" assert_eq a b "x"
# wait_ssh against a port nothing listens on, with a fake image dir holding a throwaway key
ssh-keygen -q -t ed25519 -N '' -f "$tmp/img/id_ed25519"
: >"$tmp/img/known_hosts"
IMAGE_DIR=$tmp/img RUN_DIR=$tmp/run
mkdir -p "$RUN_DIR"
echo 1 >"$RUN_DIR/port"
start=$SECONDS
t_fails "wait_ssh times out on a closed port" vm_wait_ssh 3
t_ok "wait_ssh gives up within twice its timeout" test $((SECONDS - start)) -le 6
t_done
