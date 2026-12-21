# Weekly fuzzing in CI, and fuzz tests for the running command line and version order

## Intent

An audit of the inputs limen reads found a fuzz test for every reader of outside input but two: `init.kernelCmdline`,
which turns `/proc/cmdline` into the macro value `limen init` writes into limine.conf, and `version.order`, which sorts
kernel versions taken from directory and file names. Both get one.

Fuzzing only runs when someone runs `just fuzz run` by hand. In this checkout, the last run logged in `out/fuzz/runs/`
is from 2026-12-15, and 28 commits to `src/` have landed since. A weekly CI job fuzzes main, so changes get fuzzed
without anyone having to remember. The CI runner is shared with other projects, so the job must not run long. It does
not need to be fast either.

## Goals

- `kernelCmdline` and `version.order` are fuzzed, with rules that hold for every input.
- CI fuzzes main once a week, for about 30 minutes, with the same command that is run locally.
- A crash found in CI leaves its input where it can be downloaded, and the fix follows the routine in
  `test/fuzz/README.md`.

## Non-goals

- A time limit for fuzzing. Zig's fuzzer takes only a run count, and no wrapper adds one.
- Fuzzing on several cores. With a run limit, Zig starts one fuzzer process, and the fuzzer levels off early (in the
  local logs, a second 3.4M runs on the kept cache found one more block).
- Keeping the fuzzer's corpus between CI runs, and skipping quiet weeks.
- Fuzz tests for the readers too simple to need one: the BootOrder and BootCurrent decoders, the store and snapshot
  number checks, the snapper plugin's four arguments, the `osrelease` trim, the icon's environment variables.
  `/etc/localtime` goes to `std.tz.Tz.parse`, which is Zig's.

## Anti-goals

- CI runs something other than what runs locally: a CI-only script, wrapper or flag.
- A crash in the weekly job blocks a pull request. The saved inputs that `zig build test` replays keep gating PRs, the
  weekly job does not.
- The job ties up the shared runner well past 30 minutes.

## Approaches

For the 30 minutes:

- **A time limit in `run.sh`** (`FUZZ_TIME`), stopping the run after 30 minutes. Dropped: Zig has no time limit, and
  this adds machinery that only CI would use.
- **`just fuzz run 500K` as it is.** Picked. It is the command run locally. The length follows from the run count, so it
  changes with the runner's speed and grows with every fuzz test added, and the number gets adjusted in `fuzz.yml` when
  it does.
- **A `jobs` parameter on the recipe** (`just fuzz run 500K 4`), several runs at once with their own `FUZZ_OUT`.
  Dropped: each run builds in its own cache, the crash check has to look in each, and more runs buy little once the
  fuzzer levels off. CI fuzzing doesn't need to be fast.

## Design

### The fuzz test of `init.zig`

The README allows one fuzz test per file, so `kernelCmdline` joins the existing test of `init.zig`, and the test gets a
name that says both. It also draws a `/proc/cmdline` text and runs `kernelCmdline` on it:

- The result is null when only blanks and loader parameters (`BOOT_IMAGE=`, `initrd=`) remain.
- Otherwise it is a value `--cmdline` accepts (not blank, no `\r` or `\n`), it has no loader parameter, and the other
  parameters are kept in order.

The result then becomes the command line the test passes to `prepare`, in place of the three fixed ones it draws today.

This finds a known inconsistency: `--cmdline` refuses `\r` and `\n` (`src/cli.zig:170`), while `kernelCmdline` stops at
the first `\n` and keeps a `\r`. The fix: `kernelCmdline` stops at the first `\r` as it stops at `\n`, which also covers
a command line that ends in `\r\n`. It comes with a unit test, the saved input, and a `Fixed` release note, as the
routine in `test/fuzz/README.md` says.

### The fuzz test of `version.zig`

A new fuzz test at the end of `src/version.zig`, on versions drawn from realistic fragments (digit runs with and without
leading zeros, `.`, `-`, `_`, `rc`, `arch`, `lts`) and random bytes. The order is antisymmetric, equal only for equal
bytes, and transitive over three drawn versions. A brute-force check of every string of up to four characters from
`0`, `1`, `a` and `.` found no violation, so the test is expected to pass and guard the order from here on.

### `fuzz.yml`

- **Triggers:** a weekly `schedule`, Sundays at 18:00 UTC (Monday 03:00 in Japan), and `workflow_dispatch`. A schedule
  runs on the default branch.
- **Job:** on `linux-amd64`, in the same Void container with the same `zig0.17` as the `unit` job of `ci.yml`, and with
  `just` from mise as that job gets it. It runs `just fuzz run 500K`. 100K runs per test took about 5 minutes locally,
  so 500K should come to about 25 minutes plus the build. The first CI run shows the runner's speed, and the number is
  adjusted then. `timeout-minutes` is a backstop above that, not the limit.
- **On failure:** it uploads `out/fuzz/crashes/` and `out/fuzz/runs/` as an artifact, with the `upload-artifact` pin of
  the `vm` job.

### Docs

- `test/fuzz/README.md` and the testing section of `docs/SPEC.md` stop saying that CI never fuzzes.
- `.forgejo/README.md` gets a row for `fuzz.yml`.
- The `Fixed` note for the `\r` is the only release note. The CI change needs none.

## Left to the builder

- The test's new name, the fragments the draws use, and where the new draws go in the existing test of `init.zig`.
- How the job gets `just` from mise without installing every tool in `mise.toml`.
- The packages the job needs for `run.sh` (`flock` from util-linux, `tput` from ncurses).
- The exact `timeout-minutes`.

## Verification

- `zig build test` passes, and `just fuzz run 100K` finds no crash after the `\r` fix.
- Each new rule is shown to work by planting a bug once and seeing the fuzzer find it, then reverting.
- `fuzz.yml` is dispatched once on a branch with a planted bug: the run fails and the artifact holds the crash input.
  A dispatch on main without the bug then passes, and its duration sets the run count.
