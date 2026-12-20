#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/log.sh
. "$(dirname "$0")/log.sh"

cd "$(dirname "$0")/../.."

failed=0

for t in test/vm/tests/*_test.sh packaging/aur/tests/*_test.sh test/fuzz/tests/*_test.sh; do
  header "$t"
  bash "$t" || failed=1
done

if [ "$failed" -eq 0 ]; then
  success "ok"
else
  error "failed"
fi
