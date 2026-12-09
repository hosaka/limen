# Cleanup from the M2 reviews

## Why

M3 adds `restore-kernels`, a fourth command that writes limine.conf. Before it lands, the leftovers the M2 reviews
deferred are cleared: the command layer is split so the new command has an obvious home, the duplicated helpers are
merged, and the known small bugs, confusing messages and missing tests are fixed. Each item below was checked against
`main` at b2e11c0.

## Goals

- `src/commands.zig` (1,611 lines) is split by responsibility, with no change in behaviour.
- One definition of each duplicated helper and constant.
- The small bugs and messages below behave as decided here.
- The missing tests exist.

## Non-goals

- New features or commands; anything from M3 or SPEC section 15.
- Records and store under `snapshots = off` or without the snapshots pair: SPEC 8 keeps them on purpose and the
  README explains how to remove them.
- The vfat `shortname=lower` VM item from M1.

## Anti-goals

- A refactor task that changes a single byte of any golden case's expected output.
- New messages that name `sudo`: limen's own output says "as root".

## Approaches

1. **One plan, refactor first, then fixes, then tests** (chosen). The split and the dedupe are pure moves whose
   proof is an unchanged golden suite; every later fix then lands in the new layout.
2. Fixes first, split last: each fix touches code that is about to move, so every fix is reviewed twice.
3. Fold the cleanup into the M3 plan: M3's review then mixes new behaviour with unrelated fixes.

The user approved the scope and approach 1 and asked to proceed without further questions.

## Decided behaviour

### Split of commands.zig (no behaviour change)

- `src/context.zig`: `Context`, `Exit`, `Mode`, `Outcome`. Every file imports them from here; no re-exports.
- `src/report.zig`: everything that formats or prints an outcome and is shared by sync and the snapshot commands:
  `Preface`, `finish`, `failRead`, `failWrite`, `failProblem`, `describeRefusal`, the read/lookup failure printers,
  `printNeedsRoot`, the drop and summary printers, `logOutcome`. Their unit tests move with them.
- `src/list_command.zig`: the `list` command and its helpers and tests.
- `src/init_command.zig`: the `init` command and its helpers and tests.
- `src/commands.zig` keeps the run machinery (`runLocked`, the snapshot-boot refusal, lock, log, snapshot
  environment, snapshot input) and `sync`.
- Shared test helpers exist once.

### Duplication (no behaviour change)

- One `findSnapshot` over a snapshot slice, one record lookup by number; every caller uses them.
- The two `inStore` functions get names that say what they check (a digest in the store or among pending captures;
  a store file by name and size).
- `snapshot_leaf` and `name_len` are declared once.
- Display paths on the ESP go through `state.espDisplayPath` (the dry-run lines in `snapshot_commands.zig` rebuild
  it by hand).
- The repeated out-of-memory message texts are named once each.

### Snapshot boot and the hook

- In a snapshot boot, limen takes the lock only to write its log line, and now does so silently: when the lock cannot
  be taken, there is no "another limen run holds …" or "could not lock …" message, the log line is left out, and the
  exit status is unchanged.
- When the kernel hook gave up the snapshots block (could not read the snapshot data) and the kernel part then fails,
  the log line keeps the snapshot note: the failure's outcome text followed by the existing suffix
  `, snapshot entries left as they are (could not read <path>: <reason>)`.

### Snapper plugin: stale record

- When the plugin refuses a capture over a reused snapshot number and removing the old record N then fails, the
  original refusal is kept. stderr shows the removal's own error line, then
  `limen: <refusal>, the old entry of snapshot <N> could not be removed`; the log line is
  `error: <refusal>, the old entry of snapshot <N> could not be removed: <the removal's error message>`.

### Reading snapshots

- The booted-snapshot check requires a path boundary after the snapshots subvolume: `@snapshots4/snapshot` is not
  snapshot 4.
- An `info.xml` that is a directory or larger than 64 KiB is treated like invalid metadata: the existing warning
  `limen: warning: <path> is not valid snapshot metadata, ignoring snapshot <N>`, and the run goes on.
- `capture N` of a snapshot whose `info.xml` is invalid prints only its error line
  (`limen: <path> is not valid, nothing was changed`), not also the warning for N. Warnings for other snapshots stay.
- The first capture fsyncs the directories that gain a new entry when `limen/`, `limen/store` and `limen/records`
  are created (the ESP root and `limen/`).

### Messages

- A capture that is refused prints only the refusal: the "already has an entry" lines for other numbers in the same
  command are printed only when the capture goes ahead.
- A dropped record whose entry is not in the current limine.conf (left over from a run whose deletion failed) prints
  `limen: removed the leftover record of snapshot <N>: <reason>` instead of `limen: dropped the entry of snapshot
  <N>: <reason>`. Summaries and log lines are unchanged.
- A size that rounds to 1024 MiB or more prints in GiB: 1023.5 MiB is `1.00 GiB`, not `1024 MiB`, for both rounding
  modes.

### Time zones (RFC 8536)

- Before the first transition, local time uses time type 0.
- After the last transition, or when the file has no transitions, local time follows the POSIX TZ string in the
  footer when there is one (`std<offset>[dst[<offset>][,<start>[/<time>],<end>[/<time>]]]` with `Jn`, `n` and
  `Mm.w.d` rules and the RFC 8536 extensions: hours from -167 to 167). Without a footer, the last transition's type
  applies, as today. A footer limen cannot parse is treated as absent.
- Tests use a hand-made slim TZif file with no transitions and the footer `CET-1CEST,M3.5.0,M10.5.0/3`.

### Tests

- Golden cases: `eliminate` in a snapshot boot; the hook's fallback followed by a kernel-side failure.
- VM: a scenario that corrupts one store file of a snapshot entry, boots that entry and expects the boot to fail
  with Limine's hash-mismatch message on the console.
- VM fixes: `snapshot-reserve.sh` fails clearly when the computed reserve is below 1 MiB; `snapshot-day.sh` pair
  descriptions match what the scenario runs; `snapshot-boot.sh` writes `default_entry` without passing the
  snapshot title through sed and fails clearly on a title Limine's entry path cannot name (one with a `/`); `snapshot-entries.sh` restores the mode `/.snapshots` had before the test.

## Constraints

- Golden cases (`testdata/sync/*.case`) stay byte-identical through the refactor tasks.
- No release notes: nothing has been released (no tags), and every affected feature is covered by an existing
  unreleased fragment.
- AGENTS.md conventions: Conventional Commits, minimal comments, `just lint` clean, never `--no-verify`.
- No distribution names in `src/`.

## Left to the builder

Exact function names in the new files, how the fsync reuses the store's directory-sync helper, how the planner marks
a drop whose entry is absent, and which kernel-side failure the new golden case uses.
