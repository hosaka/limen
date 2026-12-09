# Unreadable Snapshot Data Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The kernel hook keeps kernel entries current when it cannot read the snapshot data, and `limen list` without root says it cannot read the snapshot data instead of failing.

**Architecture:** Both changes sit in `src/commands.zig` where the snapshot state is read. The hook catches a snapshot-state read failure in `syncLocked` and plans with the snapshots block copied through (`SnapshotRead{}`, the same `.copy` used when support is inactive). `list` catches a permission failure in its caller of `readListedSnapshots` and hands `list.render` a line to print under `snapshots`.

**Tech Stack:** Zig 0.17.1 (std only), golden cases in `testdata/sync/*.case`, QEMU acceptance in `test/vm/void/scenarios/`.

**Spec:** docs/superpowers/specs/2026-12-09-snapshot-read-failures-design.md (and docs/SPEC.md sections 5.3, 9, 10)

## Global Constraints

- Zig 0.17.1 only; `/usr/lib/zig/0.17/lib/zig/std/` is the authority. std only, no libc.
- No distribution names in `src/` (the `no distribution names in the binary` hook).
- `sync`, `capture`, `eliminate`, `init` and `snapper-plugin` keep failing on a snapshot-state read failure exactly as today.
- Hook warning, verbatim: `limen: warning: could not read <path>: <reason>, snapshot entries were left as they are`
- Hook log suffix, verbatim, appended to the normal log line: `, snapshot entries left as they are (could not read <path>: <reason>)`
- `list` line under `snapshots`, verbatim: `  could not read <path>: <reason>, run 'sudo limen list' to see the snapshot entries`
- `<path>` and `<reason>` are `state.ReadFailure.path` and `reason(err)`, the words `sync` already prints for the same failure.
- Out of memory is never a fallback: it fails as today.
- Comments only for a non-obvious why. Conventional Commits. No changie fragment: snapshot entries are unreleased.
- Never run limen against the host's /boot, ESP or EFI variables; golden cases and the VM only. Never `--no-verify`.

## Review Focus

1. Hook fallback must leave records, store files and leftovers untouched (copy mode): the Task 1 case lists them in `--- remaining`.
2. The snapper plugin with a malformed record still exits 1: Task 1 adds a plugin case on the same tree.
3. `list` as root with permission denied still fails: Task 2's predicate test covers `privileged = true`.
4. `list` degrades for a failing path under the ESP too (an unreadable `records`), naming that path: the line uses `ReadFailure.path`, pinned by the render test with a non-`/.snapshots` path.
5. A hook whose kernel part also fails still exits 1 with the kernel error: the fallback only replaces the snapshot read, nothing after it.

---

### Task 1: The kernel hook copies the snapshots block on a read failure

