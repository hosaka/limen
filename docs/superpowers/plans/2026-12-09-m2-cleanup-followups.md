# Follow-ups to the M2 Review Cleanup Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Clear the nine small items the M2 review cleanup deferred, before M3.

**Architecture:** Five tasks, each grouped by the area of code it touches:
1. a test-helper move, proven by an unchanged test count;
2. single sources for repeated text, proven by unchanged golden cases;
3. the snapshot read path;
4. time zone footers;
5. a VM scenario.

**Tech Stack:** Zig 0.17.1 (`ZIG=zig0.17`), golden cases in `testdata/sync/*.case`, QEMU VM scenarios in `test/vm/void/scenarios/`.

**Spec:** `docs/superpowers/specs/2026-12-09-m2-cleanup-followups-design.md` (product behaviour: `docs/SPEC.md`).

## Global Constraints

- **No `.case` file changes** in any task. `ZIG=zig0.17 just test` reports `237/237 tests passed` after Task 1, `238/238` after Tasks 2 and 3, and `239/239` after Task 4.
- **Stale-record removal failure (unchanged text):**
  - stderr, second line: `limen: <refusal>, the old entry of snapshot <N> could not be removed`;
  - log outcome: `error: <refusal>, the old entry of snapshot <N> could not be removed: <the removal's error message>`.
- **info.xml size:** a file of at most 65536 bytes is read; a larger one gets the existing warning `limen: warning: <path> is not valid snapshot metadata, ignoring snapshot <N>`.
- **POSIX quoted zone names:** `<`, then three or more characters each in `A-Za-z0-9+-`, then `>`.
- **Output:** limen's own output never names `sudo`; it says "as root".
- **No release notes:** nothing is released yet.
- **Code rules:**
  - no distribution names in `src/`;
  - Conventional Commits;
  - minimal comments (AGENTS.md);
  - `just lint` clean;
  - never `--no-verify`.
- **Git:**
  - commit unsigned with `git -c commit.gpgsign=false commit`;
  - never `git stash`, `git checkout`, `git reset`, or any history rewrite.
- **Golden cache:** after editing a `.case` file, if the test run seems to ignore it, `rm -rf .zig-cache` and run again.
- **VM runs:** run them in the foreground with a long timeout, and leave no background processes behind.

## Review Focus

