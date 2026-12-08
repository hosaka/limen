# limen init Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `limen init` adds limen's kernels block and command line macro to an existing limine.conf, and `sync`/`kernel-hook` point to it, with the exact lines, when the block is missing.

**Architecture:** A pure module `src/init.zig` decides what is missing and where it goes (a line scan, no parser) and filters `/proc/cmdline`; `src/limine_conf.zig` gains a `no_kernels_block` problem. `main.zig` reads `/proc/cmdline` only when the root is `/` and hands it to commands through `Context.running_cmdline`, so tests never see the host's value. `commands.init` reuses the sync machinery: target lookup, lock, `execute` with a plan that only replaces limine.conf, and the log.

**Tech Stack:** Zig 0.17.1, std only.

**Spec:** docs/superpowers/specs/2026-12-08-limen-init-design.md (approved 2026-12-08); docs/SPEC.md sections 6, 10, 12.

## Global Constraints

- Zig 0.17.1 std: `std.Io.Dir`/`std.Io.File` methods take `io`; use the `std.mem.find*` names, not the deprecated `indexOf*`.
- `zig build test --summary all` passes, `zig fmt --check src build.zig` is clean, and `grep -rn "Void\|VOID\|xbps" src/` prints nothing.
- After editing anything under `testdata/`, run `rm -rf .zig-cache` before the tests: the test cache does not track testdata. Never delete only part of `.zig-cache`, which breaks it.
- Everything outside the lines limen adds stays byte for byte. No full limine.conf parser; no migration logic of any kind.
- Messages follow the existing style: `limen: <message>` on one line; failures that leave files alone end in `, nothing was changed`.
- Comments follow AGENTS.md: only a non-obvious why, no restating, no history.
- Commits: Conventional Commits, unsigned (`git -c commit.gpgsign=false commit`), ending with the two trailer lines `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` and `Claude-Session: https://claude.ai/code/session_01539KfzXihMQA5CysufACLi`. Never push.

## Review Focus

1. A file whose kernels block exists but lacks the macro: the macro line must go before `# BEGIN limen kernels`, never at the first `/` line, which is inside the filled block. Task 1 test "macro only goes above the block".
2. A comment line introducing the first entry (`# my windows` above `/Windows`) stays attached to its entry. Task 1 test "comments above the first entry stay with it".
3. A limine.conf without a trailing newline and without any entry gets a well-formed result. Task 1 test "no entry and no final newline".
4. A quoted kernel parameter with spaces (`foo="a  b"`) survives the `/proc/cmdline` filter unchanged. Task 1 test "kernelCmdline keeps quoted values".
5. A half-set-up file (an END marker without BEGIN, or two macro lines) is reported, not "repaired" by adding more lines. Task 1 test "half-set-up files are problems".

---

### Task 1: What init adds, as pure functions

**Files:**
- Create: `src/init.zig`
- Modify: `src/limine_conf.zig` (new `Problem` variant, `describe`, `countMacroLines`), `src/main.zig` (add `_ = @import("init.zig");` to the test block)

**Interfaces:**
- Produces (`src/limine_conf.zig`):
  - `Problem.no_kernels_block`, returned by `parse` when neither `# BEGIN limen kernels` nor `# END limen kernels` is present, before any macro check. One marker without the other keeps the existing `missing_line` problem.
  - `describe` for it: `{conf_display} has no limen kernels block`.
  - `pub fn countMacroLines(text: []const u8, macro_name: []const u8) usize`: every line defining the macro, anywhere in the text (callers use it only when there is no kernels block).
- Produces (`src/init.zig`):
  - `pub const Change = struct { new_text: []const u8, added_macro: bool, added_block: bool };`
  - `pub const Prepared = union(enum) { ready, change: Change, needs_cmdline, problem: limine_conf.Problem };`
  - `pub fn prepare(arena: Allocator, text: []const u8, macro_name: []const u8, cmdline: ?[]const u8) Allocator.Error!Prepared`
  - `pub fn setupLines(arena: Allocator, macro_name: []const u8, macro_value: ?[]const u8, add_block: bool) Allocator.Error![]const u8`: `${<name>}=<value>\n` when `macro_value` is set, then `# BEGIN limen kernels\n# END limen kernels\n` when `add_block`.
  - `pub fn hasDefaultEntry(text: []const u8) bool`: a global `default_entry:` option, i.e. on a line before the first menu entry, option name compared case-insensitively, leading blanks ignored.
  - `pub fn kernelCmdline(arena: Allocator, proc_text: []const u8) Allocator.Error!?[]const u8`

