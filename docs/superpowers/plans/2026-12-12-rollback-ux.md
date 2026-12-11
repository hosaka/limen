# Rollback UX Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make `rollback` read right on a real machine: keep the old root as `<P>.old`, word every message as a result, name the entry to reboot into, drop the initramfs advice, show an unfinished rollback in `list`, and ask before `rollback` and `--finish` change anything.

**Architecture:** A rename first (`Names.broken` becomes `Names.old`, suffix `.old`), then message changes in `src/rollback_command.zig`. The `list` line comes from a new `rollback_command.leftoverOld`, which opens the btrfs top level without failing a run. The question reads one line through a new `Context.confirm`, which `main` sets from `--yes` and whether stdin is a terminal, and which the golden runner scripts with a new `stdin` section.

**Tech Stack:** Zig 0.17.1, std only.

**Spec:** `docs/superpowers/specs/2026-12-12-rollback-ux-design.md` (approved 2026-12-12), against `docs/SPEC.md` §8.11, §10 and §12.1, which the tasks update.

## Global Constraints

- **Code:**
  - Zig 0.17.1, std only, no libc, and limen never runs another program.
  - Pure modules stay pure (SPEC §5.4 marks each). `rollback.zig` and `list.zig` are pure.
  - The commit hook rejects `Void|VOID|xbps` anywhere under `src/`, tests included. Never spell those, and never split strings to dodge the hook.
- **Messages:**
  - Every message starts with `limen: `, a warning with `limen: warning: `.
  - "as root", never sudo.
  - The exact strings are in the task that introduces them. Copy them verbatim.
- **Fuzz rule:** new pure code gets fuzz coverage, one `fuzz: …` test per file at its end. Extend the file's existing one.
- **Comments:** only for a non-obvious why, never history.
- **Docs:** few semicolons, so use a comma or a full stop.
- **Commits:** Conventional Commits, made with `git -c commit.gpgsign=false commit` (they are re-signed before a push). `just lint` must pass. Never `--no-verify`.
- **Release notes:** `mise exec -- changie new --kind <Added|Changed> --body "..."`, committed with the change.
- **Tests:** `zig build test --summary all` is the suite. Golden cases are `testdata/sync/*.case`, their format is in the comment at the top of `src/sync_cases_test.zig`. No VM work.
- **No migration:** nothing recognizes a leftover `<P>.broken`.

## Review Focus

1. **Answering no, or pressing Ctrl-D, at the question.** Nothing changes: no copy on the top level, no staged store files, limine.conf as it was, and the log says `not confirmed`. Task 4 adds `rollback-confirm-no.case` and `rollback-confirm-eof.case`.
2. **Input that is not a terminal**, such as `echo y | limen rollback 5` or a cron job. limen refuses with exit 2 and never reads the pipe. Task 4 adds `rollback-no-terminal.case` and the exit-code unit test.
3. **The question stays invisible while limen waits.** stdout and stderr are buffered, so without a flush the user sees nothing and limen looks hung. Task 4 adds the unit test whose reader checks that the question already reached stderr.
4. **A `--finish` with nothing to delete, run from a script.** It must not ask and must not need `--yes`. Task 4 keeps `rollback-finish-nothing.case` without `--yes` and without `stdin`.
5. **`list` without root, or in the time between a rollback and its reboot.** No rollback line, no error, no mount attempt. Task 3 adds the `leftoverOld` unit test.

---

### Task 1: Keep the old root as `<P>.old`

A pure rename. No wording other than the suffix and the names changes here.

**Files:**
- Modify: `src/rollback.zig` (the suffix constant becomes `".old"`, `Names.broken` becomes `Names.old`, `Problem.no_broken` becomes `no_old`, `Problem.nested_in_broken` becomes `nested_in_old`, `FinishTop.delete_broken` becomes `delete_old`, every other identifier, fixture and test name that says broken)
- Modify: `src/rollback_command.zig` (follows the renames, including `FinishChecked.delete_broken`, `.broken_exists` and every `/@.broken` in tests)
- Modify: the fixtures that spell `/@.broken` in `src/list.zig`, `src/report.zig`, `src/commands.zig`, `src/plan.zig`, `src/snapshots.zig`, `src/mountinfo.zig`, and the help text in `src/cli.zig` (`keep the old root as <root>.old`)
- Modify: every `testdata/sync/*.case` that spells `@.broken`. Rename `rollback-broken-exists.case` to `rollback-old-exists.case`.
- Modify: `docs/SPEC.md` (every `.broken` in the body and in appendix 17.5, not in the dated record of appendix 17.8), `README.md`

