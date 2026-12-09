# limen's Icon Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Show limen's icon at the top of the README, and as shimmering pixel art on stderr when a person runs `limen --version` in a terminal.

**Architecture:**
- Task 1: the README and asset cleanup.
- Task 2: a pure `src/icon.zig` that renders frames to a writer, and the `--version` branch of `main.zig`, which decides whether to play it.
- Task 3: a VM scenario that checks the terminal behaviour under a pty.

**Tech Stack:** Zig 0.17.1 (`ZIG=zig0.17`), QEMU VM scenarios in `test/vm/void/scenarios/`.

**Spec:** `docs/superpowers/specs/2026-12-09-version-icon-design.md`

## Global Constraints

- **Assets:**
  - kept: `assets/limen-icon.svg`, `assets/limen-icon-16.svg`, `assets/limen-logo.svg`;
  - removed: `assets/limen-icon-32.svg`, `assets/limen-logo-16.svg`, `assets/limen-logo-32.svg`, `assets/limen-icon-256.png`, `assets/limen-logo-256.png`.
- **Palette:** `#` `#000000`, `.` `#aaaaaa`, `a` `#4d7c0f`, `b` `#84cc16`, `c` `#bef264`. Shimmer target `#f7fee7`.
- **Show the icon only when all hold:**
  - stdout and stderr are both terminals;
  - `NO_COLOR` is unset or empty;
  - `TERM` is set and not `dumb`;
  - stderr's terminal is at least 16×9; a size that cannot be read counts as too small (added after the final review).
- **Without the icon:** the output is exactly `limen <version>\n` on stdout and nothing on stderr.
- **Color depth:** 24-bit when `COLORTERM` is `truecolor` or `24bit`; otherwise xterm-256. Map each channel `v` to `0` if `v < 48`, `1` if `v < 115`, else `(v - 35) / 40`; the index is `16 + 36*r + 6*g + b`.
- **Shimmer:**
  - green pixels only (`a`, `b`, `c`), with `d = |x + y - band|`;
  - when `d < 2.5`, `t = max(0, 0.85 - 0.35*d)`, and each channel becomes `round(base + (shine - base) * t)`;
  - bands start at 6 and step by 1.5 while below 22.5 (11 frames), 40 ms apart (changed from -3/35/26 after the final review);
  - no sparkles.
- **Output order:** the still icon, the 11 frames each preceded by `\x1b[8A`, then `\x1b[8A` and the still icon again, then `\n` (an empty line), all on stderr; then `limen <version>` on stdout.
- **Conventions:**
  - no distribution names in `src/`; Conventional Commits; minimal comments (AGENTS.md); `just lint` clean; never `--no-verify`;
  - one release note (Task 2): `changie new --kind Added --body "limen --version shows limen's icon, with a shimmer, when run in a terminal"`.
- **Git:** commit unsigned with `git -c commit.gpgsign=false commit`. Never `git stash`, `git checkout`, `git reset`, or any history rewrite.
- **Running limen:** never on the host, only in the test suite and the VM. VM runs go in the foreground, and leave no background processes behind.

## Review Focus

- `limen --version | cat`, `$(limen --version)` and `limen --version 2>/dev/null` must print exactly `limen <version>` with no delay. That holds whenever stdout or stderr is not a terminal.
- `NO_COLOR=` (set but empty) must still show the icon. `NO_COLOR=1` must not.
- Every cell must reset its colors (`\x1b[0m`), so a Ctrl-C mid-animation cannot leave the terminal colored.
- The terminal art must match `assets/limen-icon-16.svg` pixel for pixel. A test compares the two.
- A write error on stderr, such as a closed terminal, must not keep the version line from printing or make `--version` fail differently than before.

---

### Task 1: The icon in the README; drop the unused variants

**Files:**
- Modify: `README.md` (line 1, `# Limen`)
- Delete: the five assets listed in Global Constraints

- [ ] **Step 1:** Delete the five unused assets with `git rm`, or a plain `rm` when the file is untracked, and commit the three kept SVGs. Before this branch, `assets/` is untracked.
- [ ] **Step 2:** Replace line 1 of `README.md` (`# Limen`) with this block:

  ```html
  <div align="center">
    <h1>Limen</h1>
    <img src="assets/limen-icon.svg" alt="The limen icon: three stacked L shapes in lime green" width="140">
  </div>
  ```

  Keep the empty line and the badge line that follow it.
