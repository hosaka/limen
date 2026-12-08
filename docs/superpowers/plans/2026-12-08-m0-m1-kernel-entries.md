# limen M0 and M1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Scaffold limen (M0) and make `limen sync`, `limen list` and the `kernel-hook` entry point keep the
kernels block of limine.conf in sync, taking over the logic of the `60-limine` bash hook (M1).

**Architecture:** Every mutating command reads state, plans the result as plain data with pure functions, then
executes the plan or prints it (`--dry-run`). Pure modules work on byte slices and small structs and carry
their own unit tests. I/O lives only in `esp.zig`, `state.zig`, `execute.zig`, `lock.zig`, `log.zig` and the
orchestration in `commands.zig`. Kernel file naming sits behind the layout seam (`layout.zig` plus one file per
variant in `src/layout/`), and nothing else knows about `vmlinuz-<ver>`.

**Tech Stack:** Zig 0.17.1, standard library only.

**Spec:** `docs/SPEC.md`. This plan covers milestones M0 and M1 (spec section 14). M2 (snapshots) and M3
(recovery) get their own plans after M1 passes its acceptance on the target machine.

## Global Constraints

- Zig **0.17.1**. Use only <https://ziglang.org/documentation/0.17.1/> and the std source at
  `/usr/lib/zig/0.17/lib/zig/std/`, which wins over docs and memory. Never use master docs or snippets from
  0.11 to 0.15. The API table in spec section 4.1 is verified.
- No `zig fetch` dependencies, no C libraries, do not link libc. The native build is a static binary.
- `build.zig.zon`: `.name = .limen`, `.version = "0.1.0"`, `.minimum_zig_version = "0.17.1"`, no dependencies.
- Release builds use `-Doptimize=ReleaseSafe`.
- License `GPL-3.0-or-later`.
- Commits follow Conventional Commits, and comments explain only a non-obvious *why* (`AGENTS.md`).
- Nothing distribution-specific in `src/`: `grep -rn "Void\|VOID\|xbps" src/` prints nothing. Fixtures in
  `testdata/` may name Void.
- The default command line macro is `CMDLINE`.
- limine.conf output: LF line endings, 4-space indentation inside entries, every block starts with
  `# written by limen, edits are overwritten`.
- Every file limen writes on the ESP goes through `esp.writeAtomic` (temporary file, `file.sync`, rename,
  directory sync).
- Messages start with `limen: `, name the file involved and say whether anything changed. Exit codes: 0 ok,
  1 error, 2 usage or configuration error.
- Paths in messages are shown as on the target system (`/boot/EFI/limine/limine.conf`). With a `--root` other
  than `/`, the resolved root is prefixed (`/mnt/boot/...`).
- Do the work on a branch, not `main`.

## Decisions this plan adds to the spec

These calls were made while planning. Follow them; the user reviews them with the plan.

- `--root` is resolved with `realPath` at startup, so the hook's `--root .` becomes `/`. The default config
  `<root>/etc/limen.conf`, the lock `<root>/run/limen.lock` and the log `<root>/var/log/limen.log` are
  root-relative. With root `/` these are exactly the spec's paths, and an image chroot gets its own lock and log.
- M1 copies an existing snapshots block through unchanged. Rendering it, and detecting snapshot mode, are M2.
- Config: a key set twice is an error, comments are whole lines only, and an empty value for `limine_conf` or
  `title` means unset. `dist/limen.conf` puts explanations on their own lines so that uncommenting a key line
  always gives a valid line.
- `BOOT*.EFI` files match case-insensitively on the ESP and in `<root>/usr/share/limine/`.
- A kernel without an initramfs still gets an entry, as with `60-limine`, plus a warning on stderr.
- Title: config `title`, else `PRETTY_NAME` from `<root>/etc/os-release` (falling back to
  `<root>/usr/lib/os-release`), else `NAME`, else `Linux`. Control characters become spaces.
- Every run that took the lock appends one log line, whether it succeeded or failed. A failed log write is a
  warning, never a failure.
- A missing explicit `-c` file is exit 2. `kernel-hook` exits 0 silently when the ESP or limine.conf is missing.
- `list` shows the running kernel from `/proc/sys/kernel/osrelease`.
- `kernel-hook` and `sync` without `--dry-run` need euid 0, checked before anything else.

## Review Focus

1. **limine.conf with CRLF line endings, trailing whitespace on marker lines, or an END marker as the last
   line without a newline:** markers still match, bytes outside the blocks are kept exactly, and the written
   block ends with `\n`. Tested in Task 5.
2. **A user uncommenting lines of the example config:** every `# key = default` line in `dist/limen.conf`
   uncommented parses to the defaults. Tested in Task 3.
3. **An ESP that shows the EFI binary in lower case** (`bootx64.efi` with vfat `shortname=lower`) while the
   package has `BOOTX64.EFI`: still updated. Tested in Task 7.
4. **A root without `run/` or `var/log/`** (image chroot, a fresh `--root`): the lock fails at once with a
   clear message and nothing changed, and a missing log directory is only a warning. Tested in Tasks 9 and 10.
5. **Kernel look-alikes in the ESP root** (`vmlinuz-6.18.67_1.bak`, a directory named `vmlinuz-x`, an
   initramfs without vmlinuz, a module directory without `modules.builtin`): never rendered, and a skipped
   vmlinuz warns. Tested in Tasks 4 and 7.

---

## File structure

| File | Responsibility | Pure |
|---|---|---|
| `build.zig`, `build.zig.zon` | one executable module, `build_options` (`version`, `dist_dir`, `testdata_dir`), test step | |
| `src/main.zig` | process entry: parse args, resolve root, load config, root check, dispatch, exit code; `test` block importing every module | |
| `src/cli.zig` | argument parsing, help text | yes |
| `src/config.zig` | `/etc/limen.conf` parsing, defaults, validation | yes |
| `src/reason.zig` | Zig error → short English reason | yes |
| `src/version.zig` | `sort -V` ordering | yes |
| `src/layout.zig` | kernel layout seam: shared types, variant switch, sorting | yes |
| `src/layout/versioned.zig` | `vmlinuz-<ver>` / `initramfs-<ver>.img` / `modules/<ver>/modules.builtin` | yes |
| `src/limine_conf.zig` | markers, macro line, block replacement, problem messages, line sanitizing | yes |
| `src/os_release.zig` | title from os-release text | yes |
| `src/kernels.zig` | kernels block entry rendering | yes |
| `src/plan.zig` | `planSync`: sync input → plan or problem | yes |
| `src/reserve.zig` | space reserve in bytes | yes |
| `src/list.zig` | `list` output rendering, size formatting | yes |
| `src/esp.zig` | limine.conf search, file listing, free space, atomic writes, directory sync | no |
| `src/state.zig` | opening the target, reading the sync input and the layout input | no |
| `src/execute.zig` | carrying out a plan | no |
| `src/lock.zig` | `<root>/run/limen.lock` | no |
| `src/log.zig` | log line format (pure) and append | mixed |
| `src/commands.zig` | `sync`, `kernel-hook`, `list`: lock → read → plan → execute/print → report → log | no |
| `src/sync_cases_test.zig` | golden harness over `testdata/sync/*.case` | test |
| `dist/limen.conf` | example config | |
| `dist/void/kernel.d/post-install/60-limen`, `post-remove/60-limen` | xbps kernel hook | |
| `testdata/sync/*.case` | golden cases | |

---

### Task 1: Scaffold

**Files:**
- Create: `build.zig`, `build.zig.zon`, `src/main.zig`, `LICENSE`, `.gitignore`
- Modify: `README.md`

**Interfaces:**
- Produces: module `build_options` with `version: []const u8`. Later tasks add `dist_dir` (Task 3) and
  `testdata_dir` (Task 10) with `options.addOptionPathDirectory(name, b.path(dir))`, which tests open relative
  to the current directory (verified to work in 0.17.1).

- [ ] **Step 1: Branch and commit the design documents**

```bash
git switch -c m1-kernel-entries
git add AGENTS.md docs/
git commit -m "docs: add specification, agent conventions and the M0/M1 plan"
```

- [ ] **Step 2: Generate and trim the project**

Run `zig init` in the repository root, which writes `.name = .limen` and a generated `.fingerprint`. Delete
`src/root.zig`. In `build.zig.zon`, set `.version = "0.1.0"` and keep `.paths` at `build.zig`,
`build.zig.zon`, `src`. Rewrite `build.zig` around a single module created from `src/main.zig`:
`addExecutable` named `limen`, `installArtifact`, a `run` step, a `test` step that runs `addTest` on the same
module, and `b.addOptions()` attached as `build_options` with `addOption([]const u8, "version",
@import("build.zig.zon").version)`.