Rules `prepare` implements, from `limine_conf.parse`:
- `.ok` → `.ready`. `missing_macro` → add only the macro line, directly before the `# BEGIN limen kernels` line. `no_kernels_block` → add the block, plus the macro line when `countMacroLines` is 0 (more than 1 → `.problem = .duplicate_macro`). Any other problem → `.problem`.
- The macro line is needed but `cmdline` is null → `.needs_cmdline`.
- Where the block goes: before the first line that is a menu entry (first non-blank character `/`) or the `# BEGIN limen snapshots` line, moved up over the comment lines (first non-blank character `#`) directly above it; the inserted text is `setupLines(...)` followed by one empty line. With no such line, at the end: a `\n` first if the text is non-empty and lacks a final newline, then `setupLines(...)` with no empty line after it.

`kernelCmdline` splits on spaces, tabs and newlines outside double quotes, drops tokens starting with `BOOT_IMAGE=` or `initrd=`, and joins the rest with single spaces; no tokens left → null.

- [ ] **Step 1: Write the failing tests**

In `src/limine_conf.zig`, extend the existing tests:

```zig
// in test "problems"
try expectProblem(.no_kernels_block, "timeout: 3\n${CMDLINE}=x\n/Windows\n");
try expectProblem(.no_kernels_block, "timeout: 3\n/Windows\n");
// in test "describe"
try expectDescribed("/boot/EFI/limine/limine.conf has no limen kernels block", .no_kernels_block, path);

test "countMacroLines" {
    try testing.expectEqual(2, countMacroLines("${CMDLINE}=a\n  ${CMDLINE}=b\n${OTHER}=c\n", "CMDLINE"));
    try testing.expectEqual(0, countMacroLines("cmdline: ${CMDLINE}\n", "CMDLINE"));
}
```

In `src/init.zig` (each `test` named as below; `expectChange(text, cmdline, expected_text, added_macro, added_block)` and `expectPrepared(tag, text, cmdline)` are local helpers over `prepare(..., "CMDLINE", ...)`):

```zig
test "adds the macro and the block before the first entry" {
    try expectChange("timeout: 3\n\n/Windows\n    protocol: efi\n", "root=UUID=x rw",
        "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n    protocol: efi\n", true, true);
}
test "comments above the first entry stay with it" {
    try expectChange("timeout: 3\n\n# my windows\n/Windows\n", "v",
        "timeout: 3\n\n${CMDLINE}=v\n# BEGIN limen kernels\n# END limen kernels\n\n# my windows\n/Windows\n", true, true);
}
test "an indented entry counts as an entry" {
    try expectChange("timeout: 3\n  /Windows\n", "v",
        "timeout: 3\n${CMDLINE}=v\n# BEGIN limen kernels\n# END limen kernels\n\n  /Windows\n", true, true);
}
test "no entry and no final newline" {
    try expectChange("timeout: 3", "v", "timeout: 3\n${CMDLINE}=v\n# BEGIN limen kernels\n# END limen kernels\n", true, true);
}
test "an existing macro is kept and needs no command line" {
    try expectChange("timeout: 3\n${CMDLINE}=root=x\n\n/Windows\n", null,
        "timeout: 3\n${CMDLINE}=root=x\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n", false, true);
}
test "macro only goes above the block" {
    try expectChange("timeout: 3\n# BEGIN limen kernels\n/Linux\n# END limen kernels\n", "v",
        "timeout: 3\n${CMDLINE}=v\n# BEGIN limen kernels\n/Linux\n# END limen kernels\n", true, false);
}
test "the block goes above a snapshots block" {
    try expectChange("timeout: 3\n${CMDLINE}=x\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n", null,
        "timeout: 3\n${CMDLINE}=x\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n", false, true);
}
test "set up files are ready" {
    try expectPrepared(.ready, "${CMDLINE}=x\n# BEGIN limen kernels\n# END limen kernels\n", null);
}
test "a missing macro without a command line" {
    try expectPrepared(.needs_cmdline, "timeout: 3\n/Windows\n", null);
}
test "half-set-up files are problems" {
    try testing.expectEqualDeep(limine_conf.Problem{ .missing_line = limine_conf.kernels_begin },
        (try prepare(arena, "${CMDLINE}=x\n# END limen kernels\n", "CMDLINE", "v")).problem);
    try testing.expectEqualDeep(limine_conf.Problem.duplicate_macro,
        (try prepare(arena, "${CMDLINE}=a\n${CMDLINE}=b\n/Windows\n", "CMDLINE", "v")).problem);
}
test "setupLines" {
    try testing.expectEqualStrings("${CMDLINE}=v\n# BEGIN limen kernels\n# END limen kernels\n", try setupLines(arena, "CMDLINE", "v", true));
    try testing.expectEqualStrings("# BEGIN limen kernels\n# END limen kernels\n", try setupLines(arena, "CMDLINE", null, true));
    try testing.expectEqualStrings("${X}=v\n", try setupLines(arena, "X", "v", false));
}
test "hasDefaultEntry" {
    try testing.expect(hasDefaultEntry("timeout: 3\n  DEFAULT_ENTRY: 2\n/Linux\n"));
    try testing.expect(!hasDefaultEntry("timeout: 3\n/Linux\n    default_entry: 2\n"));
    try testing.expect(!hasDefaultEntry("timeout: 3\n"));
}
test "kernelCmdline drops loader parameters and normalizes spaces" {
    try testing.expectEqualStrings("root=UUID=x rw quiet", (try kernelCmdline(arena, "BOOT_IMAGE=/vmlinuz-6.18 root=UUID=x  rw\tinitrd=\\initramfs.img quiet\n")).?);
}
test "kernelCmdline keeps quoted values" {
    try testing.expectEqualStrings("root=UUID=x foo=\"a  b\" rw", (try kernelCmdline(arena, "root=UUID=x foo=\"a  b\" rw\n")).?);
}
test "kernelCmdline with nothing left" {
    try testing.expectEqual(null, try kernelCmdline(arena, "\n"));
    try testing.expectEqual(null, try kernelCmdline(arena, "BOOT_IMAGE=/x\n"));
}
```

