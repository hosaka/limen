#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"

# An image whose key only root can read, as after a build as root without doas or sudo
image=$tmp/out/void-$(test/vm/hash.sh void)
mkdir -p "$image"
touch "$image/manifest" "$image/id_ed25519"
chmod 000 "$image/id_ed25519"
chmod 755 "$tmp"
status=0
# With ZIG=false, a run that gets past the check stops at the build instead of building limen.
msg=$(VM_OUT=$tmp/out ZIG=false run_unprivileged test/vm/run.sh void 2>&1) || status=$?
t_eq 1 "$status" "run.sh with an unreadable key exits 1"
t_eq "[run.sh] cannot read the image's ssh key $image/id_ed25519; an image built as root without doas or sudo belongs to root, chown -R it to your user" "$msg" "run.sh names the unreadable key"
t_done