- [ ] **Step 3: Verify.**
  - `rsvg-convert -w 140 assets/limen-icon.svg -o /tmp/claude-1000/limen-icon-check.png` exits 0;
  - `git ls-files assets` lists exactly the three kept SVGs;
  - `just lint` → clean.
- [ ] **Step 4: Commit** `docs: show limen's icon at the top of the README`.

### Task 2: --version draws the icon

**Files:**
- Create: `src/icon.zig`
- Modify:
  - `build.zig` (anonymous import of the 16 px SVG);
  - `src/main.zig` (the `.version` branch, and the test import list at ~137–166);
  - `docs/SPEC.md` (section 10, after the usage block);
  - `README.md` (the `-V`, `--version` row of the options table).
- Create: a release note via `changie new` (see Global Constraints).

**Interfaces** (`src/icon.zig`, produced for `main.zig`):
- `pub const Depth = enum { truecolor, ansi256 };`
- `pub fn shouldShow(stdout_tty: bool, stderr_tty: bool, no_color: ?[]const u8, term: ?[]const u8) bool`
- `pub fn depth(colorterm: ?[]const u8) Depth`
- `pub fn writeFrame(w: *std.Io.Writer, d: Depth, band: ?f32) std.Io.Writer.Error!void`: 8 lines, each 16 cells followed by `\n`. A `null` band is the still icon.
- `pub fn play(w: *std.Io.Writer, io: std.Io, d: Depth, frame_delay: std.Io.Duration) !void`: writes the sequence in "Output order" and flushes after every frame.

- [ ] **Step 1: The pixel grid.** In `src/icon.zig`, put `const pixels = [16]*const [16]u8{ … }`, one string per row, transcribed from `assets/limen-icon-16.svg` with the palette letters (space for no pixel). Row 0 is `"       ##       "`.
- [ ] **Step 2: Write the failing tests** in `src/icon.zig`:
  - **The grid matches the SVG.**
    - In `build.zig`, add `mod.addAnonymousImport("limen_icon_16_svg", .{ .root_source_file = b.path("assets/limen-icon-16.svg") });`.
    - The test parses `@embedFile("limen_icon_16_svg")`: each `<path fill="#rrggbb" d="…">` holds segments `M{x} {y}h{w}v1h-{w}z`.
    - Map each fill through the palette and expect every one of the 256 cells to equal `pixels`.
  - **Gating, `shouldShow`:**
    - `(true, true, null, "xterm-256color")` gives true;
    - `(false, true, null, "xterm")` gives false;
    - `(true, false, null, "xterm")` gives false;
    - `(true, true, "1", "xterm")` gives false;
    - `(true, true, "", "xterm")` gives true;
    - `(true, true, null, "dumb")` gives false;
    - `(true, true, null, null)` gives false.
  - **`depth`:** `"truecolor"` and `"24bit"` give `.truecolor`; `null`, `""` and `"xterm"` give `.ansi256`.
  - **Shimmer color of the front L's pixel `(1, 7)`, `#bef264`:**
    - band 8 (`d` = 0) gives `(238, 252, 211)`;
    - band 10 (`d` = 2) gives `(199, 244, 120)`;
    - band 11 (`d` = 3) gives `(190, 242, 100)`, unchanged;
    - outline pixel `(0, 7)` is `(0, 0, 0)` at any band.
  - **xterm-256 index:** `(0,0,0)` gives 16, `(170,170,170)` gives 145, `(190,242,100)` gives 155.
  - **The first line of the still frame, truecolor:** 6 spaces, `\x1b[38;2;0;0;0m▄\x1b[0m`, then `\x1b[38;2;0;0;0;48;2;77;124;15m▀\x1b[0m` twice, `\x1b[38;2;0;0;0m▄\x1b[0m`, 6 spaces, `\n`. In ansi256 the same cells use `38;5;N` and `38;5;N;48;5;M`.
  - **`play` with a zero `frame_delay`** into an `Io.Writer.Allocating`:
    - the output holds 27 occurrences of `\x1b[8A`;
    - it starts with the still frame's bytes;
    - it ends with the still frame's bytes followed by `\n`.
