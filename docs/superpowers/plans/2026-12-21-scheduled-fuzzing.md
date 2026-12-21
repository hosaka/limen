# Weekly Fuzzing in CI and Two More Fuzz Tests Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fuzz the running command line that `limen init` reads and the kernel version order, fix the carriage return
the first one finds, and fuzz main once a week in CI with `just fuzz run 500K`.

**Architecture:** The fuzz test of `src/init.zig` also draws a `/proc/cmdline` text, checks `kernelCmdline` against an
expected value the generator builds, and hands the result to `prepare`. `src/version.zig` gets its first fuzz test. A
new workflow, `.forgejo/workflows/fuzz.yml`, runs the same recipe as local fuzzing on a weekly schedule.

**Tech Stack:** Zig 0.17 and its built-in fuzzer (`std.testing.fuzz`, `std.testing.Smith`), just, mise, Forgejo
Actions in the Void container of `ci.yml`.

**Spec:** `docs/superpowers/specs/2026-12-21-scheduled-fuzzing-design.md`

## Global Constraints

- Zig 0.17: `zig` locally, `zig0.17` in CI. `zig fmt` clean. `just lint` passes before each commit (the git hook runs it
  too). Never `--no-verify`.
- Fuzz tests follow "Writing a fuzz test" in `test/fuzz/README.md`: named `fuzz: <behaviour>`, last in the file, one per
  file, corpus from `fuzz_support.corpus(arena, @src())`, an arena over `std.testing.allocator` per input.
- CI runs exactly the local recipe, `just fuzz run 500K`. No CI-only script, wrapper, flag or time limit.
- Comments are minimal, say why, in the present tense. Docs use few semicolons (AGENTS.md).
- Conventional Commits, each message ending with a blank line and
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Commits are signed by default. Only when a signed commit
  fails, commit unsigned and say so.
- Never push. Never run limen itself on this machine, only the tests.
- One release note, in Task 1, kind `Fixed`, body exactly (it has no `'`, so it fits in single quotes):

  ```text
  `limen init` no longer copies a carriage return from the command line of the running kernel into `limine.conf`.
  ```
- Exact values for `fuzz.yml`:
  - `name: Fuzz`, triggers `schedule` with cron `'0 18 * * 0'` (Sundays 18:00 UTC) and `workflow_dispatch`.
  - `concurrency: group: fuzz`, `cancel-in-progress: false`.
  - `runs-on: linux-amd64`, `timeout-minutes: 45`.
  - The container block (image line with its digest, `options`, the `FORGEJO_URL`, `XBPS_MIRROR_URL` and
    `ZIG: zig0.17` env lines) exactly as the `unit` job of `ci.yml` has it. No `VM_IMAGE_OWNER`.
  - The fuzz command: `mise exec -- just fuzz run 500K`, with no `FUZZ_OUT`, so crashes land in `out/fuzz/crashes/`.
  - Artifact on `if: failure()`: `https://code.forgejo.org/actions/upload-artifact@ff15f0306b3f739f7b6fd43fb5d26cd321bd4de5 # v3`,
    `name: fuzz-crashes`, paths `out/fuzz/crashes/` and `out/fuzz/runs/`.

## Review Focus

1. A boot entry written with CRLF by another loader gives a `/proc/cmdline` ending in `\r\n`. `init` must give the same
   value as for `\n`. Task 1, Step 4: `"root=x rw\r\n"` gives `"root=x rw"`.
2. A command line word that starts with `-`, or holds `${` or `#`, must still be accepted by `--cmdline` and leave a
   `limine.conf` that `prepare` reads back as ready. Task 1, Step 1: these words are among the fragments.
3. A kernel version that is empty, or that differs from another only in leading zeros (`6.018` and `6.18`), must still
   sort the same way every time. Task 2, Step 1: zero pieces are a possible draw, and `0`, `00`, `018` are fragments.