**Interfaces:**
- Produces: `rollback.Names = struct { root: []const u8, old: []const u8 }`, `rollback.FinishTop = union(enum) { delete_old: bool, problem: Problem }`.

- [ ] **Step 1: Change the expectation of the `names` test in `src/rollback.zig`** so that `names(arena, "root=UUID=x rootflags=subvol=@ rw")` returns `.{ .root = "/@", .old = "/@.old" }`.
- [ ] **Step 2: Run `zig build test --summary all`.** Expected: compile error, no field `old`.
- [ ] **Step 3: Rename across the files above.** Some `broken` words in `src/` may have nothing to do with the old root (`btrfs.zig`, `state.zig`). Leave those, and list them in the report.
- [ ] **Step 4: Run `zig build test --summary all` and `just lint`.** Expected: all pass. `grep -rn '@\.broken\|broken_suffix\|\.broken\b' src testdata README.md` finds nothing. In `docs/SPEC.md`, `.broken` remains only inside appendix 17.8.
- [ ] **Step 5: Release note and commit.**

```bash
mise exec -- changie new --kind Changed --body "rollback keeps the old root as <root>.old instead of <root>.broken, such as /@.old."
git add -A src testdata docs/SPEC.md README.md .changes
git -c commit.gpgsign=false commit -m "refactor: keep the old root of a rollback as <root>.old"
```

### Task 2: Messages that say the result

**Files:**
- Modify: `src/rollback_command.zig`: `rollbackPreface` (the copy line), `printRollbackSteps`, `undoPreface`, `printUndoStep`, the `.old_exists` text in `describe`'s writer (line ~721), and the unit tests that assert these lines
- Modify: the golden cases whose stdout or error carries these lines (`rollback.case`, `rollback-dry-run.case`, `rollback-snapshot-boot.case`, `rollback-snapshot-boot-dry-run.case`, `rollback-nothing-to-copy.case`, `rollback-old-exists.case`, `rollback-undo*.case`, `rollback-conf-write-fails.case`, whichever others the suite names)
- Modify: `docs/SPEC.md` §8.11: check 5's message, the output block after **Output:**, the `--undo` paragraphs and their output block, the sentence after the undo output that says to regenerate the initramfs
- Modify: `README.md` rollback section (lines ~304-320)

**Interfaces:**
- Consumes: `rollback.Names.old` (Task 1). The title is `sync_input.title` of the run's plan (`checked.planned.sync_input` for a rollback, `checked.kernels.sync_input` for an undo), passed through `limine_conf.sanitizeLine` as `plan.zig` does before rendering, so it matches what Limine shows.

The exact lines, with P `/@`, `<P>.old` `/@.old`, snapshot 12, N's path `/@snapshots/12/snapshot` and title `Linux`:

| Where | Line |
|---|---|
| rollback, planned | `limen: would replace /@ with a writable copy of /@snapshots/12/snapshot and keep the old root as /@.old` |
| rollback, done | `limen: snapshot 12 is the root now, the old root is /@.old` (unchanged apart from Task 1) |
| after a rollback, snapshot boot | `limen: reboot into the Linux entry now` |
| after a rollback, normal or replaced-root boot | `limen: reboot into the Linux entry now, changes made before the reboot stay in /@.old` |
| after a rollback, then | `limen: once you have checked the rolled-back system, run 'limen rollback --finish' to delete /@.old, or 'limen rollback --undo' to put it back` |
| undo, planned | `limen: would make /@.old the root again and keep the current root as /@.old` |
| undo, done | `limen: /@ is the root that was /@.old, and /@.old is the root it replaced` |
| undo, log | `exchanged /@ and /@.old` (unchanged apart from Task 1) |
| after an undo, replaced-root boot | `limen: run 'limen rollback --finish' to delete /@.old` |
| after an undo, snapshot or normal boot | `limen: reboot into the Linux entry, then run 'limen rollback --finish' to delete /@.old` |
| refusal, check 5 | `/@.old exists from an earlier rollback, run 'limen rollback --finish' to delete it, or 'limen rollback --undo' to swap it back` (the caller appends `, nothing was changed`) |

