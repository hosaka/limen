set shell := ["bash", "-euo", "pipefail", "-c"]

test:
    "${ZIG:-zig}" build test --summary all
    test/vm/selftest.sh

build:
    "${ZIG:-zig}" build -Doptimize=ReleaseSafe

vm-image image='void':
    test/vm/{{image}}/build.sh

vm-fetch image='void':
    test/vm/fetch.sh {{image}}

vm-test image='void' *scenarios:
    test/vm/run.sh {{image}} {{scenarios}}

vm-shell image='void':
    test/vm/shell.sh {{image}}
