# Fuzzing

## What it is

limen reads text it does not control, so the pure readers and rewriters in `src/` have fuzz tests on Zig's built-in fuzzer. They sit at the end of the files they test. `zig build test` replays the inputs saved in `test/fuzz/corpus/`. CI fuzzes main once a week with `just fuzz run 500K` (`.forgejo/workflows/fuzz.yml`), and a run that crashes uploads the input as the artifact `fuzz-crashes`.

## Running

```
just fuzz run 1M
```

The limit is the number of runs per fuzz test, as Zig takes it (`200K`, `1M`). With no limit, the fuzzer runs until Ctrl-C and serves Zig's web UI. The exit status is 0 when no fuzz test crashed, 1 after keeping a crash, and non-zero when the build fails.

A run with a limit is one fuzzer process on one CPU core. With no limit, Zig starts one fuzzer process per CPU core. To fuzz with a limit on several cores, start several runs at once, each with its own `FUZZ_OUT`.

With a limit, Zig's closing FUZZING REPORT names one fuzz test. Its run and coverage counts cover every fuzz test in the build, because Zig prints one entry per run step and all fuzz tests run in one test binary.

`out/fuzz/` holds:
- `cache/`: Zig's cache for the fuzz build, including the fuzzer's own corpus;
- `runs/`: the output of every run, `<UTC time>.log`;
- `crashes/`: the inputs that crashed a fuzz test, `<file>/<UTC time>`.

`FUZZ_OUT` moves `out/fuzz/`, a relative one counts from the directory you run the script or `just` in, and `ZIG` names the zig to use. `test/fuzz/clean.sh` (`just fuzz clean`) removes `cache/` and the logs in `runs/` and keeps `crashes/`. A run holds `lock` in the output directory, and clean leaves the directory alone while it does.

The fuzz build is Debug with LLVM. The default x86_64 backend records no coverage, so `--fuzz` fails on it. ReleaseSafe is no option either, its optimizer merges the comparisons that the coverage feedback relies on, and the fuzzer then misses bugs that the Debug build finds.

## Writing a fuzz test

- Name it `fuzz: <behaviour>` and put it at the end of the file, one per file.
- Call `std.testing.fuzz` once with `.corpus = try fuzz_support.corpus(arena, @src())`. The saved inputs of `src/<file>.zig` are in `corpus/<file>/`.
- Let `testOne` make its own arena over `std.testing.allocator` and free it before returning. The runner checks each input for leaks.
- Draw realistic fragments with `fuzz_support.lines` rather than raw bytes. The fuzzer rarely finds a three byte token in raw bytes.
- Check rules that hold for every input, not examples. The unit tests hold the examples.
- Plant a bug once to see the fuzzer find it, then revert.

## When a fuzz test crashes

1. `run.sh` moves the input to `out/fuzz/crashes/<file>/<time>` and prints the command that keeps it. An input from CI comes from the artifact `fuzz-crashes`, under `crashes/`.
2. Copy it to `test/fuzz/corpus/<file>/<what it tests>`. `zig build test` now fails: this is the regression test.
3. Find the case. A temporary print in the fuzz test shows it when `zig build test` replays the input.
4. Write a unit test for the case, named by behaviour. It must fail.
5. Fix the code. Both tests pass. Commit the fix together with the unit test and the input. A fix for something a user could hit gets a `Fixed` release note.

Sometimes the rule was wrong rather than the code. Then fix the fuzz test instead, and don't keep the input.

## Saved inputs

An input encodes the draws of the fuzz test in order. Changing the draws of a fuzz test, or upgrading Zig, turns an input into a different case. The unit test written with each fix is what keeps a bug fixed, not the input. Old inputs stay as starting points for the fuzzer.