4. Non-ASCII bytes in a version, for instance UTF-8 in a package name. Task 2, Step 1: random pieces.
5. A crash in CI must land where the artifact step looks. Task 3, Step 2: the job sets no `FUZZ_OUT`, and the local
   container run shows `out/fuzz/` in the checkout.

---

### Task 1: Fuzz the running command line and stop it at a carriage return

**Files:**
- Modify: `src/init.zig` (`kernelCmdline` at line 123, the fuzz test and `fuzzPrepare` from line 285)
- Create: `test/fuzz/corpus/init/carriage-return-in-the-running-command-line` (the input the fuzzer finds)
- Create: a changie fragment in `.changes/unreleased/`

**Interfaces:**
- Consumes: `cli.parse(arena, args) Allocator.Error!cli.Parsed` (`src/cli.zig:110`). Its `.run.options.cmdline` holds
  the `--cmdline` value. `init.zig` imports `cli.zig` for the test.
- Produces: `kernelCmdline(arena, proc_text_raw) Allocator.Error!?[]const u8`, unchanged signature, now stopping at the
  first `\r` or `\n`.

- [ ] **Step 1: Extend the fuzz test**

Rename the test to
`test "fuzz: the running command line becomes one line without loader parameters, and init adds its lines with blank lines around them and keeps the rest"`.

In `fuzzPrepare`, replace the draw from the three fixed `cmdlines` with a drawn `/proc/cmdline` text. Half the time it
is raw bytes (up to 256, `smith.slice`). Otherwise it is built from words:

- up to 8 words, each one of these fragments or a random word of 1 to 16 bytes in which `' '`, `'\t'`, `'"'`, `'\r'`
  and `'\n'` are replaced by `'x'`:
  `BOOT_IMAGE=/vmlinuz-linux`, `initrd=\initramfs-linux.img`, `BOOT_IMAGE`, `initrd`, `root=UUID=x`, `rw`, `quiet`,
  `foo="a  b"`, `"BOOT_IMAGE=x"`, `rootflags=subvol=@`, `-x`, `${CMDLINE}`, `#`
- between two words, one of `" "`, `"  "`, `"\t"`, `" \t"`, `"\r"`, `"\n"`, `"\r\n"`
- at the end, one of `"\n"`, `"\r\n"`, `""`, `" \n"`

While building it, the generator keeps `expected`: the words placed before the first separator or ending that holds a
`\r` or `\n`, without those that start with `BOOT_IMAGE=` or `initrd=`, joined by single spaces.

Rules, then:

```zig
const cmdline = try kernelCmdline(arena, proc_text);
if (built) {
    if (expected.len == 0) try testing.expectEqual(null, cmdline) else try testing.expectEqualStrings(expected, cmdline.?);
}
if (cmdline) |value| {
    const option = try std.mem.concat(arena, u8, &.{ "--cmdline=", value });
    const parsed = try cli.parse(arena, &.{ "init", option });
    try testing.expect(parsed == .run);
    try testing.expectEqualStrings(value, parsed.run.options.cmdline.?);
}
```

`cmdline` (optional) then goes to both `prepare` calls in place of the fixed value, and the expected macro line uses
`cmdline.?` where `change.added_macro` is set. The draws come where the old `cmdlines` draw was, right after the text.

- [ ] **Step 2: Run the saved inputs**

Run: `zig build test --summary all`
Expected: PASS. The saved `addition-at-the-end-after-blank-lines` is now a different case, which the README allows.

- [ ] **Step 3: Fuzz and keep the crash**

Run: `just fuzz run 100K` (about 5 minutes, give the command a 10 minute timeout)
Expected: exit 1, the init fuzz test crashes on a `\r` that `kernelCmdline` keeps, and `run.sh` prints the command that
keeps the input. If it fails on anything else, stop and report it: that is a finding outside this plan.

Keep it: `cp out/fuzz/crashes/init/<time> test/fuzz/corpus/init/carriage-return-in-the-running-command-line`.
Then `zig build test` fails on it.

Commit the fuzz test without the input:

