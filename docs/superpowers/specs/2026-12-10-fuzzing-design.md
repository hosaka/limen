# Fuzzing (M2.5): design

## Intent

limen rewrites a hand-maintained limine.conf on the ESP, and it reads text that it does not control:
- limine.conf;
- snapper's info.xml;
- `/proc/self/mountinfo` and `/proc/cmdline`;
- os-release and `/etc/limen.conf`;
- its own store records on FAT;
- the time zone rules;
- its arguments.

Releases are built ReleaseSafe. An out-of-bounds index or an integer overflow in any of these readers therefore
crashes the kernel hook or the snapper plugin, and the boot menu goes stale. Unit and golden tests cover the cases
somebody thought of. Fuzzing looks for the rest, and checks rules that must hold for every input. The most important
of these rules: bytes outside limen's blocks never change.

The milestone sits between M2 and M3 (M2.5), so that M3's code gets its fuzz tests from the start.

## Goals

- Zig 0.17's built-in fuzzer, set up once, with:
  - a local command to run it;
  - CI replaying the crashes that were saved.
- Fuzz tests for the readers and rewriters that exist after M2 (see "First fuzz tests").
- A documented way for later code to add a fuzz test.

## Non-goals

- AFL++ or any other external fuzzer.
- Fuzzing in CI. CI only replays saved inputs.
- The sync fixpoint (plan, apply, plan again: nothing changes). It has the biggest payoff but also the biggest
  harness, and comes next.
- Fuzzing these, which are out of scope:
  - std's TZif parser;
  - the I/O code (store, ESP, lock, log);
  - allocation failures (limen allocates from arenas and is a short-lived process).

## Anti-goals

- Fuzzing that needs root, touches `/boot`, an ESP or any real file, or runs the limen binary on a host. Fuzz tests
  only call pure functions on input held in memory.
- A run that finds a crash but keeps no input to reproduce it.
- A bug found by fuzzing that only a saved input guards. Saved inputs stop matching their case when a fuzz test
  changes, so every fix also gets a unit test.

## Decisions

The user decided these:
- Zig's built-in fuzzer only.
- CI replays saved crashes and never fuzzes.
- Fuzzing runs locally with `just fuzz [limit]`.
- Committed fuzzer files go under `test/fuzz/`, including `fuzz.just`. Files that are not committed go under
  `out/fuzz/`. This mirrors `test/vm/` and `out/vm/`.
- The fuzz tests themselves may live in `src/`: "we don't need to fight the recommended setup".

These are my calls:
- **The recipe is `just fuzz run [limit]`.** A just module's recipes need a name, as in `just vm test`. `just fuzz`
  on its own lists the recipes, like `just vm`.
- **One fuzz test per source file, placed at its end.** Its saved inputs live in
  `test/fuzz/corpus/<file stem>/`. A file with several things to fuzz checks them all in that one test.

## Approaches considered

1. **The built-in fuzzer, with fuzz tests next to the code (chosen).**
   - Fuzz tests are `test` blocks that call `std.testing.fuzz`.
   - `zig build test` replays their saved inputs.
   - One extra build step compiles them with LLVM for fuzzing.
   - This is how std fuzzes its own code (`std/deque.zig`, `std/zig/parser_fuzz.zig`).
2. **The built-in fuzzer, with the fuzz tests in `test/fuzz/*.zig`.**
   - A Zig module cannot import files outside its root directory, so `src/` would need a library root that
     re-exports its internals for them.
   - The user ruled this out as fighting the setup.
3. **AFL++, as in Ryan Liptak's 2021 posts.**
   - It needs a static library and `afl-clang-lto` with an LLVM that matches Zig's.
   - It is an external tool, and AFL++ is not installed here. Ruled out by the user.

## How the built-in fuzzer behaves

Verified with Zig 0.17.1 on a toy project.

- **Fuzz test shape.** A fuzz test is `test "fuzz: <behaviour>"`. It calls
  `std.testing.fuzz(context, testOne, .{ .corpus = inputs })`. Inputs come through `std.testing.Smith`, which
  hands out structured values: slices, integers in a range, indexes, end of input.