No line mentions the initramfs any more.

- [ ] **Step 1: Update the expectations first.** In `rollback.case`, `rollback-dry-run.case`, `rollback-undo.case` and `rollback-old-exists.case`, write the new lines from the table. In `rollback-snapshot-boot.case` and one undo case run from a snapshot boot, write the title lines. Add a golden case `rollback-title.case`: `rollback.case` with `title = Example OS` in its config section, whose stdout says `limen: reboot into the Example OS entry now, changes made before the reboot stay in /@.old`.
- [ ] **Step 2: Run `zig build test --summary all`.** Expected: those cases fail on the changed lines.
- [ ] **Step 3: Change the five functions** to print the table's lines. `printRollbackSteps` and `printUndoStep` no longer read a kernel version.
- [ ] **Step 4: Run the suite and fix the remaining expectations** (unit tests in `src/rollback_command.zig`, other golden cases). Expected: all pass.
- [ ] **Step 5: Docs.** SPEC §8.11 gets the new lines in its output blocks and its check 5 message, and loses the initramfs step. In its place, after the rollback output, one sentence: the host-only initramfs may keep the old root's subvolume id until it is rebuilt, which the `rootflags=subvol=` of `${<cmdline_macro>}` overrides, so no rebuild is needed. README: the step after a rollback says to reboot into the entry limen names and run `--finish` once the rolled-back system checks out, or `--undo`. Drop both "regenerate the initramfs" instructions. The `remember_last_entry` bullet says to pick the entry limen named. Keep the bullet on line ~286 that already explains the id.
- [ ] **Step 6: Run `just lint`, release note, commit.**

```bash
mise exec -- changie new --kind Changed --body "rollback and rollback --undo describe the result instead of the swap, name the entry to reboot into, mention --undo as the way back, and no longer ask to regenerate the initramfs, which the rootflags in the command line macro make unnecessary."
git add -A src testdata docs/SPEC.md README.md .changes
git -c commit.gpgsign=false commit -m "fix: word the rollback messages as results and name the entry to reboot into"
```

### Task 3: An unfinished rollback in `list`

**Files:**
- Modify: `src/rollback_command.zig` (split `TopLevel.open`, add `leftoverOld`)
- Modify: `src/list.zig` (`Input.rollback`, render)
- Modify: `src/list_command.zig` (fills `Input.rollback`)
- Modify: `src/sync_cases_test.zig` (every case gets a top level, see Step 4)
- Create: `testdata/sync/list-rollback-unfinished.case`
- Modify: `docs/SPEC.md` (the `list` description after the example output, ~line 1512, and one sentence in §8.11 after `--finish`), `README.md` (the `list` section, ~line 262, one sentence)

**Interfaces:**
- Consumes: `rollback.Names.old`, `rollback.entryAt` (existing).
- Produces:

```zig
// rollback_command.zig
const Opened = union(enum) { top_level: TopLevel, failed: []const u8 };
/// Mounts the top level and learns what it holds, or says why it could not, without failing a run.
fn tryOpen(ctx: *const Context, paths: []const []const u8, nested_in: []const []const u8) Allocator.Error!Opened
// TopLevel.open keeps its signature and becomes tryOpen plus `outcome.fail(ctx, "{s}, nothing was changed", ...)`.
// The failed texts are today's messages without ", nothing was changed":
//   "could not mount the top level of {source}: {reason}" and "could not read the subvolumes on {source}: {reason}".

/// What `list` shows about a rollback that --finish has not ended.
pub const Leftover = union(enum) { none, exists: []const u8, unknown: []const u8 };
pub fn leftoverOld(ctx: *const Context, target: state.Target, env: snapshots.Environment) Allocator.Error!Leftover

// list.zig, in Input
/// The text after "rollback " in the header, when there is a rollback line.
rollback: ?[]const u8 = null,
```