```bash
git add src/init.zig
git commit -m "test: fuzz the running command line that init reads"
```

- [ ] **Step 4: Write the failing unit test**

```zig
test "kernelCmdline stops at the first carriage return" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("root=x rw", (try kernelCmdline(arena, "root=x rw\r\n")).?);
    try testing.expectEqualStrings("root=x", (try kernelCmdline(arena, "root=x\rquiet\n")).?);
    try testing.expectEqual(null, try kernelCmdline(arena, "BOOT_IMAGE=/x\r\n"));
}
```

Place it after `test "kernelCmdline stops at the first newline"`.
Run: `zig build test --summary all`
Expected: FAIL in this test and on the saved input.

- [ ] **Step 5: Fix `kernelCmdline`**

Cut `proc_text_raw` at the first `\r` or `\n` (`std.mem.findAny(u8, proc_text_raw, "\r\n")`), where it cuts at `\n`
today.

- [ ] **Step 6: Run the tests and fuzz again**

Run: `zig build test --summary all`
Expected: PASS.
Run: `just fuzz run 100K`
Expected: exit 0, `no crashes`.

- [ ] **Step 7: Release note and commit**

Run: `mise exec -- changie new --kind Fixed --body '<the body from Global Constraints>'`

```bash
git add src/init.zig test/fuzz/corpus/init/carriage-return-in-the-running-command-line .changes/unreleased/
git commit -m "fix: stop the running command line at a carriage return"
```

---

### Task 2: Fuzz the version order

**Files:**
- Modify: `src/version.zig` (new fuzz test at the end, `fuzz_support` import)
- Modify: `docs/SPEC.md:2530` (the kernel entries bullet of the testing section)

**Interfaces:**
- Consumes: `order(a: []const u8, b: []const u8) std.math.Order`, unchanged.
- Produces: nothing other tasks use.

- [ ] **Step 1: Write the fuzz test**

`test "fuzz: the version order is a total order"`, calling `fuzzOrder`. It draws three versions with a helper
`drawVersion(smith: *testing.Smith, buf: []u8) []const u8`: zero to 6 pieces, each one of the fragments `0`, `00`, `01`,
`1`, `9`, `10`, `018`, `18`, `6`, `67`, `.`, `-`, `_`, `rc`, `arch`, `lts`, `zen`, `a`, `~`, or 1 to 4 random bytes,
stopping when the next piece no longer fits in `buf` (32 bytes). For every pair `(x, y)` of the three:

```zig
try testing.expectEqual(order(x, y), order(y, x).invert());
try testing.expectEqual(std.mem.eql(u8, x, y), order(x, y) == .eq);
```

and, for every ordered triple `(x, y, z)` of them:

```zig
if (order(x, y) != .gt and order(y, z) != .gt) try testing.expect(order(x, z) != .gt);
```

- [ ] **Step 2: Run it**

Run: `zig build test --summary all`
Expected: PASS.

- [ ] **Step 3: Plant a bug and see the fuzzer find it**

Replace the last line of `order`, `return std.mem.order(u8, a, b);`, with `return .eq;`.
Run: `just fuzz run 100K`
Expected: exit 1, the version fuzz test crashes (for instance on `1` and `01`).
Revert `order`, delete the kept input under `out/fuzz/crashes/version/`, and keep nothing in the corpus.
Run: `zig build test --summary all`
Expected: PASS.

- [ ] **Step 4: SPEC**

In the kernel entries bullet of the testing section, the fuzz tests become "the block rewrite, `init`, the menu of
`list --all`, the kernel layout, the version order, os-release, the config file and the arguments".

- [ ] **Step 5: Commit**

```bash
git add src/version.zig docs/SPEC.md
git commit -m "test: fuzz the version order"
```

---

### Task 3: Fuzz main every week in CI

**Files:**
- Create: `.forgejo/workflows/fuzz.yml`
- Modify: `test/fuzz/README.md` (the "What it is" paragraph and step 1 of "When a fuzz test crashes")
- Modify: `docs/SPEC.md:2470-2471`
- Modify: `.forgejo/README.md` (the workflow table)