- **Replay.** Without `--fuzz`, each fuzz test runs once per corpus entry and once with an empty input. CI's
  `zig0.17 build test` step therefore replays the saved inputs with no workflow change.
- **The LLVM build.** Fuzzing needs a test build compiled with LLVM (`.use_llvm = true`). The default x86_64
  Debug backend records no coverage, and `--fuzz` on it fails with
  `corrupted coverage file ...: pcs_len was zero`. Replay works on the default backend, which is what
  `zig build test` uses. On aarch64, riscv64, loongarch and powerpc the self-hosted backends skip fuzz tests
  entirely.
- **Debug, not ReleaseSafe.** The fuzz build stays Debug. Fuzzing the ReleaseSafe build missed a planted
  2-byte comparison in 400K runs that the Debug build found. The optimizer merges the comparisons that coverage
  feedback relies on. Debug keeps the safety checks of the release build.
- **Filters.** A test filter matches part of the qualified name. The filter `fuzz: ` keeps the fuzz tests of
  every file, plus the unnamed `test { ... }` blocks.
- **Limits.** `--fuzz=<limit>` limits each fuzz test to that many runs, and accepts K, M and G suffixes.
  Without a limit, the fuzzer runs until it is stopped and serves Zig's web UI.
- **A crash.** The build prints `error: test '<qualified name>' exited with code 1; input saved to '<cache>/f/crash'`
  and then exits with status 0. A fuzz test that panics prints `terminated with signal ABRT` in place of
  `exited with code 1`. The fuzzer keeps its corpus and that crash file under `f/` in the cache directory
  given by `--cache-dir`. The qualified name starts with the file's path from `src/`, without `.zig` and with
  `.` for `/`. For example `record.test.fuzz: ...`, or `sub.nested.test.fuzz: ...` for `src/sub/nested.zig`.
- **Saved inputs depend on draw order.** A saved input encodes each value the test drew, in order. It replays the
  same case only while the test draws in the same order. A changed generator turns old inputs into different
  cases, and a Zig upgrade may change the encoding.
- **Raw bytes are a poor start.** A planted 3-byte comparison on raw bytes was not found in 6M runs. The fuzz tests
  therefore build their inputs from fragments of realistic lines, with some random bytes mixed in.

## Layout

- `src/fuzz_support.zig`: loads a fuzz test's saved inputs, and holds the line generator the fuzz tests share.
- `src/<file>.zig`: each file's fuzz test, at its end. Its saved inputs are in `test/fuzz/corpus/<file>/`,
  where `<file>` is the path from `src/` without `.zig`, so `src/layout/versioned.zig` uses
  `corpus/layout/versioned/`.
- `build.zig`:
  - `build_options.fuzz_corpus_dir` points at `test/fuzz/corpus/`;
  - the `fuzz` step builds the fuzz tests (filter `fuzz: `) with LLVM.
- `test/fuzz/` (committed):
  - `README.md`;
  - `run.sh`;
  - `fuzz.just`;
  - `tests/run_test.sh`: the self-test of `run.sh`, with a stand-in for `zig`. `test/vm/selftest.sh` runs it
    next to the VM harness's own self-tests;
  - `corpus/<file stem>/<name>`: saved inputs, binary;
  - `corpus/.gitkeep`.
- `out/fuzz/` (ignored, like `out/vm/`; `FUZZ_OUT` overrides it, like `VM_OUT`):
  - `cache/`: Zig's cache for the fuzz build, including the fuzzer's corpus;
  - `crashes/<file stem>/<UTC time>`;
  - `runs/<UTC time>.log`.

## When a fuzz test crashes

1. `run.sh` moves the input to `out/fuzz/crashes/<file>/<time>` and prints the command that keeps it.
2. Copy it to `test/fuzz/corpus/<file>/<what it tests>`. `zig build test` now fails: this is the regression test.
3. Find the case. A temporary print in the fuzz test shows it when `zig build test` replays the input.
4. Write a unit test for the case, named by behaviour. It must fail.
5. Fix the code. Both tests pass. Commit the fix together with the unit test and the input. A fix for something a
   user could hit gets a `Fixed` release note.

Sometimes the rule was wrong rather than the code. Then fix the fuzz test instead, and don't keep the input.

