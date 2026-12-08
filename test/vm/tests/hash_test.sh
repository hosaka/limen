#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"

recipe=$tmp/fake
mkdir -p "$recipe/scenarios" "$recipe/fixtures"
echo a >"$recipe/build.sh"
echo b >"$recipe/fixtures/x"
echo c >"$recipe/lib.sh"
echo d >"$recipe/scenarios/s.sh"
h1=$(VM_RECIPES=$tmp test/vm/hash.sh fake)
t_eq 12 "${#h1}" "hash has 12 characters"
t_eq "$h1" "$(VM_RECIPES=$tmp test/vm/hash.sh fake)" "hash is stable"
echo changed >"$recipe/scenarios/s.sh"
echo changed >"$recipe/lib.sh"
t_eq "$h1" "$(VM_RECIPES=$tmp test/vm/hash.sh fake)" "scenarios and lib.sh do not change the hash"
echo swap >"$recipe/.build.sh.swp"
echo backup >"$recipe/fixtures/x~"
t_eq "$h1" "$(VM_RECIPES=$tmp test/vm/hash.sh fake)" "editor swap files and backups do not change the hash"
mv "$recipe/fixtures/x" "$recipe/fixtures/y"
t_fails "renaming a recipe file changes the hash" test "$h1" = "$(VM_RECIPES=$tmp test/vm/hash.sh fake)"
echo b2 >"$recipe/fixtures/y"
h3=$(VM_RECIPES=$tmp test/vm/hash.sh fake)
t_fails "editing a recipe file changes the hash" test "$h1" = "$h3"
t_fails "a missing recipe fails" env VM_RECIPES="$tmp" test/vm/hash.sh nope
t_done
