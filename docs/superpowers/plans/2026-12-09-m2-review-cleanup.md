# Cleanup from the M2 Reviews Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Split `src/commands.zig`, merge duplicated helpers, and fix the small bugs, messages and test gaps the M2 reviews deferred, before M3.

**Architecture:** Two pure refactor tasks first (split, dedupe), proven by an unchanged golden suite and an unchanged test count. Then behaviour fixes grouped by the code they touch, then the VM test fixes.

**Tech Stack:** Zig 0.17.1 (`ZIG=zig0.17`), golden cases in `testdata/sync/*.case`, QEMU VM scenarios in `test/vm/void/scenarios/`.

**Spec:** `docs/superpowers/specs/2026-12-09-m2-review-cleanup-design.md` (product behaviour: `docs/SPEC.md`).

## Global Constraints

- Tasks 1 and 2 change no behaviour: no `testdata/sync/*.case` file changes, and `ZIG=zig0.17 just test` reports `226/226 tests passed` before and after.
- Snapshot-boot lock: no lock message at all; log line left out when the lock cannot be taken; exit status unchanged.
- Hook log after fallback and a kernel-side failure: `<the failure's outcome text>, snapshot entries left as they are (could not read <path>: <reason>)`.
- Stale-record removal failure, stderr second line: `limen: <refusal>, the old entry of snapshot <N> could not be removed`; log outcome: `error: <refusal>, the old entry of snapshot <N> could not be removed: <the removal's error message>`.
- Invalid or unreadable-as-metadata info.xml warning (existing text): `limen: warning: <path> is not valid snapshot metadata, ignoring snapshot <N>`.
- Leftover record line: `limen: removed the leftover record of snapshot <N>: <reason>`.
- Sizes that round to 1024 MiB or more print as GiB with two decimals (`1.00 GiB`), in both rounding modes.
- Slim TZif test fixture footer, verbatim: `CET-1CEST,M3.5.0,M10.5.0/3`.
- limen's own output never names `sudo`; it says "as root".
- No release notes (nothing is released yet; existing unreleased fragments cover every feature touched).
- No distribution names in `src/`. Conventional Commits. Minimal comments (AGENTS.md). `just lint` clean. Never `--no-verify`.
- Commit unsigned: `git -c commit.gpgsign=false commit`. Never `git stash`, `git checkout`, `git reset`, or any history rewrite.
- After editing a `.case` file, if the test run seems to ignore it, `rm -rf .zig-cache` and run again.

## Review Focus

- `info.xml` softening must cover only a directory and an oversize file: a permission error must still propagate, because `limen list` without root relies on it to print its "could not read …, re-run as root" line.
- The quiet snapshot-boot lock must not quiet the lock anywhere else: `sync`, `capture`, `eliminate` and the hook outside a snapshot boot still print `another limen run holds …`.
- A TZ footer limen cannot parse (garbage, truncated rule) must fall back to the last transition's type, never crash or print a wrong time silently from a half-parsed rule.
- The leftover-record line must appear only when the current limine.conf has no entry for that snapshot; an ordinary drop keeps `dropped the entry of snapshot <N>`.
- Deferring the "already has an entry" lines must not lose them when the capture goes ahead, nor change their order relative to the rest of the output in any existing golden case.

---

### Task 1: Split commands.zig

**Files:**
- Create: `src/context.zig`, `src/report.zig`, `src/list_command.zig`, `src/init_command.zig`
- Modify: `src/commands.zig`, `src/snapshot_commands.zig`, `src/main.zig` (dispatch and the `test {}` import list), `src/sync_cases_test.zig`