`leftoverOld` gives `.none` without trying anything when: `!ctx.privileged`, `ctx.root_display.len != 0`, `ctx.live == null`, `env.booted == .replaced_root`, snapshot support is not active, `target.conf` is null, limine.conf cannot be read, `restore.rootOfConf` does not give `.by_path`, or `rollback.names` gives null. Otherwise it calls `tryOpen(ctx, &.{names.old}, &.{})`: `.failed` gives `.unknown` with that text, an entry at `names.old` other than `.absent` gives `.exists` with `names.old`, and `.absent` gives `.none`. It always closes what it opened.

`list_command` turns `.exists` into `{old} is left from a rollback, 'limen rollback --finish' deletes it, 'limen rollback --undo' swaps it back` and `.unknown` into `unknown: {text}`. `list.render` prints `rollback {text}\n` right after the `config` line.

- [ ] **Step 1: Write `list-rollback-unfinished.case`.** Command `list`. A normal boot from `/@` (mountinfo and cmdline as in `rollback.case`), limine.conf with `${CMDLINE}=root=UUID=abc rootflags=subvol=/@ rw quiet`, snapshot support active, top level `subvolume /@ 262` and `subvolume /@.old 256` with both directories under `top/`. Its stdout has, right after the config line:

```
rollback /@.old is left from a rollback, 'limen rollback --finish' deletes it, 'limen rollback --undo' swaps it back
```

- [ ] **Step 2: Write `test "leftoverOld: only as root, on the running system, outside the replaced-root state"`** in `src/rollback_command.zig`, on the same fixture through `top_level_override`. It expects `.{ .exists = "/@.old" }` with `privileged = true`, and `.none` with `privileged = false`, with `root_display = "/mnt"`, and with a mountinfo whose `/` is `/@.old` (the replaced-root state). Also `.none` when the top level holds only `/@`.
- [ ] **Step 3: Run `zig build test --summary all`.** Expected: the case fails (no rollback line), the unit test does not compile.
- [ ] **Step 4: Implement `tryOpen`, `leftoverOld`, `Input.rollback` and its rendering, and the call in `list_command.list`.** Golden `list` cases must never reach a real mount, which fails without root and would print an `unknown` line. So the runner gives every case a top level: an empty one under `top/` when the case has no `top level` section. List tests in `src/list_command.zig` that set `live` get an override too.
- [ ] **Step 5: Run the suite.** Expected: all pass, and no existing `list` case changes its output.
- [ ] **Step 6: Docs.** SPEC: after the `booted` sentence in the `list` description, the rollback line, when it shows (as root, running system, outside the replaced-root state, active support, P named by path) and its `unknown` form. In §8.11, after the `--finish` paragraph: `list` run as root shows the line while `<P>.old` exists. README `list` section: one sentence that `sudo limen list` shows a rollback that `--finish` has not ended.
- [ ] **Step 7: Run `just lint`, release note, commit.**

```bash
mise exec -- changie new --kind Added --body "limen list, run as root, shows a rollback that rollback --finish has not ended yet."
git add -A src testdata docs/SPEC.md README.md .changes
git -c commit.gpgsign=false commit -m "feat: show an unfinished rollback in list"
```

### Task 4: Ask before `rollback` and `--finish`

**Files:**
- Modify: `src/cli.zig` (`Options.yes`, `-y`/`--yes`, the usage check, help text)
- Modify: `src/context.zig` (`Confirm`, `Context.confirm`)
- Modify: `src/main.zig` (sets `confirm`)
- Modify: `src/rollback.zig` (`isYes`, its test, the fuzz test)
- Modify: `src/report.zig` (`printPlannedActions`)
- Modify: `src/rollback_command.zig` (`ask`, called from `RollbackJob` and `FinishJob`)
- Modify: `src/sync_cases_test.zig` (`stdin` section, `confirm` from the case, the format comment)
- Modify: the golden cases that now reach the question (add `--yes` to their command line). Create: `rollback-confirm-yes.case`, `rollback-confirm-no.case`, `rollback-confirm-eof.case`, `rollback-no-terminal.case`, `rollback-finish-confirm-no.case`
- Modify: `docs/SPEC.md` §8.11 (a paragraph **Asking first.** after **The run**, and `--finish`), §10 (`--yes` in the rollback lines), `README.md` rollback section