- [ ] **Step 3: Run.** `ZIG=zig0.17 just test` fails to compile: the functions don't exist yet.
- [ ] **Step 4: Implement `src/icon.zig`** to the Global Constraints. Cell encoding:

  | Pixels | Output |
  |---|---|
  | neither pixel | a space |
  | top only | `\x1b[38;2;R;G;Bm▀\x1b[0m` |
  | bottom only | `\x1b[38;2;R;G;Bm▄\x1b[0m` |
  | both | `\x1b[38;2;R;G;B;48;2;R;G;Bm▀\x1b[0m` (foreground top, background bottom) |

  xterm-256 uses `38;5;N` and `48;5;N` in the same places. Add `_ = @import("icon.zig");` to `main.zig`'s test list.
- [ ] **Step 5: Wire `main.zig`.** In the `.version` branch, before the version line:
  - call `icon.shouldShow` with `std.Io.File.stdout().isTty(io)`, `std.Io.File.stderr().isTty(io)`, `init.environ_map.get("NO_COLOR")` and `init.environ_map.get("TERM")`;
  - when it returns true, call `icon.play(stderr, io, icon.depth(init.environ_map.get("COLORTERM")), .fromMilliseconds(40))`;
  - treat any error from the tty checks or `play` as "no icon": catch it and go on to the version line.
- [ ] **Step 6: Docs and release note.**
  - **SPEC.md:** in section 10, after the usage block's closing fence, add a sentence stating the gating rules and that the icon goes to stderr with the version line on stdout.
  - **README.md:** the `--version` row's purpose becomes `Show the version (with limen's icon when run in a terminal).`
  - **Release note:** run the `changie new` command from Global Constraints.
- [ ] **Step 7: Verify.**
  - `ZIG=zig0.17 just test` → all pass (the count grows by the new tests);
  - `just lint` → clean.
- [ ] **Step 8: Commit** `feat: draw limen's icon with a shimmer in --version`.

### Task 3: VM scenario for --version

**Files:**
- Create: `test/vm/void/scenarios/version.sh`

**Interfaces:** consumes `vm_run`, `vm_ok`, `assert_eq`, `assert_contains` and `fail` from `test/vm/lib.sh`. `script` (util-linux) is in the image.

- [ ] **Step 1: Write the scenario.** In order:
  1. Run `vm_run "limen --version"`, with no pty. Assert:
     - `VM_STATUS` is 0;
     - `VM_STDERR` is empty;
     - `VM_STDOUT` matches `limen ` followed by the version and nothing else.
  2. Run `out=$(vm_ok "TERM=xterm-256color COLORTERM=truecolor script -qec 'limen --version' /dev/null")`. Then:
     - strip `\r` and every `\x1b[…<letter>` sequence;
     - take the 8 lines before the empty line that precedes the version line, and drop their trailing spaces;
     - assert those lines are the icon's shape, below;
     - assert the last line starts with `limen `.
  3. Run the same with `NO_COLOR=1`. Assert the output has no `▀`, and its last line starts with `limen `.
  4. Run the same with `TERM=dumb`. Assert the output has no `▀`.

  The icon's shape, line by line:
  ```
        ▄▀▀▄
      ▄▄▀▀▀▀▀
     ▀▀▀▀▀▀▀▀▄▄▄
  ▄▀▀▀▀▀▀▀▀▀▀▀▀▀▀▄
  ▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀
  ▀▀▀▀▀▀▀▀▀▀▀▀▀
  ▀▀▀▀▀▀▀▀▀▀▀▀
   ▀▀▀▀▀▀▀▀▀
  ```
  These lines begin with 6, 4, 3, 0, 0, 0, 0 and 1 spaces.
- [ ] **Step 2: Run** `just vm test void version`. Expect `PASS version`.
- [ ] **Step 3: Run the full suite.**
  - `just vm test void` → `12 passed`;
  - `just lint` → clean.
- [ ] **Step 4: Commit** `test: check limen's icon in --version under a terminal`.
