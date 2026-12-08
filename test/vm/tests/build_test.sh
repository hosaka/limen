#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"

out=$tmp/out
chmod 777 "$tmp"
status=0
msg=$(VM_OUT=$out run_unprivileged test/vm/void/build.sh 2>&1) || status=$?
t_eq 1 "$status" "build.sh as a normal user exits 1"
t_eq "build.sh: must run as root" "$msg" "build.sh names the problem"
t_fails "build.sh as a normal user creates nothing" test -e "$out"
t_done