**Interfaces:**
- Consumes: `report.Preface`, `plan.SyncInput`, `plan.Plan` (existing).
- Produces:

```zig
// cli.zig, in Options
yes: bool = false,

// context.zig
pub const Confirm = union(enum) {
    /// --yes: go on without asking.
    yes,
    /// Ask, and read the answer from this terminal.
    ask: *Io.Reader,
    /// stdin is not a terminal and --yes was not given.
    no_terminal,
};
// in Context, defaulting to yes like `privileged`, because tests build contexts without a terminal:
confirm: Confirm = .yes,

// rollback.zig (pure)
/// Whether an answer to a [y/N] question is yes: "y" or "yes" in any case, around ASCII whitespace.
pub fn isYes(answer: []const u8) bool

// report.zig: printPlanned without the limine.conf line; printPlanned calls it, then prints that line.
pub fn printPlannedActions(ctx: *const Context, target: state.Target, conf: state.Conf, input: plan_mod.SyncInput, plan: plan_mod.Plan, preface: Preface) void

// rollback_command.zig
const Question = struct { text: []const u8, action: []const u8 };
/// Asks before a run changes anything. Null means go on, otherwise the exit to end the run with.
fn ask(ctx: *const Context, target: state.Target, conf: state.Conf, input: plan_mod.SyncInput, plan: plan_mod.Plan, preface: report.Preface, question: Question, outcome: *Outcome) ?Exit
```

`ask` behaves by `ctx.confirm`:
- `.yes`: null.
- `.no_terminal`: `outcome.fail(ctx, "stdin is not a terminal, add --yes to {action} without asking, nothing was changed")`, then returns `.usage`.
- `.ask`: prints `printPlannedActions` (which includes the input warnings, so a missing configured `efi_dir` is warned about twice after a yes, which is accepted), writes `limen: {text} [y/N] ` to `ctx.err` with no newline, flushes `ctx.out` and `ctx.err`, and reads one line. A line longer than the reader's buffer, or a read error, counts as no. `isYes` gives null. Otherwise `outcome.fail(ctx, "not confirmed, nothing was changed")` and `.failure`.

The questions:
- `RollbackJob`: `.{ .text = "roll back to snapshot {d}?", .action = "roll back" }`, after `report.explain` and the dry-run branch, before `carryOut`.
- `FinishJob`: `.{ .text = "finish the rollback?", .action = "finish" }`, at the same place before `carryOutFinish`, only when the finish deletes something (the old root or a kernel file). A finish with nothing to delete goes on without asking.
- `--undo` never asks.

`main` sets `confirm` to `.yes` when `options.yes`. Otherwise, for `rollback`, it sets `.ask` with a reader on stdin (a buffer of 256 bytes) when stdin is a terminal, else `.no_terminal`. Other commands get `.no_terminal`, which they never read.

`cli`: `-y` and `--yes` set `yes`. With any other command than `rollback`: usage error `'--yes' only applies to rollback`. Help text, in the rollback entry: `--yes answers its question without asking.`

The runner: a `stdin` section makes stdin a terminal holding the section's text (`.ask` over `std.Io.Reader.fixed`). Without it, `.yes` when the command line has `--yes`, else `.no_terminal`.