**Interfaces:**
- Produces: `context.zig`: `Context`, `Exit`, `Mode`, `Outcome` (moved unchanged). Every user imports them from `context.zig`; `commands.zig` does not re-export them.
- Produces: `report.zig` (pub where another file uses it): `Preface`, `finish`, `failRead`, `failWrite`, `failProblem`, `describeRefusal`, `writeRefusal`, `describeProblem`, `printConfLookupFailure`, `readFailureMessage`, `printOpenFailure`, `printMissingEsp`, `printNeedsRoot`, `printKernelWarnings`, `dropReasonText`, `plural`, `printDrops`, `startPart`, `printSnapshotSummary`, `printPlannedRemovals`, `printSnapshotDecisions`, `hasEntry`, `isDropped`, `logOutcome`, `printUpdatedEfi`, `printDefaultKernel`, and the unit tests that exercise them.
- Produces: `list_command.zig`: `pub fn list(ctx: *const Context) Exit` with `printListReadFailure`, `listCanSkipSnapshots`, `ListedState`, `Managed`, `managedSnapshots`, `readListedSnapshots`, `storeBytes`, `readBootedKernel` and the list tests.
- Produces: `init_command.zig`: `pub fn init(ctx: *const Context, cmdline_arg: ?[]const u8) Exit` with `InitJob`, `initLocked`, `describeAdded`, `printInitHint` and the init tests (`runInit`, `runInitLive`, `expectInitWarnings`, `expectInitAdded` move along).
- `commands.zig` keeps: `runLocked`, `refuseInSnapshotBoot`, `refuseSnapshotBoot`, `acquireLock`, `appendLog`, `snapshotEnvironment`, `sync`, `SyncJob`, `syncLocked`, `SnapshotRead`, `readSnapshotInput`, `activeSnapshotInput`, and the sync tests.
- Test helpers used by more than one file (`writeFile`, `populate`, `populateBare`, `Captured`, `runSync`) exist once, `pub` in one file, imported by the others.

- [ ] **Step 1:** Record the baseline: `ZIG=zig0.17 just test 2>&1 | grep 'tests passed'` → `226/226 tests passed`.
- [ ] **Step 2:** Move the declarations as listed. Pure moves plus import/visibility changes; no renames, no logic edits.
- [ ] **Step 3:** Run `ZIG=zig0.17 just test` → `226/226 tests passed`; `git diff --stat -- testdata` → empty; `just lint` → all pass.
- [ ] **Step 4:** Commit: `refactor: split commands.zig into context, report, list and init files`

### Task 2: Merge duplicated helpers

**Files:**
- Modify: `src/snapshots.zig`, `src/snapshot_commands.zig`, `src/plan.zig`, `src/state.zig`, `src/store.zig`, `src/report.zig`, `src/commands.zig` (and any caller)

**Interfaces:**
- Produces: `snapshots.findSnapshot(found: []const Snapshot, num: u32) ?Snapshot` (pub), used by `snapshots.zig` and `snapshot_commands.zig`.
- Produces: `store.findRecord(records: []const Stored, num: u32) ?record.Record` (pub), replacing `plan.findRecord` and `snapshot_commands.hasRecord` (callers test `!= null`).
- Produces: the two `inStore` functions renamed: in `snapshots.zig` `digestStored` (digest in the store or among pending captures); in `snapshot_commands.zig` `storeHasFile` (a store file by name and size).
- Produces: `snapshots.snapshot_leaf` (pub) used by `state.zig`; `snapshots.zig` uses `store.name_len` instead of its own `name_len`.
- Produces: the dry-run lines in `snapshot_commands.zig` (around line 236–251) build ESP paths with `state.espDisplayPath`.
- Produces: in `report.zig`, one named constant per repeated out-of-memory message text (`could not read the system state: out of memory`, `planning failed: out of memory, nothing was changed`), used everywhere that text appears.

- [ ] **Step 1:** Make the changes above; output stays byte-identical.
- [ ] **Step 2:** `ZIG=zig0.17 just test` → `226/226 tests passed`; `git diff --stat -- testdata` → empty; `grep -n "fn inStore\|fn hasRecord\|fn findRecord" src/*.zig` shows only `store.findRecord`; `just lint` → all pass.
- [ ] **Step 3:** Commit: `refactor: merge the duplicated snapshot and record lookups`

### Task 3: Snapshot boot lock and the hook's log note

