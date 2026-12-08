#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."

failed=0

mapfile -t scripts < <(find test/vm -name '*.sh' -o -path '*/firstboot/run' | sort)
shellcheck -x "${scripts[@]}" dist/void/kernel.d/post-install/60-limen || failed=1
shfmt -i 2 -ci -d test/vm || failed=1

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