## First fuzz tests and the rules they check

- **limine_conf:**
  - after a block is rewritten, every byte outside it is unchanged;
  - the result parses, with the same macro value;
  - the block holds exactly the new entries;
  - rewriting it again changes nothing;
  - every problem can be described.
- **cmdline:** read the way dracut reads a command line, because dracut mounts the root of a snapshot boot:
  - a snapshot's command line boots the snapshot's subvolume;
  - every other parameter and every other `rootflags` option of the base is kept;
  - the overlay and the appended parameters are added.

  Base command lines have balanced quotes. With an unbalanced quote, the kernel misparses the line too.

## How dracut reads `rootflags`

Verified on dracut 112 by running its `dracut-getarg` (`dracut-util`) with `CMDLINE` set:
- **Quotes.** It splits and unquotes parameters like the kernel's `next_arg` (`lib/cmdline.c`):
  - `rootflags="a b"c` gives `a b"c`;
  - `"rootflags=a"b` gives `a"b`.
- **Whitespace** is the kernel's `isspace`: ASCII whitespace and the byte 0xA0, the Latin-1 no-break space.
- **The last `rootflags` wins,** even a bare `rootflags` without a value, which gives an empty value.
- **`--` is not special.** dracut reads past it, unlike the kernel.

This turns up three bugs, fixed before the fuzz test of the command line is added:
- **A quoted value.** `rootflags="subvol=@,compress=zstd"` became `rootflags="subvol=@,compress=zstd",subvol=...`,
  and dracut hands btrfs the option `compress=zstd"`. limen now rewrites a quoted value inside its quotes, and
  recognizes a quoted parameter `"rootflags=..."`.
- **A bare `rootflags`** after the last `rootflags=...` made dracut read an empty value, which dropped the
  snapshot's `subvol=`. limen rewrites the last parameter named `rootflags`, with a value or without one.
- **A `rootflags` in `snapshot_cmdline_append`** came after limen's and replaced it. The config file now rejects
  it: limen sets `rootflags` in snapshot entries itself.

## Subvolume paths limen can't write

The snapshots subvolume's path comes from mountinfo and goes into `rootflags=` unquoted. Some characters can't be
written there:
- **A comma** splits btrfs mount options, and there is no escape.
- **A double quote** opens a quoted stretch that swallows the rest of the line.
- **Control characters** would break the limine.conf line.
- **Whitespace** splits the parameter. dracut reads a quoted value with spaces whole. But its `mount-root.sh`
  writes `rootflags` unescaped into an fstab line, and then remounts from that line. So quoting spaces waits until
  a VM test shows that boot works.

A snapshots subvolume path with whitespace, a comma, a double quote or a control character leaves snapshot support
inactive, with that reason in `capture`'s refusal. The fuzz test draws such paths too.
- **record:**
  - a text that is accepted is exactly what `format` writes;
  - a record that is written reads back equal.
- **config:**
  - a rejected file names a line that holds a setting, not a blank line or a comment;
  - an accepted file has absolute paths that start with `/`, and a macro name made of letters, digits and `_`;
  - in an accepted file, `title` and `limine_conf` don't start with `/`.
- **snapper:** any info.xml gives the snapshot's fields or none, and a date it gives is within the years 0 to 9999.
- **mountinfo:**
  - every mount it gives has non-empty fields;
  - the mount found for a path is a prefix of the path;
  - `subvolumePath` works for that mount.
- **os_release:** a title is non-empty, has no control characters, and neither starts with `/` or a space nor ends
  with a space. It becomes the `/<title>` line of limine.conf.
- **cli:** any list of arguments parses to help, the version, a command, or a usage error with a message.
- **time:**
  - a valid date from 1970 on prints back as snapper wrote it (its first 16 characters followed by ` UTC`);
  - with any zone rule and offset, printing a date never crashes.

## Later

- Fuzz tests for these, each added with its code:
  - the sync fixpoint;
  - the snapshots block renderer;
  - M3's restore-kernels.
- A filter argument for `just fuzz run`.
- Quoting subvolume paths with spaces, once a VM test shows that dracut's fstab line copes.
- Differential fuzzing of `limine_conf.parse` against a slow reference parser.