- [ ] **Step 1: Write the unit tests.**
  - `src/cli.zig`: `rollback --yes 12` and `rollback -y` parse with `yes = true`. `sync --yes` gives `'--yes' only applies to rollback`.
  - `src/rollback.zig`, `test "isYes"`: true for `"y"`, `"Y"`, `"yes"`, `"YES"`, `" y "`, `"y\r"`, `"Yes\n"`. False for `""`, `"n"`, `"no"`, `"ye"`, `"yes please"`, `"yy"`, `"\x00y"`. Extend the file's `fuzz:` test: `isYes` never fails, and when it is true, the input trimmed of ASCII whitespace is at most 3 bytes.
  - `src/rollback_command.zig`, `test "ask shows the question before it waits"`: `ctx.err` is a writer with a 1024-byte buffer that drains into an `Io.Writer.Allocating`. The reader is a custom `Io.Reader` whose `stream` fails the test unless the allocating writer already ends with `"limen: roll back to snapshot 12? [y/N] "`, then supplies `"y\n"`. `ask` returns null.
  - Same file, `test "ask refuses without a terminal with exit 2"`: `confirm = .no_terminal`, `ask` returns `Exit.usage`, and stderr is `limen: stdin is not a terminal, add --yes to roll back without asking, nothing was changed\n`.
- [ ] **Step 2: Write the golden cases**, each a copy of `rollback.case` or `rollback-finish.case` with:
  - `rollback-confirm-yes.case`: `stdin` is `y\n`. Expected limine.conf and top level as in `rollback.case`. stdout starts with the planned lines (`limen: would replace /@ …`), then the done lines. stderr ends with `limen: roll back to snapshot 12? [y/N] `, after the warnings.
  - `rollback-confirm-no.case`: `stdin` is `n\n`. `error` is `limen: not confirmed, nothing was changed` (stderr also holds the warnings and the question). The log is `rollback: error: not confirmed, nothing was changed`. No `expected`, so the tree, `top/` included, must be unchanged.
  - `rollback-confirm-eof.case`: an empty `stdin` section, otherwise as `rollback-confirm-no.case`.
  - `rollback-no-terminal.case`: no `stdin`, no `--yes`. `error` is `limen: stdin is not a terminal, add --yes to roll back without asking, nothing was changed`. stdout is empty.
  - `rollback-finish-confirm-no.case`: `rollback --finish` with `/@.old` present and `stdin` `n\n`. `error` is `limen: not confirmed, nothing was changed`. `/@.old` and the kernel files stay.
- [ ] **Step 3: Run `zig build test --summary all`.** Expected: compile errors for `yes`, `isYes`, `ask`, and the `stdin` section is unknown.
- [ ] **Step 4: Implement** in the files above, in the order cli, context, rollback, report, rollback_command, runner, main.
- [ ] **Step 5: Run the suite.** The cases that run `rollback` or a deleting `--finish` to the end now fail with the no-terminal refusal. Add `--yes` to their command lines (`rollback.case`, `rollback-conf-write-fails.case`, `rollback-copy-fails.case`, `rollback-nothing-to-copy.case`, `rollback-snapshot-boot.case`, `rollback-title.case`, `rollback-finish.case`, `rollback-finish-reserve.case`, whichever others the suite names). `rollback-finish-nothing.case` and every `rollback-undo*.case` stay without `--yes`. Expected: all pass.
- [ ] **Step 6: Docs.** SPEC §8.11, **Asking first.**: after the checks and before the run, `rollback` prints the planned lines without the new limine.conf and asks `roll back to snapshot N? [y/N]` on stderr. The same goes for `--finish` when it deletes something (`finish the rollback?`). `y` or `yes` goes on. Anything else, or end of input, fails with `not confirmed, nothing was changed`. Without a terminal on stdin, limen refuses with exit 2 unless `--yes` is given. The question waits under the lock, so a kernel hook meanwhile waits for it up to the lock timeout. `--undo` and `--dry-run` never ask. §10: add `--yes answers its question without asking.` to the rollback lines. README: one sentence after the rollback commands that limen shows the plan and asks, and that scripts pass `--yes`.
- [ ] **Step 7: Run `just lint`, release note, commit.**

```bash
mise exec -- changie new --kind Added --body "rollback and rollback --finish show what they will do and ask before changing anything. --yes answers for them, and without a terminal they refuse unless it is given."
git add -A src testdata docs/SPEC.md README.md .changes
git -c commit.gpgsign=false commit -m "feat: ask before rollback and rollback --finish change anything"
```
