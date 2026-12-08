set shell := ["bash", "-euo", "pipefail", "-c"]

test:
    zig build test --summary all
    test/vm/selftest.sh

build:
    zig build -Doptimize=ReleaseSafe

# doas does not pass the environment, so the mirror is handed over explicitly
vm-image image='void':
    doas env XBPS_MIRROR_URL="${XBPS_MIRROR_URL:-}" test/vm/{{image}}/build.sh

vm-fetch image='void':
    test/vm/fetch.sh {{image}}

vm-test image='void' *scenarios:
    test/vm/run.sh {{image}} {{scenarios}}

vm-shell image='void':
    test/vm/shell.sh {{image}}