**Interfaces:**
- Consumes: `just fuzz run <limit>` (`test/fuzz/fuzz.just`), unchanged.
- Produces: nothing other tasks use.

- [ ] **Step 1: Write `fuzz.yml`**

The values from Global Constraints. Steps:
1. "Prepare container" and "Checkout repository", copied from the `unit` job of `ci.yml`.
2. "Install packages", copied from the `unit` job with its vast-packages lines, installing only
   `bash zig0.17 mise util-linux ncurses` (util-linux has `flock` for `run.sh`, ncurses has `tput` for `log.sh`).
3. "Fuzz", with `MISE_GITHUB_TOKEN: ${{ secrets.MISE_GITHUB_TOKEN }}` in its env. It unsets `GITHUB_TOKEN` and
   `GITHUB_API_TOKEN` with the comment the `unit` job has, runs `mise trust` and `mise install just`, then the fuzz
   command. Only `just` may get installed. If `mise exec` would install the other tools of `mise.toml`, keep it from
   doing so (`MISE_EXEC_AUTO_INSTALL=false` or naming the tool), and check it in Step 2.
4. "Upload crashes", the artifact step.

Run: `just lint`
Expected: PASS, arbitre included.

- [ ] **Step 2: Run the job's steps in its container**

Export the committed tree and run the job's steps in the same image, with a small limit. HEAD has everything the job
runs, and the run blocks are pasted from the new `fuzz.yml`:

```bash
git archive --format=tar HEAD > /tmp/claude-1000/s/793926084535/scratchpad/limen.tar
podman run --rm --platform linux/amd64 -e ZIG=zig0.17 \
  -v /tmp/claude-1000/s/793926084535/scratchpad/limen.tar:/limen.tar:ro \
  ghcr.io/void-linux/void-glibc-full@sha256:7e81d4d41eb8c5e98faf52cc600f4ccebb51681562898809d8ced34ec572fd5d \
  bash -c 'set -euo pipefail; mkdir /work && cd /work && tar -xf /limen.tar && <the run blocks of steps 1 to 3>'
```

In place of the checkout step's `git clone`, the tar is the checkout. Replace `500K` with `1K` for this run only.
Expected: exit 0, `no crashes`, `out/fuzz/runs/` in `/work`, and `ls ~/.local/share/mise/installs` shows `just` alone.

- [ ] **Step 3: Docs**

- `test/fuzz/README.md`, "What it is": "and CI never fuzzes" goes. In its place: CI fuzzes main once a week with
  `just fuzz run 500K` (`.forgejo/workflows/fuzz.yml`), and a run that crashes uploads the input as the artifact
  `fuzz-crashes`. "When a fuzz test crashes", step 1: an input from CI comes from that artifact, under `crashes/`.
- `docs/SPEC.md:2470-2471`: "`just fuzz run [limit]` fuzzes locally, and CI never fuzzes" becomes
  "`just fuzz run [limit]` fuzzes, locally and in a weekly CI run".
- `.forgejo/README.md`, the table gets a row after `aur.yml`:

  ```markdown
  | `fuzz.yml` | weekly, Sundays 18:00 UTC, and manual dispatch | fuzzes main with `just fuzz run 500K`, and uploads the input of a crash |
  ```

Run: `just lint`
Expected: PASS.

- [ ] **Step 4: Commit**

```bash
git add .forgejo/workflows/fuzz.yml test/fuzz/README.md docs/SPEC.md .forgejo/README.md
git commit -m "ci: fuzz main every week"
```

- [ ] **Step 5: Hand-off note for the user**

After the push, which the user does: dispatch `fuzz.yml` once on a branch with a planted bug and check that the run
fails with the input in `fuzz-crashes`. Then dispatch it on main, and set the run count in `fuzz.yml` from the
duration of its fuzz step, aiming at about 25 minutes. Put this in the final report, do not do it.
