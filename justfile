#!/usr/bin/env just --justfile

import 'common.just'

set shell := ["bash", "-euo", "pipefail", "-c"]

[doc('list recipes (default)')]
@help:
    just --list --no-aliases

[doc('list recipes with submodules')]
@list:
    just --list --no-aliases --list-submodules

[arg('args', help='Recipe, or module and recipe, e.g. vm test')]
[doc('show how to call a recipe')]
[no-exit-message]
@usage +args:
    just --usage {{ args }}

[doc('install the pinned linters with mise and the git hooks with prek')]
init: (onpath 'mise') (onpath 'git')
    mise install
    # --git-dir writes the shim into .git/hooks; without it prek registers the hook in .git/config instead
    mise exec -- prek install --git-dir "$(git rev-parse --git-common-dir)"

[doc('build limen in release mode')]
build:
    "${ZIG:-zig}" build -Doptimize=ReleaseSafe

[doc('run the unit and golden tests, then the self-test of the shell harness')]
test:
    "${ZIG:-zig}" build test --summary all
    test/vm/selftest.sh

[doc('remove the zig cache, the images of other VM recipes, failed VM runs, and the fuzz cache and logs')]
clean: vm::clean fuzz::clean
    rm -rf --one-file-system .zig-cache

[doc('run every check, the same ones the git hooks run')]
lint: (onpath 'mise')
    mise exec -- prek run --all-files

# shellcheck every recipe of the justfile and its modules, keeps recipe bodies under 120 columns
_lint-just: (onpath 'shellcheck') (onpath 'jq') (onpath 'git')
    #!/usr/bin/env bash
    set -euo pipefail
    {{ logger }}
    failed=0 checked=0

    while IFS= read -r -d '' recipe && IFS= read -r -d '' script; do
      if ! shellcheck -s bash -f gcc - <<<"$script" | sed "s|^-:|$recipe:|"; then failed=1; fi
      checked=$((checked + 1))
    done < <(just --dump --dump-format json | jq --raw-output0 '
      def line: map(if type == "string" then . else "_just_" end) | join("");
      # a linewise recipe line may start with just prefixes
      def script($shebang): [.body[] | line | if $shebang then . else sub("^[@-]+"; "") end] | join("\n");
      def recipes($prefix): (.recipes[] | $prefix + .name, script(.shebang)),
        (.modules | to_entries[] | .key as $module | .value | recipes($prefix + $module + "::"));
      recipes("")')
    if [ "$checked" -eq 0 ]; then error "couldn't read the recipes from just --dump"; fi

    long=$(git ls-files '*.just' justfile \
      | xargs awk 'length > 120 && /^[ \t]/ { print FILENAME ":" FNR ": " length " columns" }')
    if [ -n "$long" ]; then
      echo "$long"
      failed=1
    fi

    if [ "$failed" -ne 0 ]; then error "the justfiles need fixing"; fi
    success "every recipe passes shellcheck"

# the VM harness: images and scenarios
mod vm 'test/vm/vm.just'

# the fuzz tests: Zig's built-in fuzzer and the saved inputs
mod fuzz 'test/fuzz/fuzz.just'

# the AUR packages: build and check them, prepare the AUR commit of a release
mod aur 'packaging/aur/aur.just'