**Files:**
- Modify: `src/commands.zig` (`syncLocked`, ~lines 488-511; `logOutcome` or the `finish` options for the log suffix)
- Create: `testdata/sync/snapshots-hook-unreadable-state.case`, `testdata/sync/plugin-malformed-record.case`
- Modify: `docs/SPEC.md` (5.3 record rule; the kernel hook's section in 9), `README.md` (the kernel hook text, if it says snapshot problems fail the hook)

**Interfaces:**
- Consumes: `readSnapshotInput(ctx, target, input, env, with_modules, *state.ReadFailure) !SnapshotRead`; `SnapshotRead{}` is copy-through; `Mode.hook`; `reason(err)`.
- Produces: nothing later tasks call.

- [ ] **Step 1: Write the failing golden case `snapshots-hook-unreadable-state.case`**

Start from `testdata/sync/error-snapshot-malformed-record.case` (records/3 malformed). Add a second kernel entry to the kernels block whose vmlinuz is not in the tree, as after a kernel removal. `--- command`: `kernel-hook linux <the remaining version>`. Expect:
- `--- expected`: the kernels block without the removed kernel; the snapshots block byte-identical to the input.
- `--- stderr`: `limen: warning: could not read /boot/limen/records/3: malformed record, snapshot entries were left as they are` (the `sync` error in that case is `limen: could not read /boot/limen/records/3: malformed record, nothing was changed`).
- `--- log`: the usual hook log line followed by `, snapshot entries left as they are (could not read /boot/limen/records/3: malformed record)`.
- `--- remaining`: every file under boot/limen unchanged, the malformed record included.

- [ ] **Step 2: Write `plugin-malformed-record.case`**

Same tree, `--- command` `snapper-plugin create-snapshot-post / btrfs <new N>`, `--- error` the current failure text (nothing changed). It passes before and after the change; it pins Review Focus 2.

- [ ] **Step 3: Run and see Step 1 fail**

Run: `rm -rf .zig-cache && ZIG=zig0.17 zig0.17 build test` (the cache does not notice edited cases)
Expected: `snapshots-hook-unreadable-state` fails (today the hook exits 1 with `could not read …, nothing was changed`).

- [ ] **Step 4: Implement the fallback in `syncLocked`**

When `readSnapshotInput` fails with anything but `error.OutOfMemory` and `mode == .hook`: print the warning, continue with `SnapshotRead{}`, and carry the suffix into the log line. Other modes return `failRead` as today.

- [ ] **Step 5: Run the suite**

Run: `ZIG=zig0.17 just test`
Expected: all pass, including `error-snapshot-malformed-record` (sync unchanged) and both new cases.

- [ ] **Step 6: Spec and README**

SPEC 5.3: a malformed record stays an error, except that the kernel hook then leaves the snapshots block as it is, warns and updates the kernel entries. The kernel hook's section says the same, with both texts. README only if its hook text contradicts this.

- [ ] **Step 7: Commit** `fix: keep kernel entries current when the hook cannot read snapshot data`

### Task 2: `list` without read access to the snapshot data

**Files:**
- Modify: `src/list.zig` (`Input`, `render`, tests), `src/commands.zig` (the list command around the `readListedSnapshots` call, ~line 123)
- Modify: `test/vm/void/scenarios/snapshot-entries.sh`, `docs/SPEC.md` (section 10), `README.md` (the `list` text in "Snapshot entries")

**Interfaces:**
- Consumes: `readListedSnapshots(...) !ListedState`, `store.listStore`, `ctx.privileged`, `reason(err)`.
- Produces: `list.Input.snapshots_unreadable: ?[]const u8 = null` (the whole line after the two-space indent); `fn listCanSkipSnapshots(err: anyerror, privileged: bool) bool` in `src/commands.zig`.

- [ ] **Step 1: Write the failing tests**

In `src/list.zig`, test "an unreadable snapshot directory is one line under snapshots": `snapshots = null`, `snapshots_unreadable = "could not read /boot/limen/records: permission denied, run 'sudo limen list' to see the snapshot entries"`; expect the output to end with `"\nsnapshots\n  could not read /boot/limen/records: permission denied, run 'sudo limen list' to see the snapshot entries\n"`.
In `src/commands.zig`, test "list skips the snapshots only for permission errors without root": `listCanSkipSnapshots(error.AccessDenied, false)` and `(error.PermissionDenied, false)` are true; `(error.AccessDenied, true)`, `(error.Malformed, false)`, `(error.OutOfMemory, false)` are false.

- [ ] **Step 2: Run and see them fail**

Run: `ZIG=zig0.17 zig0.17 build test`
Expected: compile errors for the missing field and function.

- [ ] **Step 3: Implement**

`render` prints the `snapshots` header and the line when `snapshots_unreadable` is set. In the list command, when `readListedSnapshots` fails and `listCanSkipSnapshots(err, ctx.privileged)`, build the line from the `ReadFailure`, take the esp line's store size from `store.listStore` if it can be read (otherwise no store part), and exit 0. Every other failure prints and fails as today.

- [ ] **Step 4: Run the suite**

Run: `ZIG=zig0.17 just test`
Expected: all pass.

- [ ] **Step 5: VM check in `snapshot-entries.sh`**

After the first snapshot has its entry: `chmod 750 /.snapshots`, run `limen list` with `vm_ok --as tester`, assert the output has the `snapshots` header followed by exactly `  could not read /.snapshots: permission denied, run 'sudo limen list' to see the snapshot entries` and that the kernels section is present, then `chmod 755 /.snapshots`. Run: `just vm test void snapshot-entries`, expected PASS; then the full `just vm test void`.

- [ ] **Step 6: Spec and README**

SPEC 10: what `list` shows without read access to the snapshot data, and that other read failures still fail. README's `list` paragraph: one sentence with the line.

- [ ] **Step 7: Commit** `feat: list says when it cannot read the snapshot data`
