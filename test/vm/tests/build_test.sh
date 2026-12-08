#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"

out=$tmp/out
# As root (CI), drop to nobody: build.sh must see a normal user. Void has no group nobody, hence id -g.
run_unprivileged() {
  if [ "$(id -u)" -eq 0 ]; then
    setpriv --reuid=nobody --regid="$(id -g nobody)" --clear-groups -- "$@"
  else
    "$@"
  fi
}
chmod 777 "$tmp"
status=0
msg=$(VM_OUT=$out run_unprivileged test/vm/void/build.sh 2>&1) || status=$?
t_eq 1 "$status" "build.sh as a normal user exits 1"
t_eq "build.sh: must run as root" "$msg" "build.sh names the problem"
t_fails "build.sh as a normal user creates nothing" test -e "$out"
t_done