(`arena` is a test-local `ArenaAllocator` in each test, as in the existing test files.)

- [ ] **Step 2: Run them and see them fail**

Run: `zig build test --summary all`. Expected: compile errors (no `init.zig`, no `no_kernels_block`).

- [ ] **Step 3: Implement the `limine_conf.zig` changes and `src/init.zig`**

- [ ] **Step 4: Run the checks**

Run: `zig build test --summary all`, `zig fmt --check src build.zig`, the `grep` from Global Constraints. Expected: all tests pass, fmt silent, grep empty. Every existing golden case still passes (none lacks both kernels markers).

- [ ] **Step 5: Commit**

```bash
git add src/init.zig src/limine_conf.zig src/main.zig
git commit -m "feat: decide what limen init adds to limine.conf"
```

---

### Task 2: Point sync and kernel-hook at init

**Files:**
- Modify: `src/commands.zig` (`Context`, `syncLocked`, the `runSync` test helper), `src/main.zig` (read `/proc/cmdline`)
- Create: `testdata/sync/error-no-block.case`, `testdata/sync/error-no-block-with-macro.case`

**Interfaces:**
- Consumes: `limine_conf.Problem.no_kernels_block`, `limine_conf.countMacroLines`, `init.setupLines`, `init.kernelCmdline` (Task 1).
- Produces: `Context.running_cmdline: ?[]const u8 = null`: the running kernel's command line, filtered by `init.kernelCmdline`. `main` sets it only when the resolved root is `/` (`root_display` is empty), by a streaming read of `/proc/cmdline` (procfs reports size 0, as `readBootedKernel` in `commands.zig` already handles); unreadable means null. Task 3 uses it.

When `planSync` reports `no_kernels_block`, sync fails as for other limine.conf problems (`limen: <describe>, nothing was changed`, which is also the log outcome), then writes to stderr:

```
Run 'limen init' to add it, or add these lines before the first entry:
<setupLines(macro_name, macro_value, true)>
```

with `macro_value` null when `countMacroLines(conf_text, macro_name) > 0`, else `ctx.running_cmdline orelse "<kernel command line>"`.

- [ ] **Step 1: Write the failing golden cases**

`error-no-block.case`: tree `boot/vmlinuz-6.18.67_1`, `boot/initramfs-6.18.67_1.img`, `usr/lib/modules/6.18.67_1/modules.builtin`, `run/`, `var/log/`; limine.conf `timeout: 3\n\n/Windows\n    protocol: efi\n`; error:

