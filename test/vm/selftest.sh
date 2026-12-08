#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."

failed=0

for t in test/vm/tests/*_test.sh; do
  echo "== $t"
  bash "$t" || failed=1
done

if [ "$failed" -eq 0 ]; then
  echo "selftest: ok"
else
  echo "selftest: failed" >&2
  exit 1
fi