- `failWithCause` must keep the cause when the earlier text has no `error: ` prefix (a refusal's text), not drop it.
- The quiet capture read must stay quiet only for the numbers being captured: `sync`, `list`, `eliminate` and the plugin still warn about every invalid `info.xml`.
- A footer whose quoted name fails the new check must fall back to the last transition, never crash.
- An `info.xml` of 65537 bytes must still be skipped with the warning; only the boundary moves.
- The VM scenario must prove `shortname=lower` is in effect (mount option and `efi` listing) before it asserts anything about limen.

---

### Task 1: Move the shared test helpers into test_support.zig

**Files:**
- Create: `src/test_support.zig`
- Modify:
  - `src/commands.zig` (helpers at 220–244, `active_live` at 445);
  - `src/report.zig` (drop its `commands` import);
  - `src/init_command.zig`;
  - `src/list_command.zig`;
  - `src/esp.zig` (`put` at 98);
  - `src/state.zig` (`put` at 349);
  - `src/sync_cases_test.zig` (`writeFile` at 149).

**Interfaces:**
- Produces `src/test_support.zig`, with these public items, moved verbatim from `commands.zig`:
  - `stale_conf`, `synced_conf`, `conf_path`;
  - `writeFile(dir: Dir, path: []const u8, data: []const u8) !void`;
  - `populate(dir: Dir, with_run: bool, with_log: bool) !void`;
  - `active_live: snapshots.Live`.

  It imports only `std` and `snapshots.zig`.
- `commands.zig` keeps `Captured` and `runSync`, still `pub`: `init_command.zig`'s tests use `commands.runSync`.

- [ ] **Step 1:** Create `src/test_support.zig` and remove the six items from `commands.zig`. Point every user at `test_support.<name>`:
  - `commands.zig`'s own tests;
  - `report.zig`, `init_command.zig`, `list_command.zig`.

  `report.zig` then has no `@import("commands.zig")` at all.
- [ ] **Step 2:** Delete the identical helpers `esp.zig` `put`, `state.zig` `put` and `sync_cases_test.zig` `writeFile`. Their callers use `test_support.writeFile`. `state.zig`'s `populate(root, esp_efi_name)` stays.
- [ ] **Step 3:** Run these checks.
  - `ZIG=zig0.17 just test` → `237/237 tests passed`.
  - `grep -n 'commands' src/report.zig` → no output.
  - `grep -n 'fn put(\|fn writeFile(' src/*.zig` → only `src/test_support.zig`.
  - `just lint` → clean.
- [ ] **Step 4:** Commit `refactor: move the shared test helpers into test_support.zig`.

### Task 2: One source for repeated text

**Files:**
- Modify:
  - `src/context.zig` (`Outcome`);
  - `src/snapshot_commands.zig` (`removeStaleRecord` at ~430; dry-run copy lines at ~229–236);
  - `src/snapshots.zig` (`renderEntry` at ~344);
  - `src/plan.zig` (`blockHasEntry` at ~157);
  - `src/commands.zig` (`syncLocked`'s `planSync` catch);
  - `docs/SPEC.md` (~713–717).
- Test: `src/context.zig`.

**Interfaces:**
- Produces:
  - `Outcome.failWithCause(self: *Outcome, ctx: *const Context, comptime fmt: []const u8, args: anytype) Exit`;
  - `snapshots.entry_title_start` (a comptime format string, `"//{d}  "`).

- [ ] **Step 1: Write the failing test** in `src/context.zig`, `test "failWithCause logs the earlier failure as the cause"`. Build a `Context` as `commands.runSync` does, with a `testing.tmpDir` root and `Io.Writer.Allocating` for `err`. The test does:
  - `_ = outcome.fail(&ctx, "could not write {s}", .{"/boot/limen/records/4"});`
  - expect `outcome.failWithCause(&ctx, "snapshot {d} was not captured", .{4})` to return `Exit.failure`;
  - expect `err` to equal `"limen: could not write /boot/limen/records/4\nlimen: snapshot 4 was not captured\n"`;
  - expect `outcome.text` to equal `"error: snapshot 4 was not captured: could not write /boot/limen/records/4"`;
  - then, on a fresh `Outcome` with `.text = "snapshot support is not active"` (a refusal's text, no prefix), call `failWithCause(&ctx, "x", .{})` and expect `outcome.text` to equal `"error: x: snapshot support is not active"`.
- [ ] **Step 2: Run it.** `ZIG=zig0.17 just test` fails to compile because `failWithCause` does not exist.
- [ ] **Step 3: Implement `failWithCause`.** It prints `limen: <message>\n` to `ctx.err` and sets `text` to `error: <message>: <cause>`. `<cause>` is the earlier `text` without its `error: ` prefix, when it has one. Then it returns `.failure`. Its out-of-memory fallbacks mirror `fail`'s. `fail` and `failWithCause` share one private `error_prefix` constant.
- [ ] **Step 4:** `removeStaleRecord`'s failure branch becomes `return outcome.failWithCause(ctx, "{s}, the old entry of snapshot {d} could not be removed", .{ why, num });`. Its hand-built message, print, prefix strip and allocPrint go.
- [ ] **Step 5:** Add `pub const entry_title_start = "//{d}  ";` to `snapshots.zig`. Its doc comment says the planner looks for it to tell whether limine.conf still has a snapshot's entry. Use it in `renderEntry` (`w.print(entry_title_start, …)`) and in `plan.zig` `blockHasEntry` (`std.fmt.bufPrint(&prefix_buffer, snapshots.entry_title_start, …)`).
- [ ] **Step 6:** In `syncLocked`, the `planSync` catch becomes `return withLogSuffix(ctx, outcome, preface, outcome.fail(ctx, report.plan_out_of_memory, .{}));`. There is no test: the path needs an allocation failure inside `planSync`. The other two exits already go through `withLogSuffix`.
- [ ] **Step 7:** In the dry-run copy lines, compute the display paths of `store.store_dir` and `store.records_dir` once, before the `store_copies` and `record_writes` loops, not inside them.
- [ ] **Step 8:** In `docs/SPEC.md`, rewrap the paragraph that contains `store-corruption.sh` (it starts "The hash suffix is BLAKE2b-512"). Change no words, and keep every line at 117 characters or fewer, like its neighbours.
- [ ] **Step 9: Verify.**
  - `ZIG=zig0.17 just test` → `238/238 tests passed`.
  - `git diff --stat main -- testdata` → empty.
  - `just lint` → clean.
- [ ] **Step 10: Commit** in two commits:
  - `refactor: write the log's error prefix and the snapshot title start in one place` (Steps 1–7);
  - `docs: rewrap the store corruption paragraph of the spec` (Step 8).

### Task 3: The snapshot read path

**Files:**
- Modify:
  - `src/context.zig` (drop `quiet_invalid`);
  - `src/commands.zig` (`readSnapshotInput` at ~129, its call at ~194);
  - `src/snapshot_commands.zig` (`prepare` at 118, calls at 62, 262, 451; `CaptureJob.run` at ~257);
  - `src/state.zig` (`readSnapshots`' `readFileAlloc` limit at ~232; test at ~542).

**Interfaces:**
- Consumes `test_support.writeFile` (Task 1).
- Produces:
  - `commands.readSnapshotInput(ctx, target, input, env, with_modules: bool, quiet_invalid: []const u32, failure)`;
  - `snapshot_commands.prepare(ctx, mode, target, conf, env, with_modules: bool, quiet_invalid: []const u32, outcome)`.

- [ ] **Step 1:** Remove `Context.quiet_invalid`. Add the `quiet_invalid` parameter, placed right after `with_modules`, to `readSnapshotInput` and `prepare`. `readSnapshotInput` passes it on to `state.readSnapshotState`.
  - `syncLocked`, the plugin job (line 62) and the eliminate job (line 451) pass `&.{}`.
  - `CaptureJob.run` passes `self.numbers` and no longer copies the `Context`.
- [ ] **Step 2: Verify the refactor.** Run `ZIG=zig0.17 just test` and expect `238/238 tests passed`. `capture-invalid-info.case` pins that the capture stays quiet.
- [ ] **Step 3: Commit** `refactor: pass the capture's quiet numbers to the snapshot read, not through Context`.
- [ ] **Step 4: Write the failing test.** Extend `test "an info.xml that is a directory or too large is ignored with a warning"` and rename it to `"an info.xml that is a directory or larger than 64 KiB is ignored with a warning"`:
  - add snapshot 7, whose `info.xml` is exactly `64 * 1024` bytes: `<snapshot><type>single</type><num>7</num><date>2026-12-08 11:37:00</date></snapshot>` followed by `'\n'` padding;
  - expect `found.len == 4` and `found[3].info != null`;
  - the warning text is unchanged (snapshots 4 and 5 only).
- [ ] **Step 5: Run it.** The test should fail with `found[3].info == null` and a third warning line. If it already passes, stop and report: the boundary was right and Step 6 is not needed.
- [ ] **Step 6: Fix** the read limit so that 65536 bytes are read and 65537 are not (`.limited(64 * 1024 + 1)`). Snapshot 5's 65537-byte file must still be skipped.
- [ ] **Step 7: Verify.**
  - `ZIG=zig0.17 just test` → `238/238 tests passed`.
  - `just lint` → clean.
- [ ] **Step 8: Commit** `fix: read an info.xml of exactly 64 KiB`.

### Task 4: Time zone footers

**Files:**
- Modify: `src/time.zig` (`Rule` at 40, `FooterParser.name` at 89, `FooterParser.rule` at 127)
- Test: `src/time.zig`

**Interfaces:** internal to `time.zig`. `footerOffset(footer, unix) ?i64` is unchanged.

- [ ] **Step 1: Write the failing test** `test "footer zone names"`. Use one fixed `unix` value, for example 1782864000 (2026-07-01 00:00 UTC). It expects:
  - `footerOffset("<+0330>-3:30", t) == 12600`;
  - `footerOffset("<-03>3", t) == -10800`;
  - `footerOffset("<+03>-3", t) == 10800`;
  - `footerOffset("<ab>1", t) == null`;
  - `footerOffset("<a b>1", t) == null`;
  - `footerOffset("<+03-3", t) == null`;
  - `footerOffset("<>1", t) == null`;
  - `footerOffset("AB1", t) == null`.
- [ ] **Step 2: Run it.** `<ab>1` and `<a b>1` should give a non-null offset today, so the test fails.
- [ ] **Step 3: Make `FooterParser.name` strict.**
  - A quoted name needs three or more characters from `A-Za-z0-9+-` and a closing `>`.
  - An unquoted name keeps three or more letters.
- [ ] **Step 4: Name the rule forms.** `Rule` becomes `struct { day: union(enum) { julian: i64, zero_based: i64, month_week_day: struct { month: i64, week: i64, weekday: i64 } }, time: i64 = 2 * 3600 }`.
  - `julian` is POSIX `Jn`: 1–365, February 29 never counted.
  - `zero_based` is `n`: 0–365, February 29 counted.

  `localSeconds` and `FooterParser.rule` switch on `day`. The existing "footer rules" tests must pass unchanged.
- [ ] **Step 5: Verify.**
  - `ZIG=zig0.17 just test` → `239/239 tests passed`.
  - `just lint` → clean.
- [ ] **Step 6: Commit** in two commits:
  - `fix: accept only POSIX quoted zone names in a TZ footer` (Steps 1–3);
  - `refactor: name the parts of a TZ footer rule` (Step 4).

### Task 5: VM scenario for an ESP mounted with shortname=lower

**Files:**
- Create: `test/vm/void/scenarios/esp-shortname-lower.sh`

**Interfaces:** consumes these helpers from `test/vm/void/lib.sh`:
- `void_kernel_version`, `void_install_snapshot_support`, `void_expected_block`;
- `void_snapshot_entry`, `void_set_default_entry`;
- `vm_ok`, `vm_run`, `vm_reboot`, `console_tail`;
- `assert_eq`, `assert_contains`, `fail`.

Patterns to follow: `scenarios/esp-permissions.sh` (remounting `/boot`) and `scenarios/snapshot-boot.sh` (booting a snapshot entry).

- [ ] **Step 1: Write the scenario.** In order:
  1. Add `shortname=lower` to the `/boot` line of `/etc/fstab`; its options read `defaults` today. Then `umount /boot && mount /boot`.
  2. Assert that `,shortname=lower,` is in `,$(findmnt -no OPTIONS /boot),`.
  3. Assert that `ls /boot` lists `efi`, not `EFI`. The image creates `EFI` as a short name only, so this proves the option changes what limen sees.
  4. Run `void_install_snapshot_support`.
  5. Assert that the kernels block of `/boot/EFI/limine/limine.conf` equals `void_expected_block "$V"`.
  6. Create `N=$(vm_ok "snapper -c root create -p -d test")`, and assert that `void_snapshot_entry "$N"` is not empty.
  7. Assert that `limen sync` exits 0.
  8. Assert that `limen list` contains `snapshot $N`.
  9. Run `void_set_default_entry` with the entry's title, then `vm_reboot`. On failure, give the `console_tail` in the message.
  10. Assert that `findmnt -no FSTYPE /` is `overlay`.

  Each assertion's message names the step, like the other scenarios do.
- [ ] **Step 2: Run** `just vm test void esp-shortname-lower`. Expect a `PASS esp-shortname-lower` line and no "did not power off" warning.
- [ ] **Step 3: Run the full suite.**
  - `just vm test void` → `11 passed`.
  - `just lint` → clean.
- [ ] **Step 4: Commit** `test: check limen on an ESP mounted with shortname=lower`.