- [ ] **Step 3: Write the failing test** in `src/main.zig`

```zig
test "build options carry the version" {
    try std.testing.expectEqualStrings("0.1.0", build_options.version);
}
```

Also add a top-level `test { }` block that will `_ = @import("<module>.zig");` every module as the modules
are added. Each later task adds its own line.

- [ ] **Step 4: Run it**

Run: `zig build test --summary all`. The test fails only if the version option isn't wired; fix until it
reports `1/1 tests passed`.

- [ ] **Step 5: `pub fn main(init: std.process.Init) !void` that does nothing yet; license, README, ignore file**

- `cp /usr/share/licenses/GPL-3 LICENSE`. `head -2 LICENSE` shows `GNU GENERAL PUBLIC LICENSE` and
  `Version 3, 29 June 2007`.
- `README.md`: the title, one paragraph saying what limen does (spec opening paragraph), and
  `License: GPL-3.0-or-later, see LICENSE.`
- `.gitignore`: `zig-out/` and `.zig-cache/`.

- [ ] **Step 6: Verify the build**

Run: `zig build -Doptimize=ReleaseSafe && file zig-out/bin/limen`
Expected: `ELF 64-bit LSB executable, x86-64, ... statically linked`.

- [ ] **Step 7: Commit**

```bash
git add build.zig build.zig.zon src/main.zig LICENSE README.md .gitignore
git commit -m "chore: scaffold the zig project"
```

---

### Task 2: Command line parsing

**Files:**
- Create: `src/cli.zig`
- Modify: `src/main.zig`

**Interfaces:**
- Produces:
  - `pub const Command = enum { sync, list, kernel_hook };`
  - `pub const Options = struct { dry_run: bool = false, verbose: bool = false, config_path: ?[]const u8 = null, root: []const u8 = "/" };`
  - `pub const Invocation = struct { command: Command, options: Options };`
  - `pub const Parsed = union(enum) { help, version, run: Invocation, usage_error: []const u8 };`
  - `pub fn parse(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Parsed` (`args`
    excludes argv[0])
  - `pub const help_text: []const u8`

Rules: arguments are scanned left to right. `-h`/`--help` and `-V`/`--version` return as soon as they're
reached. Options may come before or after the command. Value options are `-c <v>`, `--config <v>`,
`--config=<v>`, `-r <v>`, `--root <v>` and `--root=<v>`. After `kernel-hook`, every remaining argument is
ignored. `sync` and `list` take no arguments.

- [ ] **Step 1: Write the failing tests** in `src/cli.zig`

```zig
test "options before and after the command" {
    const p = try parse(arena, &.{ "-n", "sync", "--root", "/mnt", "-v" });
    try testing.expectEqual(Command.sync, p.run.command);
    try testing.expect(p.run.options.dry_run and p.run.options.verbose);
    try testing.expectEqualStrings("/mnt", p.run.options.root);
}

test "value options inline or as the next argument" {
    try testing.expectEqualStrings("/x", (try parse(arena, &.{ "--config=/x", "list" })).run.options.config_path.?);
    try testing.expectEqualStrings("/y", (try parse(arena, &.{ "list", "-c", "/y" })).run.options.config_path.?);
}

test "kernel-hook ignores everything after it" {
    const p = try parse(arena, &.{ "--root", ".", "kernel-hook", "linux6.18", "6.18.67_1", "--bogus" });
    try testing.expectEqual(Command.kernel_hook, p.run.command);
    try testing.expectEqualStrings(".", p.run.options.root);
}

test "help and version win where they appear" {
    try testing.expectEqual(Parsed.help, try parse(arena, &.{ "sync", "--help" }));
    try testing.expectEqual(Parsed.version, try parse(arena, &.{"-V"}));
}

test "usage errors" {
    const cases = [_]struct { args: []const []const u8, message: []const u8 }{
        .{ .args = &.{}, .message = "missing command" },
        .{ .args = &.{"frobnicate"}, .message = "unknown command 'frobnicate'" },
        .{ .args = &.{ "sync", "--bogus" }, .message = "unknown option '--bogus'" },
        .{ .args = &.{ "sync", "-c" }, .message = "option '-c' needs a value" },
        .{ .args = &.{ "sync", "extra" }, .message = "'sync' takes no arguments" },
    };
    for (cases) |c| try testing.expectEqualStrings(c.message, (try parse(arena, c.args)).usage_error);
}
```

(`arena` is a test-local `std.heap.ArenaAllocator` over `testing.allocator`.)

- [ ] **Step 2: Run them**

Run: `zig build test`. Expected: FAIL, `parse` is not defined.

- [ ] **Step 3: Implement `parse` and `help_text`**

`help_text`, exactly:

```
Usage: limen [options] <command>

Keeps the Limine boot menu in sync with the installed kernels.

Commands:
  sync                 Rebuild limine.conf from the current state: update the EFI
                       binary and render the kernels block.
  list                 Show the ESP, limine.conf and the installed kernels.

Integration entry points (called by hook scripts, not meant to be typed):
  kernel-hook [<argument>...]

Options:
  -n, --dry-run        Print the planned file actions and the new limine.conf;
                       change nothing.
  -c, --config <file>  Config file (default /etc/limen.conf; a missing default
                       file means defaults).
  -r, --root <dir>     Operate on the system mounted at <dir> (default /).
  -v, --verbose        Explain decisions.
  -h, --help           Show this help.
  -V, --version        Show the version.
```

- [ ] **Step 4: Wire `main`**

Read args with `init.minimal.args.toSlice(arena)` and skip argv[0]. Then:
- `help`: print `help_text` to stdout, exit 0.
- `version`: print `limen 0.1.0\n` from `build_options.version`, exit 0.
- `usage_error`: print `limen: {message}\nRun 'limen --help' for usage.\n` to stderr, exit 2.
- `run`: for now, print `limen: {command} is not implemented yet\n` and exit 1. Tasks 10 and 11 replace this.

Write to stdout and stderr through `std.Io.File.Writer` with buffers, flush both, and exit with
`std.process.exit`.

- [ ] **Step 5: Run the tests, then check the binary**

Run: `zig build test`. Expected: PASS.
Run: `zig build && ./zig-out/bin/limen -V; ./zig-out/bin/limen bogus; echo $?`
Expected: `limen 0.1.0`, then the usage message, then `2`.

- [ ] **Step 6: Commit**

```bash
git add src/cli.zig src/main.zig
git commit -m "feat: parse the command line"
```

---

### Task 3: Configuration file

**Files:**
- Create: `src/config.zig`, `src/reason.zig`, `dist/limen.conf`
- Modify: `build.zig` (option `dist_dir`), `src/main.zig`

**Interfaces:**
- Produces (`config.zig`):
  - `pub const SnapshotsMode = enum { auto, off };`
  - `pub const SkipTypes = struct { single: bool = false, pre: bool = false, post: bool = false };`
  - `pub const Reserve = union(enum) { auto, mib: u32 };`
  - `pub const Config = struct { esp: []const u8 = "/boot", limine_conf: ?[]const u8 = null, title: ?[]const u8 = null, cmdline_macro: []const u8 = "CMDLINE", update_efi: bool = true, snapshots: SnapshotsMode = .auto, snapshots_dir: []const u8 = "/.snapshots", snapper_subvolume: []const u8 = "/", skip_types: SkipTypes = .{}, max_entries: u32 = 10, reserve: Reserve = .auto, snapshot_cmdline_append: []const u8 = "" };`
  - `pub const Invalid = struct { line: usize, message: []const u8 };`
  - `pub const Result = union(enum) { ok: Config, invalid: Invalid };`
  - `pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Result` (string values may point into `text`)
- Produces (`reason.zig`): `pub fn reason(err: anyerror) []const u8`, which maps `FileNotFound` → `no such
  file or directory`, `AccessDenied` and `PermissionDenied` → `permission denied`, `NoSpaceLeft` → `no space
  left on the device`, `ReadOnlyFileSystem` → `read-only file system`, `StreamTooLong` → `file too large`,
  `IsDir` → `is a directory`, `OutOfMemory` → `out of memory`, and anything else to `@errorName(err)`.

Each line is either blank, a comment (first non-blank character `#`), or `key = value`, where whitespace
around the key and the value is trimmed. Validation and exact messages:

| Key | Accepts | Message on a bad value `v` |
|---|---|---|
| `esp`, `snapshots_dir`, `snapper_subvolume` | absolute path | `invalid value 'v' for 'esp', expected an absolute path` |
| `limine_conf` | relative path, empty = unset | `invalid value 'v' for 'limine_conf', expected a path relative to esp` |
| `title` | any text, empty = unset | |
| `cmdline_macro` | `[A-Za-z0-9_]+` | `invalid value 'v' for 'cmdline_macro', expected letters, digits and _` |
| `update_efi` | `yes`, `no` | `invalid value 'v' for 'update_efi', expected yes or no` |
| `snapshots` | `auto`, `off` | `invalid value 'v' for 'snapshots', expected auto or off` |
| `skip_types` | `single`, `pre`, `post`, separated by commas and/or spaces, may be empty | `invalid value 'v' for 'skip_types', expected single, pre or post` |
| `max_entries` | decimal `u32` | `invalid value 'v' for 'max_entries', expected a number` |
| `reserve` | `auto` or decimal `u32` MiB | `invalid value 'v' for 'reserve', expected auto or a number of MiB` |
| `snapshot_cmdline_append` | any text, may be empty | |

Other messages: `unknown key 'k'`, `'k' is set twice`, `expected 'key = value'`. An empty value for any key
not marked "empty" in the table is `invalid value '' for 'k', ...` with that key's wording.

- [ ] **Step 1: Write the failing tests** in `src/config.zig`

```zig
test "empty text gives the defaults" {
    try testing.expectEqualDeep(Config{}, (try parse(arena, "")).ok);
}

test "values" {
    const c = (try parse(arena,
        \\esp = /efi
        \\max_entries = 0
        \\reserve = 512
        \\skip_types = pre, post
        \\update_efi = no
        \\cmdline_macro = MY_CMDLINE
        \\
    )).ok;
    try testing.expectEqualStrings("/efi", c.esp);
    try testing.expectEqual(@as(u32, 0), c.max_entries);
    try testing.expectEqual(Reserve{ .mib = 512 }, c.reserve);
    try testing.expectEqual(SkipTypes{ .pre = true, .post = true }, c.skip_types);
    try testing.expect(!c.update_efi);
    try testing.expectEqualStrings("MY_CMDLINE", c.cmdline_macro);
}

test "comments, blank lines and surrounding whitespace" {
    try testing.expectEqualStrings("My Linux", (try parse(arena, "  # c\n\n  title =   My Linux  \n")).ok.title.?);
}

test "empty optional values mean unset" {
    const c = (try parse(arena, "limine_conf =\ntitle =\n")).ok;
    try testing.expect(c.limine_conf == null and c.title == null);
}

test "invalid lines name the line and the problem" {
    const cases = [_]struct { text: []const u8, line: usize, message: []const u8 }{
        .{ .text = "colour = blue", .line = 1, .message = "unknown key 'colour'" },
        .{ .text = "esp = /a\nesp = /b", .line = 2, .message = "'esp' is set twice" },
        .{ .text = "max_entries", .line = 1, .message = "expected 'key = value'" },
        .{ .text = "update_efi = maybe", .line = 1, .message = "invalid value 'maybe' for 'update_efi', expected yes or no" },
        .{ .text = "esp = boot", .line = 1, .message = "invalid value 'boot' for 'esp', expected an absolute path" },
        .{ .text = "skip_types = snapshot", .line = 1, .message = "invalid value 'snapshot' for 'skip_types', expected single, pre or post" },
        .{ .text = "max_entries = -1", .line = 1, .message = "invalid value '-1' for 'max_entries', expected a number" },
    };
    for (cases) |c| {
        const invalid = (try parse(arena, c.text)).invalid;
        try testing.expectEqual(c.line, invalid.line);
        try testing.expectEqualStrings(c.message, invalid.message);
    }
}

test "dist/limen.conf with every key line uncommented parses to the defaults" {
    // read build_options.dist_dir ++ "/limen.conf"; every line "# <field> =" or "# <field> = <v>" for a
    // field of Config loses its "# "; each field name occurs in exactly one such line
    try testing.expectEqualDeep(Config{}, (try parse(arena, uncommented)).ok);
}
```

- [ ] **Step 2: Run them**

Run: `zig build test`. Expected: FAIL to compile, `parse` is not defined.

- [ ] **Step 3: Implement `parse` and `reason`, and write `dist/limen.conf`**