**Files:**
- Modify: `src/commands.zig`
- Test: `src/commands.zig` (unit), `testdata/sync/eliminate-snapshot-boot.case`, `testdata/sync/snapshots-hook-unreadable-kernel-failure.case`

**Interfaces:**
- Consumes: `runSync` test helper (Task 1) with its `lock_timeout` and `running_cmdline` parameters.

- [ ] **Step 1: Write the failing tests**
  - Unit test "a snapshot boot with the lock held prints only the refusal": hold the lock (`lock.acquire`) in the test, run the hook (`mode = .hook`) with a `running_cmdline` that boots snapshot 3 and a short `lock_timeout`; expect exit `.ok`, stderr exactly `limen: warning: booted into snapshot 3, the ESP was not changed\n`, and no log file line.
  - Golden `eliminate-snapshot-boot.case`: like `error-snapshot-boot.case`, command `eliminate 3`; `--- error` exactly `limen: booted into snapshot 3, the ESP was not changed`; tree unchanged.
  - Golden `snapshots-hook-unreadable-kernel-failure.case`: hook mode, a malformed `records/3` (as in `snapshots-hook-unreadable-state.case`) plus a kernel-side failure the harness can produce (for example a directory at `boot/EFI/limine/limine.conf.old`, so the write fails); `--- log` ends with `, snapshot entries left as they are (could not read /boot/limen/records/3: malformed record)`; tree unchanged.
- [ ] **Step 2:** Run `ZIG=zig0.17 just test` → the three new tests fail.
- [ ] **Step 3:** `refuseInSnapshotBoot` takes the lock without printing (a quiet variant of `acquireLock`, same timeout). `syncLocked` appends `preface.log_suffix` to `outcome.text` on every failure after the fallback (problem, write failure).
- [ ] **Step 4:** `ZIG=zig0.17 just test` → all pass; `just lint` → pass.
- [ ] **Step 5:** Commit: `fix: keep snapshot-boot runs quiet about the lock and the hook's log note on failure`

### Task 4: Stale record removal keeps the refusal

**Files:**
- Modify: `src/snapshot_commands.zig` (`removeStaleRecord`)
- Test: `testdata/sync/plugin-create-post-stale-record-removal-fails.case` (or a unit test if the harness cannot make the removal fail)

