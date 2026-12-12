# Fuzzes the fuzz tests in src/ with Zig's built-in fuzzer, see test/fuzz/README.md.

import '../../common.just'

[doc('list recipes (default)')]
@help:
    just --justfile {{ quote(justfile()) }} --list fuzz --unsorted --no-aliases

[arg('limit', help='Runs per fuzz test, e.g. 1M, until stopped when empty')]
[doc('fuzz every fuzz test, keeps a crash under out/fuzz/crashes')]
[no-cd]
run limit='':
    {{ quote(source_directory()) }}/run.sh {{ limit }}