`dist/limen.conf` opens with two comment lines: every key is optional and the commented values are the
defaults, and an unknown key is an error. Then, for each key in the order of spec section 11, comes one or
more explanation comment lines (the spec's descriptions) followed by the line `# key = default`. Use the
defaults from `Config`, with `cmdline_macro = CMDLINE`, and leave nothing after the value on that line. Add
`dist_dir` to `build.zig` with `addOptionPathDirectory("dist_dir", b.path("dist"))`.

- [ ] **Step 4: Run the tests**

Run: `zig build test`. Expected: PASS.

- [ ] **Step 5: Load the config in `main`**

- Resolve the root with `std.Io.Dir.cwd().realPathFileAlloc(io, options.root, arena)` and open it. The root
  display is `""` when the resolved root is `/`, otherwise the resolved path. On failure, print
  `limen: cannot use root {arg}: {reason}`, exit 2.
- Without `-c`, read `etc/limen.conf` from the root dir. If it's missing, use the defaults. With `-c`, read
  the given path relative to the current directory. If it's missing, print
  `limen: cannot read {path}: {reason}`, exit 2.
- Read with a 64 KiB limit. An `invalid` result prints `limen: {display path}:{line}: {message}`, exit 2.

Check: `printf 'colour = blue\n' > /tmp/claude-1000/s/692240090866/scratchpad/bad.conf; ./zig-out/bin/limen -c /tmp/claude-1000/s/692240090866/scratchpad/bad.conf list; echo $?`
Expected: `limen: /tmp/.../bad.conf:1: unknown key 'colour'`, then `2`.

- [ ] **Step 6: Commit**

```bash
git add src/config.zig src/reason.zig dist/limen.conf build.zig src/main.zig
git commit -m "feat: read the configuration file"
```

---

### Task 4: Kernel discovery behind the layout seam

**Files:**
- Create: `src/version.zig`, `src/layout.zig`, `src/layout/versioned.zig`

**Interfaces:**
- Produces (`version.zig`): `pub fn order(a: []const u8, b: []const u8) std.math.Order`
- Produces (`layout.zig`):
  - `pub const modules_dir = "usr/lib/modules";` (the reader lists this directory under a root)
  - `pub const EspFile = struct { name: []const u8, size: u64 };`
  - `pub const ModuleDir = struct { name: []const u8, has_modules_builtin: bool };`
  - `pub const Input = struct { esp_files: []const EspFile, module_dirs: []const ModuleDir };`
  - `pub const Kernel = struct { version: []const u8, vmlinuz: EspFile, initramfs: ?EspFile };`
  - `pub const Discovery = struct { kernels: []const Kernel, skipped: []const Kernel };` (`skipped` = no modules)
  - `pub fn discover(arena: Allocator, input: Input) Allocator.Error!Discovery`, with both lists newest first
- Produces (`layout/versioned.zig`): `pub fn discover(arena: Allocator, input: layout.Input) Allocator.Error!layout.Discovery` (unsorted)

`layout.zig` holds `const Variant = enum { versioned };` and `const active: Variant = .versioned;`. It
switches on `active` to call the variant, then sorts both lists with `version.order`, descending. Nothing
outside `layout.zig` names a variant.

Version order: split each string into maximal runs of digits and non-digits, and compare run by run. Two
digit runs compare numerically: strip leading zeros, then compare length, then bytes, so nothing can
overflow. Any other pair of runs compares bytewise. A string that runs out first is smaller. If all runs
are equal, compare the whole strings bytewise so the order is total.

Versioned variant: an ESP file named `vmlinuz-<ver>` with a non-empty `<ver>` is a kernel. Its initramfs is
the ESP file named `initramfs-<ver>.img`, if present. It is skipped unless a `ModuleDir` named `<ver>` has
`has_modules_builtin`.

- [ ] **Step 1: Write the failing tests**

```zig
// version.zig
test "order matches sort -V" {
    try testing.expectEqual(std.math.Order.lt, order("6.18.9_1", "6.18.10_1"));
    try testing.expectEqual(std.math.Order.lt, order("6.18.67_1", "6.18.67_2"));
    try testing.expectEqual(std.math.Order.lt, order("6.12.60_1", "6.18.1_1"));
    try testing.expectEqual(std.math.Order.lt, order("6.18", "6.18.1"));
    try testing.expectEqual(std.math.Order.eq, order("6.18.67_1", "6.18.67_1"));
    try testing.expectEqual(std.math.Order.lt, order("1.99999999999999999999999", "1.100000000000000000000000"));
    try testing.expectEqual(std.math.Order.lt, order("6.018_1", "6.18_1"));
}

// layout.zig, with a helper that builds Input from names (size = 1 each) and module dirs
test "kernels newest first, initramfs optional" {
    const d = try discover(arena, input(
        &.{ "vmlinuz-6.18.9_1", "vmlinuz-6.18.10_1", "initramfs-6.18.10_1.img", "config-6.18.10_1" },
        &.{ .{ .name = "6.18.9_1", .has_modules_builtin = true }, .{ .name = "6.18.10_1", .has_modules_builtin = true } },
    ));
    try testing.expectEqual(@as(usize, 2), d.kernels.len);
    try testing.expectEqualStrings("6.18.10_1", d.kernels[0].version);
    try testing.expectEqualStrings("initramfs-6.18.10_1.img", d.kernels[0].initramfs.?.name);
    try testing.expectEqualStrings("6.18.9_1", d.kernels[1].version);
    try testing.expect(d.kernels[1].initramfs == null);
    try testing.expectEqual(@as(usize, 0), d.skipped.len);
}

test "a vmlinuz without modules.builtin is skipped" {
    const d = try discover(arena, input(
        &.{ "vmlinuz-6.18.25_1", "vmlinuz-6.18.26_1" },
        &.{.{ .name = "6.18.25_1", .has_modules_builtin = false }},
    ));
    try testing.expectEqual(@as(usize, 0), d.kernels.len);
    try testing.expectEqualStrings("6.18.26_1", d.skipped[0].version);
    try testing.expectEqualStrings("6.18.25_1", d.skipped[1].version);
}

test "look-alikes are never kernels" {
    const d = try discover(arena, input(
        &.{ "vmlinuz-6.18.67_1.bak", "vmlinuz-", "initramfs-6.18.66_1.img", "vmlinuz-6.18.67_1", "initramfs-6.18.67_1.img" },
        &.{.{ .name = "6.18.67_1", .has_modules_builtin = true }},
    ));
    try testing.expectEqual(@as(usize, 1), d.kernels.len);
    try testing.expectEqualStrings("6.18.67_1", d.kernels[0].version);
    try testing.expectEqual(@as(usize, 1), d.skipped.len);
    try testing.expectEqualStrings("6.18.67_1.bak", d.skipped[0].version);
}
```

- [ ] **Step 2: Run them**

Run: `zig build test`. Expected: FAIL to compile, `order` and `discover` are not defined.

- [ ] **Step 3: Implement `version.order`, `layout.discover` and `versioned.discover`**

- [ ] **Step 4: Run the tests**

Run: `zig build test`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/version.zig src/layout.zig src/layout/versioned.zig src/main.zig
git commit -m "feat: discover installed kernels behind the layout seam"
```

---

### Task 5: limine.conf blocks

**Files:**
- Create: `src/limine_conf.zig`

**Interfaces:**
- Produces:
  - `pub const kernels_begin = "# BEGIN limen kernels";`, `kernels_end = "# END limen kernels"`,
    `snapshots_begin = "# BEGIN limen snapshots"`, `snapshots_end = "# END limen snapshots"`
  - `pub const block_header = "# written by limen, edits are overwritten";`
  - `pub const Span = struct { start: usize, end: usize };`. A block span runs from the start of its BEGIN
    line to just after its END line's `\n`, or to the end of the text if the END line has no newline.
  - `pub const Parsed = struct { kernels: Span, snapshots: ?Span, macro_value: []const u8 };`
  - `pub const Problem = union(enum) { missing_line: []const u8, duplicate_line: []const u8, end_before_begin: []const u8, blocks_overlap, old_markers, missing_macro, duplicate_macro };`
  - `pub const ParseResult = union(enum) { ok: Parsed, problem: Problem };`
  - `pub fn parse(text: []const u8, macro_name: []const u8) ParseResult`
  - `pub fn describe(w: *std.Io.Writer, problem: Problem, macro_name: []const u8, conf_display: []const u8) std.Io.Writer.Error!void`
  - `pub fn replaceKernelsBlock(gpa: Allocator, text: []const u8, parsed: Parsed, entries: []const u8) Allocator.Error![]u8`
  - `pub fn sanitizeLine(arena: Allocator, s: []const u8) Allocator.Error![]const u8`. It turns control
    characters into spaces and trims spaces at both ends.

Rules:
- A marker line equals the marker after trailing spaces, tabs and `\r` are trimmed. Leading whitespace makes
  it content.
- Each marker may appear at most once, each BEGIN must come before its END, and the blocks must not overlap.
  The kernels block is required. The snapshots block is optional in M1, and when present it's copied
  unchanged.
- `old_markers` is reported only when neither kernels marker exists and a `# BEGIN 60-limine` line does.
- Only the first problem is reported, checked in this order: the kernels markers (old markers, duplicate,
  missing, END before BEGIN), the snapshots markers (same order), overlap, then the macro. So the
  pre-migration file, which also lacks `${CMDLINE}=`, reports `old_markers`.
- The macro line is a line outside the limen blocks that starts with `${<macro_name>}=` once leading spaces and
  tabs are stripped. Its value is the rest of the line, with trailing spaces, tabs and `\r` trimmed. It must
  occur exactly once.
- `replaceKernelsBlock` writes `kernels_begin`, `block_header`, `entries` and `kernels_end`, each line ending
  in `\n`, in place of the kernels span. Every other byte is copied unchanged.

- [ ] **Step 1: Write the failing tests**

```zig
const base =
    "timeout: 3\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\nold\n# END limen kernels\n/Windows\n";

test "parse finds the kernels block and the macro" {
    const p = parse(base, "CMDLINE").ok;
    try testing.expectEqualStrings("# BEGIN limen kernels\nold\n# END limen kernels\n", base[p.kernels.start..p.kernels.end]);
    try testing.expect(p.snapshots == null);
    try testing.expectEqualStrings("root=UUID=x rw", p.macro_value);
}

test "replace keeps everything outside the block byte for byte" {
    const out = try replaceKernelsBlock(arena, base, parse(base, "CMDLINE").ok, "/Linux\n");
    try testing.expectEqualStrings(
        "timeout: 3\n${CMDLINE}=root=UUID=x rw\n# BEGIN limen kernels\n# written by limen, edits are overwritten\n/Linux\n# END limen kernels\n/Windows\n",
        out,
    );
}

test "CRLF, trailing whitespace and no final newline" {
    const text = "a\r\n${CMDLINE}=x\r\n# BEGIN limen kernels \r\nold\r\n# END limen kernels\t";
    const p = parse(text, "CMDLINE").ok;
    try testing.expectEqualStrings("x", p.macro_value);
    try testing.expectEqualStrings(
        "a\r\n${CMDLINE}=x\r\n# BEGIN limen kernels\n# written by limen, edits are overwritten\n/Linux\n# END limen kernels\n",
        try replaceKernelsBlock(arena, text, p, "/Linux\n"),
    );
}

test "the snapshots block is found and left alone" {
    const text = base ++ "# BEGIN limen snapshots\nkeep me\n# END limen snapshots\n";
    const p = parse(text, "CMDLINE").ok;
    try testing.expect(p.snapshots != null);
    try testing.expect(std.mem.endsWith(u8, try replaceKernelsBlock(arena, text, p, "/Linux\n"),
        "# BEGIN limen snapshots\nkeep me\n# END limen snapshots\n"));
}

test "problems" {
    const m = "${CMDLINE}=x\n";
    try expectProblem(.{ .missing_line = kernels_end }, m ++ "# BEGIN limen kernels\n");
    try expectProblem(.{ .missing_line = kernels_begin }, m ++ "  # BEGIN limen kernels\n# BEGIN limen kernels!\n# END limen kernels\n");
    try expectProblem(.{ .duplicate_line = kernels_begin }, m ++ "# BEGIN limen kernels\n# BEGIN limen kernels\n# END limen kernels\n");
    try expectProblem(.{ .end_before_begin = kernels_end }, m ++ "# END limen kernels\n# BEGIN limen kernels\n");
    try expectProblem(.blocks_overlap, m ++ "# BEGIN limen kernels\n# BEGIN limen snapshots\n# END limen kernels\n# END limen snapshots\n");
    try expectProblem(.{ .missing_line = snapshots_end }, m ++ "# BEGIN limen kernels\n# END limen kernels\n# BEGIN limen snapshots\n");
    try expectProblem(.old_markers, m ++ "# BEGIN 60-limine\n# END 60-limine\n");
    try expectProblem(.missing_macro, "# BEGIN limen kernels\n${CMDLINE}=x\n# END limen kernels\n");
    try expectProblem(.duplicate_macro, m ++ m ++ "# BEGIN limen kernels\n# END limen kernels\n");
}

test "describe" {
    const path = "/boot/EFI/limine/limine.conf";
    try expectDescribed("the '# END limen kernels' line is missing from /boot/EFI/limine/limine.conf", .{ .missing_line = kernels_end }, path);
    try expectDescribed("the '# BEGIN limen kernels' line appears more than once in /boot/EFI/limine/limine.conf", .{ .duplicate_line = kernels_begin }, path);
    try expectDescribed("the '# END limen kernels' line comes before its BEGIN line in /boot/EFI/limine/limine.conf", .{ .end_before_begin = kernels_end }, path);
    try expectDescribed("the limen kernels and limen snapshots blocks overlap in /boot/EFI/limine/limine.conf", .blocks_overlap, path);
    try expectDescribed("/boot/EFI/limine/limine.conf still has the 60-limine markers: rename '# BEGIN 60-limine' to '# BEGIN limen kernels' and '# END 60-limine' to '# END limen kernels'", .old_markers, path);
    try expectDescribed("the ${CMDLINE}= line is missing from /boot/EFI/limine/limine.conf; limine expands an undefined macro to nothing, so the entries would boot without root=", .missing_macro, path);
    try expectDescribed("the ${CMDLINE}= line appears more than once in /boot/EFI/limine/limine.conf", .duplicate_macro, path);
}

test "sanitizeLine" {
    try testing.expectEqualStrings("My Linux", try sanitizeLine(arena, " My\tLinux\x07\n"));
}
```

(`expectProblem` parses with macro `CMDLINE` and compares the `problem` with `expectEqualDeep`.
`expectDescribed` renders with macro `CMDLINE` into a `std.Io.Writer.Allocating`.)

- [ ] **Step 2: Run them**

Run: `zig build test`. Expected: FAIL to compile.

- [ ] **Step 3: Implement the interface above**

- [ ] **Step 4: Run the tests**

Run: `zig build test`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/limine_conf.zig src/main.zig
git commit -m "feat: find and replace limen's block in limine.conf"
```

---

### Task 6: Planning a sync

**Files:**
- Create: `src/os_release.zig`, `src/kernels.zig`, `src/plan.zig`

**Interfaces:**
- Consumes: `layout.Kernel`, `layout.Discovery` (Task 4); `limine_conf.parse`, `replaceKernelsBlock`,
  `sanitizeLine`, `Problem` (Task 5).
- Produces:
  - `os_release.title(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8`: `PRETTY_NAME`, else
    `NAME`. Values may be bare, double-quoted (with `\"`, `\\`, `\$` and `` \` `` unescaped) or
    single-quoted.
  - `kernels.renderEntries(w: *std.Io.Writer, title: []const u8, macro_name: []const u8, kernels: []const layout.Kernel) std.Io.Writer.Error!void`,
    which asserts `kernels.len > 0`.
  - `pub const EfiBinary = struct { name: []const u8, package_bytes: []const u8, differs: bool };`
  - `pub const SyncInput = struct { conf_text: []const u8, macro_name: []const u8, title: []const u8, discovery: layout.Discovery, efi: []const EfiBinary };`
  - `pub const Plan = struct { efi_updates: []const EfiBinary, current_conf: []const u8, new_conf: ?[]const u8, kernels: []const layout.Kernel, skipped: []const layout.Kernel };`
    `new_conf` is `null` when the result is byte-identical.
  - `pub const Problem = union(enum) { conf: limine_conf.Problem, no_kernels };`
  - `pub const Result = union(enum) { ok: Plan, problem: Problem };`
  - `pub fn planSync(arena: Allocator, input: SyncInput) Allocator.Error!Result`. It sanitizes the title with
    `limine_conf.sanitizeLine`.

- [ ] **Step 1: Write the failing tests**

```zig
// os_release.zig
test "PRETTY_NAME, then NAME" {
    try testing.expectEqualStrings("Foo Linux", (try title(arena, "NAME=Foo\nPRETTY_NAME=\"Foo Linux\"\n")).?);
    try testing.expectEqualStrings("Bar", (try title(arena, "NAME='Bar'\n")).?);
    try testing.expectEqualStrings("A \"B\" $C", (try title(arena, "PRETTY_NAME=\"A \\\"B\\\" \\$C\"\n")).?);
    try testing.expect((try title(arena, "ID=x\n")) == null);
}

// kernels.zig
test "one kernel" {
    try expectRendered(
        "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
            "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n",
        &.{k("6.18.67_1", true)},
    );
}

test "older kernels go into a directory, no initramfs means no module_path" {
    try expectRendered(
        "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
            "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n" ++
            "/Linux (older kernels)\n//6.18.66_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.66_1\n" ++
            "    cmdline: ${CMDLINE}\n",
        &.{ k("6.18.67_1", true), k("6.18.66_1", false) },
    );
}

// plan.zig
test "unchanged text plans nothing" {
    // conf_text already holds the block planSync renders: new_conf == null, efi_updates.len == 0
}
test "changed text" {
    // conf_text with "old" inside the block: new_conf == expected full text, current_conf == conf_text
}
test "no kernels is a problem, also when some were skipped" {
    // discovery.kernels empty, skipped one: result.problem == .no_kernels
}
test "conf problems pass through" {
    // conf_text without the macro: result.problem.conf == .missing_macro
}
test "only differing EFI binaries are planned" {
    // efi = BOOTX64.EFI differs, BOOTIA32.EFI same: efi_updates == [BOOTX64.EFI]
}
```

(`k(version, with_initramfs)` builds a `layout.Kernel` with names `vmlinuz-<v>` and `initramfs-<v>.img`.
`expectRendered` uses title `Linux` and macro `CMDLINE`. Write the plan tests' inputs and expected texts
literally, using the same `Linux` / `CMDLINE` values.)

- [ ] **Step 2: Run them**

Run: `zig build test`. Expected: FAIL to compile.

- [ ] **Step 3: Implement `title`, `renderEntries` and `planSync`**

- [ ] **Step 4: Run the tests**

Run: `zig build test`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/os_release.zig src/kernels.zig src/plan.zig src/main.zig
git commit -m "feat: plan the kernels block of a sync"
```

---

### Task 7: Reading the target

**Files:**
- Create: `src/esp.zig`, `src/state.zig`

**Interfaces:**
- Consumes: `config.Config` (Task 3), `layout.*` (Task 4), `os_release.title` (Task 6), `plan.SyncInput` and
  `plan.EfiBinary` (Task 6).
- Produces (`esp.zig`):
  - `pub const conf_search = [_][]const u8{ "EFI/limine/limine.conf", "EFI/BOOT/limine.conf", "limine/limine.conf", "limine.conf" };`
  - `pub fn findLimineConf(io: Io, esp: Dir, override: ?[]const u8) !?[]const u8` returns the path relative
    to the ESP, or `null`. With an override it returns the override if that file exists, else `null`.
  - `pub fn listFiles(io: Io, arena: Allocator, dir: Dir) ![]layout.EspFile` lists regular files only. The
    dir must be opened with `.iterate = true`.
  - `pub const Space = struct { free: u64, total: u64 };`
  - `pub fn space(dir: Dir) !Space` calls `fstatfs` on `dir.handle` via
    `std.os.linux.syscall2(.fstatfs, ...)` with a local `extern struct` matching x86_64 `struct statfs`
    (`f_type`, `f_bsize`, `f_blocks`, `f_bfree`, `f_bavail`, `f_files`, `f_ffree`, `f_fsid: [2]i32`,
    `f_namelen`, `f_frsize`, `f_flags`, `f_spare: [4]i64`, with every unlisted field `i64`). `free` is
    `f_bavail * f_bsize`, and `total` is `f_blocks * f_bsize`.
- Produces (`state.zig`):
  - `pub const Conf = struct { dir: Dir, name: []const u8, display: []const u8 };`
  - `pub const Target = struct { root: Dir, root_display: []const u8, esp: Dir, esp_display: []const u8, conf: ?Conf };`
  - `pub fn displayPath(arena: Allocator, root_display: []const u8, path: []const u8) Allocator.Error![]const u8`
    returns `root_display ++ path`.
  - `pub fn openTarget(io: Io, arena: Allocator, root: Dir, root_display: []const u8, config: Config) !?Target`
    returns `null` when the ESP directory is missing. It opens the ESP and the conf directory with
    `.iterate = true`.
  - `pub fn readLayoutInput(io: Io, arena: Allocator, target: Target) !layout.Input` lists the ESP files and
    `<root>/` + `layout.modules_dir`. A missing modules directory means no module dirs.
  - `pub fn readSyncInput(io: Io, arena: Allocator, target: Target, conf: Conf, config: Config) !plan.SyncInput`
    reads limine.conf (1 MiB limit), the layout input through `layout.discover`, and the title (config
    `title`, else `os_release.title` of `<root>/etc/os-release` or `<root>/usr/lib/os-release`, else
    `Linux`). For EFI binaries, it skips them entirely when `update_efi` is false. Otherwise, for each file in
    the conf directory whose name matches `boot*.efi` case-insensitively, it looks for a file in
    `<root>/usr/share/limine/` with a case-insensitively equal name, reads both (16 MiB limit) and sets
    `differs`. A missing package directory or file means no entry.

- [ ] **Step 1: Write the failing tests** (in `std.testing.tmpDir(.{ .iterate = true })` trees)

```zig
// esp.zig
test "limine.conf search order and override" {
    // create limine.conf and EFI/BOOT/limine.conf: findLimineConf == "EFI/BOOT/limine.conf"
    // add EFI/limine/limine.conf: == "EFI/limine/limine.conf"
    // override "limine.conf": == "limine.conf"; override "nope.conf": == null; empty ESP: == null
}
test "listFiles returns regular files with sizes" {
    // file "a" with 3 bytes, directory "vmlinuz-x": result == [{ "a", 3 }]
}
test "space reports free and total bytes" {
    // s.total > 0 and s.free <= s.total
}

// state.zig
test "displayPath" {
    try testing.expectEqualStrings("/boot", try displayPath(arena, "", "/boot"));
    try testing.expectEqualStrings("/mnt/boot", try displayPath(arena, "/mnt", "/boot"));
}
test "openTarget" {
    // no boot/: null; boot/ without a conf: conf == null, esp_display == "/boot";
    // boot/EFI/limine/limine.conf: conf.name == "limine.conf", conf.display == "/boot/EFI/limine/limine.conf"
}
test "readSyncInput" {
    // tree: boot/vmlinuz-6.18.67_1, boot/initramfs-6.18.67_1.img, usr/lib/modules/6.18.67_1/modules.builtin,
    // usr/lib/modules/6.18.25_1/build/, etc/os-release = PRETTY_NAME="Test Linux",
    // boot/EFI/limine/limine.conf, boot/EFI/limine/BOOTX64.EFI = "old", usr/share/limine/BOOTX64.EFI = "new"
    // expect: kernels == [6.18.67_1], skipped empty, title "Test Linux", macro_name "CMDLINE",
    // efi == [{ "BOOTX64.EFI", "new", differs = true }]
}
test "EFI names match case-insensitively" {
    // ESP bootx64.efi = "old", package BOOTX64.EFI = "new": efi == [{ "bootx64.efi", "new", true }]
}
test "update_efi = no reads no EFI binaries" {
    // same tree, config.update_efi = false: efi.len == 0
}
test "title falls back to usr/lib/os-release, then Linux, and config wins" {
    // only usr/lib/os-release NAME=Other: "Other"; neither file: "Linux"; config.title "Mine": "Mine"
}
```

- [ ] **Step 2: Run them**

Run: `zig build test`. Expected: FAIL to compile.

- [ ] **Step 3: Implement `esp.zig` (reading half) and `state.zig`**

- [ ] **Step 4: Run the tests**

Run: `zig build test`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/esp.zig src/state.zig src/main.zig
git commit -m "feat: read the ESP, modules and os-release of the target"
```

---

### Task 8: Executing a plan

**Files:**
- Modify: `src/esp.zig`
- Create: `src/execute.zig`

**Interfaces:**
- Consumes: `plan.Plan` (Task 6), `state.Target`, `state.Conf`, `state.displayPath` (Task 7).
- Produces:
  - `esp.syncDir(io: Io, dir: Dir) !void` calls `(std.Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }).sync(io)`.
  - `esp.writeAtomic(io: Io, dir: Dir, name: []const u8, bytes: []const u8) !void` calls
    `dir.createFileAtomic(io, name, .{ .replace = true })`, writes, calls `af.file.sync(io)`, then
    `af.replace(io)`, then `syncDir`. It always calls `af.deinit(io)`.
  - `execute.Failure = struct { path: []const u8, err: anyerror, conf_replaced: bool };`
  - `execute.execute(io: Io, arena: Allocator, target: state.Target, conf: state.Conf, p: plan.Plan, failure: *Failure) error{Failed}!void`

Order, which is spec invariant 3 applied to M1: each EFI update in `p.efi_updates` (written into
`conf.dir`), then, if `p.new_conf` is set, `<conf.name>.old` with `p.current_conf`, then `conf.name` with
`p.new_conf`. A failure fills `failure` with the display path of the file being written, and
`conf_replaced` is true only if limine.conf's rename already happened.

- [ ] **Step 1: Write the failing tests**

```zig
// esp.zig
test "writeAtomic replaces the content and leaves no temporary file" {
    // writeAtomic "x" = "a", then "b": content "b", the directory lists exactly ["x"]
}

// execute.zig
test "EFI first, then the backup, then the new limine.conf" {
    // conf dir holds limine.conf "old\n" and BOOTX64.EFI "efi-old"; plan: efi_updates [BOOTX64.EFI "efi-new"],
    // current_conf "old\n", new_conf "new\n": limine.conf "new\n", limine.conf.old "old\n", BOOTX64.EFI "efi-new",
    // and the directory holds exactly those three files
}
test "nothing to do touches nothing" {
    // new_conf null, no EFI updates: limine.conf.old does not exist
}
test "a failed EFI update leaves limine.conf unchanged" {
    // efi_updates [{ name = "missing/BOOTX64.EFI", ... }]: error.Failed,
    // failure.path == "/boot/EFI/limine/missing/BOOTX64.EFI", failure.conf_replaced == false, limine.conf "old\n"
}
```

- [ ] **Step 2: Run them**

Run: `zig build test`. Expected: FAIL to compile.

- [ ] **Step 3: Implement `syncDir`, `writeAtomic` and `execute`**

- [ ] **Step 4: Run the tests**

Run: `zig build test`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/esp.zig src/execute.zig src/main.zig
git commit -m "feat: execute a sync plan with atomic writes"
```

---

### Task 9: Lock and log

**Files:**
- Create: `src/lock.zig`, `src/log.zig`

**Interfaces:**
- Produces:
  - `lock.path = "run/limen.lock"` (relative to the root)
  - `lock.acquire(io: Io, root: Dir, timeout: Io.Duration) !Io.File` creates or opens the file without
    truncating it, calls `tryLock(io, .exclusive)` every 100 ms until it succeeds, and fails with
    `error.LockTimeout` after `timeout`. Closing the returned file releases the lock.
  - `log.path = "var/log/limen.log"` (relative to the root)
  - `log.formatLine(w: *std.Io.Writer, unix_seconds: i64, command: []const u8, outcome: []const u8) std.Io.Writer.Error!void`
    writes `<YYYY-MM-DDTHH:MM:SSZ> <command>: <outcome>\n` in UTC (use `std.time.epoch`). Newlines in
    `outcome` become spaces.
  - `log.append(io: Io, root: Dir, line: []const u8) !void` opens without truncating and writes at the
    current length.

- [ ] **Step 1: Write the failing tests**

```zig
// lock.zig
test "a second acquire times out while the first holds the lock" {
    // root with run/: f1 = acquire(io, root, .fromSeconds(1));
    // acquire(io, root, .fromMilliseconds(300)) == error.LockTimeout; after f1.close, acquire succeeds
}
test "acquire without run/ fails at once" {
    // root without run/: acquire(...) == error.FileNotFound
}

// log.zig
test "formatLine" {
    try expectLine("2026-12-08T02:37:05Z sync: limine.conf unchanged\n", 1796697425, "sync", "limine.conf unchanged");
    try expectLine("1970-01-01T00:00:00Z kernel-hook: a b\n", 0, "kernel-hook", "a\nb");
}
test "append adds lines at the end" {
    // root with var/log/: append "one\n", then "two\n": file content "one\ntwo\n"
}
test "append without var/log fails" {
    // root without var/log/: append(...) == error.FileNotFound
}
```

- [ ] **Step 2: Run them**

Run: `zig build test`. Expected: FAIL to compile.

- [ ] **Step 3: Implement `lock.zig` and `log.zig`**

- [ ] **Step 4: Run the tests**

Run: `zig build test`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add src/lock.zig src/log.zig src/main.zig
git commit -m "feat: lock against concurrent runs and log every run"
```

---

### Task 10: The sync and kernel-hook commands

**Files:**
- Create: `src/commands.zig`, `src/sync_cases_test.zig`, `testdata/sync/*.case`
- Modify: `build.zig` (option `testdata_dir`), `src/main.zig`

**Interfaces:**
- Consumes: everything from Tasks 3 to 9.
- Produces:
  - `pub const Exit = enum(u8) { ok = 0, failure = 1, usage = 2 };`
  - `pub const Mode = enum { interactive, hook };`
  - `pub const Context = struct { io: Io, arena: Allocator, root: Dir, root_display: []const u8, config: Config, dry_run: bool, verbose: bool, out: *std.Io.Writer, err: *std.Io.Writer, lock_timeout: Io.Duration = .fromSeconds(60) };`
  - `pub fn sync(ctx: *const Context, mode: Mode) Exit`

`sync` flow, with the exact text of each message (stdout unless marked stderr):

1. `openTarget`. If the result is `null`: in hook mode exit `ok` silently, otherwise print to stderr
   `limen: the ESP {esp} does not exist` and exit `failure`. If `conf` is `null`: in hook mode exit `ok`
   silently, otherwise print to stderr
   `limen: no limine.conf found in {esp} (looked for EFI/limine/limine.conf, EFI/BOOT/limine.conf, limine/limine.conf, limine.conf)`
   and exit `failure`. With a `limine_conf` override, the parenthesis names only that path.
2. Unless `dry_run`, call `lock.acquire`. On `LockTimeout`, print to stderr
   `limen: another limen run holds {root_display}/run/limen.lock, nothing was changed` and exit `failure`.
   Any other lock error prints `limen: could not lock {root_display}/run/limen.lock: {reason}, nothing was changed`.
3. `readSyncInput`. On failure, print to stderr
   `limen: reading the system state failed: {reason}, nothing was changed`.
4. `planSync`. On a problem, print to stderr `limen: {describe}, nothing was changed`, or for `no_kernels`
   `limen: no kernels with modules in {esp}, nothing was changed`. Exit `failure` in both modes.
5. Warnings (stderr): `limen: warning: skipped {esp}/{vmlinuz}: no modules for {version}` for each skipped
   kernel, and `limen: warning: kernel {version} has no initramfs, its entry boots without one`.
6. With `verbose`: `limen: using {conf}`, then per kernel `limen: kernel {version}: {vmlinuz}, {initramfs}`
   (or `no initramfs`).
7. With `dry_run`: `limen: would update {conf dir display}/{name} from the limine package` per EFI update,
   then the kernel line (below), then either `limen: {conf} would change to:` followed by the full new
   text, or `limen: {conf} unchanged`. Exit `ok`, no log.
8. Otherwise `execute`. On failure, print to stderr `limen: could not write {path}: {reason}, {conf} is
   unchanged`, or, when `conf_replaced` is true, `limen: could not sync {conf} after replacing it: {reason}`.
9. On success: `limen: updated {path} from the limine package` per EFI update; the kernel line
   `limen: kernel {v} is the default, no older kernels` or
   `limen: kernel {v} is the default, older: {v2}, {v3}`; and
   `limen: {conf} updated, previous version in {conf.name}.old` or `limen: {conf} unchanged`.
10. Every run that got past step 2 appends one log line with command `sync` or `kernel-hook`. The outcome is
    `default {v}, {n} older, {e} EFI updated, limine.conf updated|unchanged` on success, and
    `error: {message without the "limen: " prefix}` on failure. If the append fails, print to stderr
    `limen: warning: could not write {root_display}/var/log/limen.log: {reason}` and keep the exit code.

Golden case file format (`testdata/sync/<name>.case`): sections start with a line `--- <section>`, and a
section's content is the exact bytes up to the next section line.
- `tree`, required: one entry per line. `path/` creates a directory. `path <<< text` creates a file holding
  `text\n`. Any other `path` creates an empty file. Parent directories are created as needed.
- `config`, optional: the `limen.conf` text to parse instead of the defaults.
- `limine.conf`, required: written to `boot/EFI/limine/limine.conf`.
- `expected` (success) or `error` (failure), exactly one of the two.
- `stdout` and `stderr`, optional. An absent `stderr` means stderr must be empty.

Harness (`src/sync_cases_test.zig`, a single test that iterates the `*.case` files in
`build_options.testdata_dir ++ "/sync"` and names the failing case): for each case, build the tree in a tmp
dir, then run `commands.sync` in interactive mode with `root_display = ""` and Allocating writers.
- On success cases, the exit is `ok` and limine.conf equals `expected`. If it changed,
  `limine.conf.old` equals the input. `stdout` and `stderr` match when given. A second run exits `ok`,
  leaves limine.conf byte-identical and prints a last stdout line ending in `unchanged` (invariant 8). When
  the tree has `var/log/`, the log has exactly two lines.
- On error cases, the exit is `failure`, stderr equals `error`, limine.conf equals the input and
  `limine.conf.old` does not exist.

Cases to create (trees use `run/` and `var/log/` unless the case says otherwise):

| Case | Tree and input | Pins |
|---|---|---|
| `migrated-target` | see below | M1 acceptance: same entries as `60-limine` |
| `several-kernels` | kernels `6.18.9_1`, `6.18.10_1`, `6.12.60_1`, all with initramfs and modules | default `6.18.10_1`, older `6.18.9_1`, `6.12.60_1`; stdout kernel line with `older:` |
| `kernel-without-initramfs` | `6.18.67_1` with, `6.18.66_1` without initramfs | no `module_path` for 6.18.66_1, the stderr warning |
| `skipped-and-strays` | `vmlinuz-6.18.67_1.bak`, `vmlinuz-6.18.25_1` with `usr/lib/modules/6.18.25_1/build/` only, one good kernel | two skip warnings on stderr, one entry |
| `snapshots-block-kept` | a snapshots block holding a hand-written entry | that block byte-identical in `expected` |
| `lookalikes-outside` | indented marker, `# BEGIN limen kernels!`, a `/Linux` entry and `${CMDLINE}` uses outside the blocks | all copied byte for byte |
| `custom-title-and-macro` | `config`: `title = My Linux`, `cmdline_macro = VOID_CMDLINE` | `/My Linux`, `cmdline: ${VOID_CMDLINE}` |
| `error-missing-end` | no `# END limen kernels` | `limen: the '# END limen kernels' line is missing from /boot/EFI/limine/limine.conf, nothing was changed` |
| `error-old-markers` | the pre-migration file from spec section 3 (`60-limine` markers) | the `old_markers` sentence |
| `error-duplicate-marker`, `error-end-before-begin`, `error-blocks-overlap`, `error-missing-macro`, `error-duplicate-macro` | one problem each | the Task 5 sentence + `, nothing was changed` |
| `error-no-kernels` | only `vmlinuz-6.18.25_1` without modules | skip warning, then `limen: no kernels with modules in /boot, nothing was changed` |

`migrated-target.case`, in full:

```
--- tree
boot/vmlinuz-6.18.67_1
boot/initramfs-6.18.67_1.img
boot/config-6.18.67_1
usr/lib/modules/6.18.67_1/modules.builtin
usr/lib/modules/6.18.25_1/build/
usr/lib/modules/6.18.26_1/kernel/
etc/os-release <<< PRETTY_NAME="Void Linux"
run/
var/log/
--- limine.conf
timeout: 3

${CMDLINE}=root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@ rw loglevel=4

# BEGIN limen kernels
# written by /etc/kernel.d/post-install/60-limine, edits are overwritten
/Void Linux
    comment: kernel 6.18.67_1
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: ${CMDLINE}
# END limen kernels

/Windows
    protocol: efi
    path: uuid(d0727da1-f3df-460e-9088-1b7c5703aa49):/EFI/Microsoft/Boot/bootmgfw.efi
--- expected
(the same text with the header line replaced by "# written by limen, edits are overwritten")
--- stdout
limen: kernel 6.18.67_1 is the default, no older kernels
limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old
```

- [ ] **Step 1: Write the failing tests**

The harness and the case files above. In `commands.zig`:

```zig
test "kernel-hook exits 0 silently without an ESP or limine.conf" {
    // empty root: sync(.hook) == .ok, out and err empty; sync(.interactive) == .failure,
    // err == "limen: the ESP /boot does not exist\n"
    // root with boot/ only: sync(.hook) == .ok silently; sync(.interactive) == .failure, err ==
    // "limen: no limine.conf found in /boot (looked for EFI/limine/limine.conf, EFI/BOOT/limine.conf, limine/limine.conf, limine.conf)\n"
}
test "dry-run changes nothing and prints the new limine.conf" {
    // migrated-target tree without run/ and var/log/: .ok, out ==
    // "limen: kernel 6.18.67_1 is the default, no older kernels\nlimen: /boot/EFI/limine/limine.conf would change to:\n" ++ expected,
    // limine.conf unchanged, no limine.conf.old
}
test "a missing log directory is only a warning" {
    // migrated-target tree with run/ but without var/log/: .ok, err ==
    // "limen: warning: could not write /var/log/limen.log: no such file or directory\n"
}
test "a held lock fails the run" {
    // hold lock.acquire, ctx.lock_timeout = .fromMilliseconds(200): .failure,
    // err == "limen: another limen run holds /run/limen.lock, nothing was changed\n"
}
test "a root without run/ fails clearly" {
    // migrated-target tree without run/: .failure,
    // err == "limen: could not lock /run/limen.lock: no such file or directory, nothing was changed\n"
}
```

- [ ] **Step 2: Run them**

Run: `zig build test`. Expected: FAIL to compile.

- [ ] **Step 3: Implement `commands.sync` and add `testdata_dir` to `build.zig`**

- [ ] **Step 4: Run the tests**

Run: `zig build test --summary all`. Expected: PASS, with every case file exercised.

- [ ] **Step 5: Wire `main` for `sync` and `kernel-hook`**

Without `--dry-run`, when `std.os.linux.geteuid() != 0`, print to stderr
`limen: {command} changes the ESP and needs root (use --dry-run to only look), nothing was changed` and exit
1. Otherwise build the `Context` from the resolved root, the root display and the config, with stdout and
stderr `File.Writer`s. Call `commands.sync` with `.interactive` for `sync` and `.hook` for `kernel-hook`,
flush, and exit with the code.

Check: `zig build && ./zig-out/bin/limen sync --dry-run` on this machine prints the old-markers error (the
real limine.conf isn't migrated yet) and exits 1, and `./zig-out/bin/limen sync` as a normal user prints the
needs-root message.

- [ ] **Step 6: Commit**

```bash
git add src/commands.zig src/sync_cases_test.zig testdata/ build.zig src/main.zig
git commit -m "feat: add the sync and kernel-hook commands"
```

---

### Task 11: The list command

**Files:**
- Create: `src/reserve.zig`, `src/list.zig`
- Modify: `src/commands.zig`, `src/main.zig`

**Interfaces:**
- Consumes: `config.Reserve`, `layout.Discovery`, `esp.Space`, `state.openTarget`, `state.readLayoutInput`,
  `commands.Context`.
- Produces:
  - `reserve.bytes(r: config.Reserve, d: layout.Discovery) u64`. For `.auto` it returns 2 × (the largest
    vmlinuz + the largest initramfs) over `kernels` and `skipped`. For `.mib` it returns the value × 1 MiB.
  - `list.Input = struct { booted_kernel: ?[]const u8, esp_display: []const u8, space: ?esp.Space, reserve_bytes: u64, conf_display: ?[]const u8, discovery: layout.Discovery };`
  - `list.render(w: *std.Io.Writer, input: list.Input) std.Io.Writer.Error!void`
  - `list.formatSize(w: *std.Io.Writer, bytes: u64) std.Io.Writer.Error!void` prints GiB with two decimals
    (rounded) from 1 GiB up, and whole MiB (rounded) below that.
  - `commands.list(ctx: *const Context) Exit` takes no lock and needs no root. It reads the running kernel
    from `/proc/sys/kernel/osrelease` (trimmed, `null` on failure) and the space with `esp.space`. A missing
    ESP prints `limen: the ESP {esp} does not exist` and exits `failure`.

Output: kernel versions are left-aligned and padded to the longest one, then three spaces before the note.
The newest kernel's note is `default`, skipped kernels say `skipped (no modules)`, and the others have no
note and no trailing spaces.

- [ ] **Step 1: Write the failing tests**

```zig
// reserve.zig
test "auto reserve is twice the largest vmlinuz plus the largest initramfs" {
    // kernels: vmlinuz 15 MiB + initramfs 116 MiB; skipped: vmlinuz 16 MiB, no initramfs
    try testing.expectEqual(@as(u64, 264 * mib), bytes(.auto, d));
    try testing.expectEqual(@as(u64, 300 * mib), bytes(.{ .mib = 300 }, d));
}

// list.zig
test "formatSize" {
    try expectSize("3.62 GiB", 3886945403);
    try expectSize("4.00 GiB", 4 << 30);
    try expectSize("262 MiB", 262 << 20);
    try expectSize("0 MiB", 0);
}
test "render" {
    try expectList(
        "booted   kernel 6.18.67_1\n" ++
            "esp      /boot: 3.62 GiB free of 4.00 GiB, reserve 262 MiB\n" ++
            "config   /boot/EFI/limine/limine.conf\n" ++
            "\n" ++
            "kernels\n" ++
            "  6.18.67_1   default\n" ++
            "  6.18.66_1\n" ++
            "  6.18.25_1   skipped (no modules)\n",
        full_input,
    );
}
test "render without a conf, a booted kernel or free space" {
    // lines become "booted   unknown", "esp      /boot: free space unknown, reserve 262 MiB",
    // "config   none found in /boot"
}

// commands.zig
test "list on a tree" {
    // migrated-target tree: .ok, out contains "kernels\n  6.18.67_1   default\n", no lock file created
}
```

- [ ] **Step 2: Run them**

Run: `zig build test`. Expected: FAIL to compile.

- [ ] **Step 3: Implement `reserve.bytes`, `list.render`, `list.formatSize` and `commands.list`; wire `main`**

- [ ] **Step 4: Run the tests, then the binary**

Run: `zig build test`. Expected: PASS.
Run: `zig build && ./zig-out/bin/limen list`. Expected: the running kernel, `/boot` with real free space,
`/boot/EFI/limine/limine.conf`, and `6.18.67_1   default`.

- [ ] **Step 5: Commit**

```bash
git add src/reserve.zig src/list.zig src/commands.zig src/main.zig
git commit -m "feat: add the list command"
```

---

### Task 12: Kernel hook script, README and acceptance

**Files:**
- Create: `dist/void/kernel.d/post-install/60-limen`, `dist/void/kernel.d/post-remove/60-limen` (symlink)
- Modify: `README.md`

- [ ] **Step 1: Write the hook script**

`dist/void/kernel.d/post-install/60-limen`, mode 755, exactly (spec section 9.1):

```sh
#!/bin/sh
# Keeps limine.conf in sync with the installed kernels.
[ -x /usr/local/bin/limen ] || exit 0
exec /usr/local/bin/limen --root "${ROOTDIR:-/}" kernel-hook "$@"
```

Then `ln -s ../post-install/60-limen dist/void/kernel.d/post-remove/60-limen`.

- [ ] **Step 2: Verify it**

Run: `sh -n dist/void/kernel.d/post-install/60-limen && git add dist/void && git ls-files -s dist/void`
Expected: mode `100755` for the script and `120000` for the symlink.

- [ ] **Step 3: Write the README**

Cover what limen does; building (`zig build -Doptimize=ReleaseSafe`) and installing
(`doas install -m 755 zig-out/bin/limen /usr/local/bin/limen`, so the cache isn't owned by root); the
`dist/` files and where each goes (spec section 9.4, M1 files only: `dist/void/kernel.d/` and
`dist/limen.conf`); the commands from `limen --help`; the migration from `60-limine` (spec section 9.4 steps
1 to 5, including the rename of every `VOID_CMDLINE` occurrence); and the license line.

- [ ] **Step 4: Final checks**

Run: `zig build test --summary all`. Expected: all tests pass.
Run: `grep -rn "Void\|VOID\|xbps" src/`. Expected: no output.
Run: `zig build -Doptimize=ReleaseSafe && file zig-out/bin/limen`. Expected: `statically linked`.

- [ ] **Step 5: Commit**

```bash
git add dist/void README.md
git commit -m "feat: ship the xbps kernel hook and document installation"
```

- [ ] **Step 6: Hand over to the VM harness**

M1's acceptance (spec section 14) runs in the QEMU test VM, which gets its own plan once this one is done
(spec section 13). This plan ends here, with every test passing and the branch ready for review. Don't
touch the real machine. Its migration (README, spec section 9.4) happens only after the VM acceptance
passes.
