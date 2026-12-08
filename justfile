set shell := ["bash", "-euo", "pipefail", "-c"]

test:
    "${ZIG:-zig}" build test --summary all
    test/vm/selftest.sh

build:
    "${ZIG:-zig}" build -Doptimize=ReleaseSafe

# doas does not pass the environment, so build.sh's settings are handed over explicitly (empty means unset)
vm-image image='void':
    doas env XBPS_MIRROR_URL="${XBPS_MIRROR_URL:-}" VM_OUT="${VM_OUT:-}" OVMF_DIR="${OVMF_DIR:-}" test/vm/{{image}}/build.sh

vm-fetch image='void':
    test/vm/fetch.sh {{image}}

vm-test image='void' *scenarios:
    test/vm/run.sh {{image}} {{scenarios}}

vm-shell image='void':
    test/vm/shell.sh {{image}}