- [ ] **Step 1: Write the failing test:** start from `plugin-create-post-stale-record-refused.case`, make the removal's write fail (for example a directory at `boot/EFI/limine/limine.conf.old`). Expect stderr: the removal's own error line, then `limen: not enough space on /boot for snapshot 5: 2 MiB short of the reserve of 3 MiB, the old entry of snapshot 5 could not be removed`; log `snapper-plugin: error: not enough space on /boot for snapshot 5: 2 MiB short of the reserve of 3 MiB, the old entry of snapshot 5 could not be removed: <the removal's error message>`; plugin exit as today for a failed write.
- [ ] **Step 2:** Run it → fails.
- [ ] **Step 3:** In `removeStaleRecord`, when `planAndFinish` fails, print the second line and set `outcome.text` as in Global Constraints (the removal's message is its `outcome.text` without the `error: ` prefix).
- [ ] **Step 4:** `ZIG=zig0.17 just test` → pass; `just lint` → pass.
- [ ] **Step 5:** Commit: `fix: keep the plugin's refusal when removing a stale record fails`

### Task 5: Reading snapshots

**Files:**
- Modify: `src/snapshots.zig` (`snapshotNumber`), `src/state.zig` (`readSnapshots`), `src/snapshot_commands.zig` (capture of an invalid info.xml), `src/execute.zig` and/or `src/store.zig` (first-capture fsync)
- Test: unit tests in those files; `testdata/sync/capture-invalid-info.case` (expected error changes)

- [ ] **Step 1: Write the failing tests**
  - `snapshots.zig` "a subvolume that only starts with the snapshots prefix is not a snapshot": `snapshotNumber("/@snapshots4/snapshot", "/@snapshots")` → `null`; `snapshotNumber("/@snapshots/4/snapshot", "/@snapshots")` → `4`.
  - `state.zig` "an info.xml that is a directory or too large is ignored with a warning": snapshot 4 with `info.xml/` as a directory, snapshot 5 with a 64 KiB + 1 byte `info.xml`, snapshot 6 valid; expect the read to succeed, 4 and 5 with `info == null`, two warnings in the verbatim warning text, 6 parsed.
  - `capture-invalid-info.case`: `--- error` becomes exactly `limen: /.snapshots/7/info.xml is not valid, nothing was changed` (the warning line goes).
  - First-capture fsync: a unit test in `execute.zig` or `store.zig` that a first capture into an ESP without `limen/` succeeds and leaves `limen/store` and `limen/records` in place (the fsync itself is reviewed by reading).
- [ ] **Step 2:** Run → the new assertions fail.
- [ ] **Step 3:** Implement: a path boundary check in `snapshotNumber`; in `readSnapshots`, `IsDir` and the over-limit error from `readFileAlloc` become "invalid metadata" (warning, `info = null`) while every other error still propagates; the capture of N suppresses only N's invalid-metadata warning; after creating `limen/store` or `limen/records` for the first time, fsync the ESP root and `limen/` with the store's existing directory-sync helper.
- [ ] **Step 4:** `ZIG=zig0.17 just test` → pass; `just lint` → pass.
- [ ] **Step 5:** Commit: `fix: read snapshot metadata more carefully and sync new store directories`

### Task 6: Messages

**Files:**
- Modify: `src/snapshot_commands.zig` (`planCapture`, `reportAlready`), `src/snapshots.zig` (`Drop`), `src/plan.zig`, `src/report.zig` (`printDrops`), `src/list.zig` (`formatSizeRounded`)
- Test: unit tests in `list.zig` and `report.zig`; new golden cases `capture-already-and-refused.case`, `snapshots-leftover-record.case`

- [ ] **Step 1: Write the failing tests**
  - `list.zig`: `formatSize(1023.5 MiB)` → `1.00 GiB`; `formatSizeRoundedUp(1 GiB - 1)` → `1.00 GiB`; `formatSize(1023 MiB)` → `1023 MiB`; `formatSize(1 GiB)` → `1.00 GiB` (unchanged).
  - `capture-already-and-refused.case`: `capture 3 4` where 3 has an entry and 4 is refused by the reserve; stdout empty; `--- error` only the refusal line; tree unchanged.
  - `snapshots-leftover-record.case`: `sync` with a record N for a deleted snapshot whose entry is not in limine.conf's snapshots block; stdout has `limen: removed the leftover record of snapshot <N>: snapshot deleted` and no `dropped the entry of snapshot <N>` line; the summary and log lines read as for an ordinary drop.
- [ ] **Step 2:** Run → fail.
- [ ] **Step 3:** Implement: print the "already" lines after the plan succeeds (the all-already early exit stays as is); `Drop` gains a field the planner sets when the current snapshots block has no entry for the snapshot, and `printDrops` picks the line from it; `formatSizeRounded` switches to GiB when the rounded MiB value reaches 1024.
- [ ] **Step 4:** `ZIG=zig0.17 just test` → pass (every existing golden unchanged); `just lint` → pass.
- [ ] **Step 5:** Commit: `fix: clearer capture, drop and size messages`

### Task 7: Time zones per RFC 8536

**Files:**
- Modify: `src/time.zig`
- Create: `testdata/tz/Europe-Berlin-slim` (binary TZif v2: no transitions, one time type CET +3600 non-DST, footer `CET-1CEST,M3.5.0,M10.5.0/3`; build it once with a throwaway script, commit only the file)

**Interfaces:**
- Produces: `fn footerOffset(footer: []const u8, unix: i64) ?i64` in `time.zig` (null when the footer cannot be parsed).

- [ ] **Step 1: Write the failing tests** (`time.zig`)
  - "a slim zone follows its footer": with `Europe-Berlin-slim`, `formatLocal` of `2026-07-01 12:00:00` UTC → `2026-07-01 14:00`; `2026-12-08 02:37:00` → `2026-12-08 03:37`; `2026-03-29 00:59:00` → `2026-03-29 01:59`; `2026-03-29 01:00:00` → `2026-03-29 03:00`; `2026-10-25 00:59:00` → `2026-10-25 02:59`; `2026-10-25 01:00:00` → `2026-10-25 02:00`.
  - "footer rules": `footerOffset("AEST-10AEDT,M10.1.0,M4.1.0/3", 2026-01-15 00:00 UTC)` → `39600`, at `2026-07-01 00:00 UTC` → `36000`; `footerOffset("JST-9", …)` → `32400`; `footerOffset("<-02>2<-01>,M3.5.0/-1,M10.5.0/0", 2026-07-01 00:00 UTC)` → `-3600`; in leap year 2028, `footerOffset("XST-1XDT,J60/0,J300/0", 2028-02-29 22:59:59 UTC)` → `3600` and at `2028-02-29 23:00:00 UTC` → `7200` (J60 is 1 March, leap day not counted), while `footerOffset("XST-1XDT,59/0,299/0", 2028-02-28 22:59:59 UTC)` → `3600` and at `2028-02-28 23:00:00 UTC` → `7200` (zero-based 59 is 29 February); `footerOffset("garbage", …)` → `null`; `footerOffset("CET-1CEST,M3.5", …)` → `null`.
  - "before the first transition, time type 0 applies": an in-memory `std.tz.Tz` with one transition and type 0 marked DST; a time before the transition gets type 0's offset.
  - The existing Asia-Tokyo tests stay unchanged.
- [ ] **Step 2:** Run → fail.
- [ ] **Step 3:** Implement `footerOffset` (POSIX TZ: std name and offset, optional dst name and offset defaulting to std + 1 h, `Jn` / `n` / `Mm.w.d` rules with optional `/time`, default 02:00, RFC 8536 hours -167..167, quoted `<…>` names) and use it in `offsetAt` after the last transition and when there are none; before the first transition use `tz.timetypes[0]`.
- [ ] **Step 4:** `ZIG=zig0.17 just test` → pass; `just lint` → pass.
- [ ] **Step 5:** Commit: `fix: follow the time zone's rule after its last transition`

### Task 8: VM scenarios

**Files:**
- Create: `test/vm/void/scenarios/store-corruption.sh`
- Modify: `test/vm/void/scenarios/snapshot-reserve.sh`, `snapshot-day.sh`, `snapshot-boot.sh`, `snapshot-entries.sh`; `test/vm/void/lib.sh` or `test/vm/lib.sh` for anything shared (for example `console_tail`)

- [ ] **Step 1:** `store-corruption.sh`: create a snapshot with an entry, overwrite one byte inside its store vmlinuz, make its entry the `default_entry`, reboot; expect the guest not to come back and the console to show Limine's hash-mismatch message (observe the exact text once, assert its stable part). A reboot whose failure is the expected outcome must not count as a scenario failure; wait on the console, not 180 s for ssh.
- [ ] **Step 2:** `snapshot-reserve.sh`: after computing the reserve, `fail` with a message naming the free space and file sizes when it is below 1.
- [ ] **Step 3:** `snapshot-day.sh`: pair descriptions `limen-day 2` and `limen-day 3` instead of `xbps-install -Su`.
- [ ] **Step 4:** `snapshot-boot.sh`: write the `default_entry` line without passing the title through sed (for example `printf` and a temporary file), and `fail` clearly when the title contains `/`, which Limine's entry path cannot name.
- [ ] **Step 5:** `snapshot-entries.sh`: read the mode of `/.snapshots` before the `chmod 750` and restore that mode instead of `755`.
- [ ] **Step 6:** `just vm test void` → all scenarios pass (10, including `store-corruption`); `just lint` → pass.
- [ ] **Step 7:** Commit: `test: corrupt a store file in the VM and tidy the snapshot scenarios`