```
limen: /boot/EFI/limine/limine.conf has no limen kernels block, nothing was changed
Run 'limen init' to add it, or add these lines before the first entry:
${CMDLINE}=<kernel command line>
# BEGIN limen kernels
# END limen kernels
```

`error-no-block-with-macro.case`: the same, with `${CMDLINE}=root=UUID=x rw` as the limine.conf's second line; the error is the same without the `${CMDLINE}=` line.

Also a test in `src/commands.zig`, "the missing-block hint uses the running command line": a tree like `populate` but with limine.conf `timeout: 3\n/Windows\n`, `runSync` with `running_cmdline = "root=UUID=y rw"` (add the parameter to the helper); `result.err` contains `${CMDLINE}=root=UUID=y rw\n`; exit `.failure`.

- [ ] **Step 2: Run them and see them fail**

Run: `rm -rf .zig-cache && zig build test --summary all`. Expected: the new cases fail (stderr lacks the hint) and the new test does not compile.

- [ ] **Step 3: Implement `Context.running_cmdline`, the `main.zig` read and the hint in `syncLocked`**

- [ ] **Step 4: Run the checks**

Run: `rm -rf .zig-cache && zig build test --summary all`, `zig fmt --check src build.zig`, the `grep`. Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add src/commands.zig src/main.zig testdata/sync/error-no-block.case testdata/sync/error-no-block-with-macro.case
git commit -m "feat: point at limen init when limine.conf has no kernels block"
```

---

### Task 3: The init command

**Files:**
- Modify: `src/cli.zig`, `src/main.zig`, `src/commands.zig`, `src/state.zig`, `README.md`, `docs/SPEC.md`

**Interfaces:**
- Consumes: `init.prepare`, `init.hasDefaultEntry` (Task 1); `Context.running_cmdline` (Task 2); `execute.execute`, `lock.acquire`, `log`, `state.openTarget`.
- Produces:
  - `cli.Command.init`; `cli.Options.cmdline: ?[]const u8 = null`, set by `--cmdline <value>` or `--cmdline=<value>` anywhere on the line; with any other command → usage error `'--cmdline' only applies to init`. `init` takes no positional arguments.
  - `pub fn init(ctx: *const Context, cmdline_arg: ?[]const u8) Exit` in `src/commands.zig`.
  - `pub fn readConfText(io: Io, arena: Allocator, conf: Conf, failure: *ReadFailure) ![]const u8` in `src/state.zig`, taken out of `readSyncInput`, which calls it.

`commands.init`:
1. `state.openTarget`; no ESP → `limen: the ESP <esp> does not exist`; no limine.conf → the same lookup message as sync. Both exit 1 in every case (no hook-mode leniency).
2. Unless `dry_run`, take the lock exactly as sync does; extract sync's lock acquisition and its two messages into one helper both commands call.
3. `readConfText`, then `prepare(arena, text, config.cmdline_macro, cmdline_arg orelse ctx.running_cmdline)`.
4. Outcomes (stdout unless noted; `<conf>` is the conf's display path, `<what>` is `the ${<macro>}= line and the limen kernels block`, `the limen kernels block` or `the ${<macro>}= line`):
   - `.ready` → `limen: <conf> is already set up, nothing was changed`; log `already set up`.
   - `.needs_cmdline` → stderr `limen: the ${<macro>}= line is missing and the kernel command line is unknown; pass it with --cmdline, nothing was changed`, exit 1.
   - `.problem` → stderr `limen: <describe>, nothing was changed`, exit 1.
   - `.change` with `dry_run` → `limen: <conf> would change to:\n<new text>`.
   - `.change` → `execute` with `.{ .efi_updates = &.{}, .current_conf = text, .new_conf = new_text, .kernels = &.{}, .skipped = &.{} }` (write failures reported as sync reports them), then `limen: added <what> to <conf>, previous version in <name>.old` and `limen: next, run 'limen sync --dry-run' to see the entries, then 'limen sync'`; log `added <what>`.
   - When the change adds the block and `hasDefaultEntry(text)`: stderr `limen: warning: <conf> sets default_entry; the new first entry can change which entry it selects`.
5. Log lines (not in dry runs) use the command name `init`; make the existing log helper take the command name instead of `Mode`.

`main.zig`: dispatch `.init => commands.init(&ctx, options.cmdline)`; the root check names the command (`init changes the ESP and needs root ...`).

Help text, after the `list` line:

```
  init                 Add the kernels block and the command line macro to
                       limine.conf. --cmdline <value> sets the macro's value
                       (default: the running kernel's command line).
```

- [ ] **Step 1: Write the failing tests**

`src/cli.zig`: `init --cmdline "root=x rw"` → `.init` with `cmdline` `root=x rw`; `--cmdline=y init` → `y`; `sync --cmdline x` → usage error `'--cmdline' only applies to init`; `init extra` → `'init' takes no arguments`.

`src/commands.zig`, with a `runInit(arena, root, dry_run, cmdline_arg, running_cmdline)` helper like `runSync`, on a temp root holding a kernel with modules, `run/`, `var/log/` and limine.conf `timeout: 3\n\n/Windows\n    protocol: efi\n`:
- "init adds the macro and the block": running `root=UUID=x rw` → exit ok; limine.conf is `timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n    protocol: efi\n`; `limine.conf.old` is the original; out is `limen: added the ${CMDLINE}= line and the limen kernels block to /boot/EFI/limine/limine.conf, previous version in limine.conf.old\nlimen: next, run 'limen sync --dry-run' to see the entries, then 'limen sync'\n`; the log's last line ends with `init: added the ${CMDLINE}= line and the limen kernels block`.
- "--cmdline wins over the running command line": arg `root=UUID=y ro`, running `root=UUID=x rw` → the macro line is `${CMDLINE}=root=UUID=y ro`.
- "init, then sync fills the block": after init, `runSync` exits ok and the block holds the kernel's entry.
- "init on a set-up file": the file `stale_conf` → out `limen: /boot/EFI/limine/limine.conf is already set up, nothing was changed\n`; no `limine.conf.old`.
- "init dry run": out starts with `limen: /boot/EFI/limine/limine.conf would change to:\n`; limine.conf unchanged; no `limine.conf.old`, no lock file, no log.
- "init without a command line": running null, no arg → exit failure; err `limen: the ${CMDLINE}= line is missing and the kernel command line is unknown; pass it with --cmdline, nothing was changed\n`; limine.conf unchanged.
- "init warns about default_entry": limine.conf `timeout: 3\ndefault_entry: 2\n\n/Windows\n` → err `limen: warning: /boot/EFI/limine/limine.conf sets default_entry; the new first entry can change which entry it selects\n`; exit ok.
- "init without limine.conf": no conf file → exit failure; err starts with `limen: no limine.conf found in /boot`.

- [ ] **Step 2: Run them and see them fail**

Run: `zig build test --summary all`. Expected: compile errors (`Command.init`, `commands.init` missing).

- [ ] **Step 3: Implement the CLI, `state.readConfText`, `commands.init` and the `main.zig` dispatch**

- [ ] **Step 4: Update the docs**

- `README.md`: a `init` row in the commands table (`Add the kernels block and the command line macro to limine.conf.`); rewrite "Setting up limine.conf" to lead with `sudo limen init`, then `limen sync --dry-run` and `sudo limen sync`. Say what `init` adds and where, that the macro's value is the running kernel's command line unless `--cmdline` is given, and that existing entries stay, so delete the old ones for this system once limen's boot. Keep the requirements list (two marker lines, one macro line) for doing it by hand, and the before/after example.
- `docs/SPEC.md` section 6.2: after the macro paragraph, a paragraph on the missing-block error with its hint and on `limen init` (what it adds and where, in one or two sentences, pointing at the design doc). Section 10: add `init` to the command sketch, after `list`, in the sketch's style.

- [ ] **Step 5: Run the checks**

Run: `zig build test --summary all`, `zig fmt --check src build.zig`, the `grep`, and `zig build -Doptimize=ReleaseSafe && ./zig-out/bin/limen --help`. Expected: all pass; the help shows the `init` lines. Try it on a scratch root only, never on `/`: `mkdir -p <scratch>/boot/EFI/limine <scratch>/run <scratch>/var/log && printf 'timeout: 3\n\n/Windows\n' > <scratch>/boot/EFI/limine/limine.conf && ./zig-out/bin/limen --root <scratch> --dry-run init --cmdline 'root=UUID=x rw'` prints the new file with the three lines above `/Windows`.

- [ ] **Step 6: Commit**

```bash
git add src/cli.zig src/main.zig src/commands.zig src/state.zig README.md docs/SPEC.md
git commit -m "feat: add limen init"
```
