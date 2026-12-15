# README Overhaul Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Turn the 453-line README into a short introduction with two real demo GIFs, move the details into topic pages under `docs/`, and point limen's messages and the shipped files at the new pages.

**Architecture:** Content moves from README.md into eight `docs/*.md` pages first (tasks 1 to 4), then the code and packaging pointers change (task 5), then a recorder films the Void VM's screen into two GIFs (tasks 6 and 7), then the README is rewritten around them (task 8), and the SPEC and harness pointers follow (task 9). Two throwaway check scripts guard the move: every link resolves, and every `sh` block of the old README survives word for word.

**Tech Stack:** Markdown (rendered by Forgejo and GitHub), shields.io badges, bash, QEMU's HMP monitor (`sendkey`, `screendump`), ffmpeg, Zig golden tests, changie.

**Spec:** `docs/superpowers/specs/2026-12-15-readme-overhaul-design.md`

## Global Constraints

- AGENTS.md: present tense, go easy on semicolons (use a comma or a full stop), Conventional Commits, a changie note only for a user-facing change, comments only where the why isn't obvious, no history in comments.
- Commits are signed by default. If signing fails ("No OpenPGP card found"), commit again with `git -c commit.gpgsign=false commit ...`. Never `--no-verify`. End every commit message with:
  ```
  Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
  Claude-Session: https://claude.ai/code/session_01539KfzPt9pF4aySf4PtmsX
  ```
- Work on the branch `readme-overhaul`. Don't push.
- README and docs examples may use `sudo`. limen's own messages say "as root".
- limine-entry-tool and limine-snapper-sync are "not compatible with limen and must not be used together". Never "uninstall first" as advice, never a comparison table.
- No `doas`, no fish, no personal machine details, no migration help, no docs for workflows nobody uses yet.
- Commands that exist in today's README move word for word (`verbatim.py` checks them).
- No extra VM work: the setup steps are not re-run in VMs. The only VM use is the demo recording (task 7). CI runs the existing scenarios.
- The Void image recipe must not change: nothing under `test/vm/void/` except `lib.sh` and `scenarios/`.
- Release notes render Markdown: put commands, paths and settings in backticks.
- The page paths are fixed, because messages and files name them: `docs/configuration.md`, `docs/snapshots.md`, `docs/rollback.md`, `docs/btrfs-and-snapper.md`, `docs/secure-boot.md`, `docs/dual-boot.md`, `docs/troubleshooting.md`, `docs/development.md`.
- Headings that other pages link to, fixed so their anchors are stable:
  - `docs/configuration.md`: `## Kernel file layouts`
  - `docs/rollback.md`: `## Moving a nested /.snapshots` (anchor `#moving-a-nested-snapshots`), `## Replacing systemd's nested subvolumes` (anchor `#replacing-systemds-nested-subvolumes`)
  - README: `## Features`, `## Requirements`, `## Install`, `## Setup` with `### Void Linux`, `### Arch Linux`, `### CachyOS`, `### Other distributions`, `## Usage` with `### Snapshots`, `### Rolling back`, `### Dual boot`, `### Secure Boot`, `## Documentation`, `## Prior Art`, then today's `# AI Use` and `# Mirrors` unchanged
- Each docs page starts with `# <Title>` and one sentence saying what it covers, and links back to the README where setup lives.

### Check scripts

Task 1 writes these two scripts to `/tmp/claude-1000/s/253147504352/scratchpad/checks/` (outside the repository, never committed). Later tasks use them, and recreate them from here if the directory is gone.

`links.py`: every relative link and anchor in the given Markdown files resolves, by GitHub's heading slug rules. Prints one line per broken link, exits 1 if any.

```python
#!/usr/bin/env python3
import pathlib, re, sys

FENCE = re.compile(r"^\s*```.*?^\s*```", re.S | re.M)

def slugs(path):
    found, seen = set(), {}
    for line in FENCE.sub("", path.read_text()).splitlines():
        m = re.match(r"#{1,6}\s+(.*?)\s*$", line)
        if not m:
            continue
        text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", m.group(1))
        slug = re.sub(r"[^\w\- ]", "", text.lower()).replace(" ", "-")
        n = seen.get(slug, 0)
        found.add(slug if n == 0 else f"{slug}-{n}")
        seen[slug] = n + 1
    return found

broken = 0
for name in sys.argv[1:]:
    page = pathlib.Path(name)
    text = FENCE.sub("", page.read_text())
    targets = re.findall(r"\]\(([^)\s]+)\)", text) + re.findall(r'(?:src|href)="([^"]+)"', text)
    for target in targets:
        if re.match(r"[a-z]+:", target):
            continue
        path, _, anchor = target.partition("#")
        dest = (page.parent / path).resolve() if path else page.resolve()
        if not dest.exists():
            print(f"{name}: {target}: no such file")
            broken += 1
        elif anchor and dest.suffix == ".md" and anchor not in slugs(dest):
            print(f"{name}: {target}: no such heading")
            broken += 1
sys.exit(1 if broken else 0)
```

`verbatim.py`: every `sh` block of the README on `main` appears, dedented, inside some `sh` block of the given files. Prints each missing block, exits 1 if any.

```python
#!/usr/bin/env python3
import pathlib, re, subprocess, sys, textwrap

BLOCK = re.compile(r"^([ \t]*)```sh\n(.*?)^[ \t]*```", re.S | re.M)

def blocks(text):
    return [textwrap.dedent(m.group(2)) for m in BLOCK.finditer(text)]

old = subprocess.run(["git", "show", "main:README.md"], capture_output=True, text=True, check=True).stdout
new = "\n".join(b for name in sys.argv[1:] for b in blocks(pathlib.Path(name).read_text()))
missing = [b for b in blocks(old) if b not in new]
for b in missing:
    print("missing:\n" + b)
sys.exit(1 if missing else 0)
```

### Where today's README content goes

| Today's README section | New home |
|---|---|
| Intro paragraph | README header, kept, ending ", in under 2 MB stripped!" |
| What it does | README Features |
| Requirements | README Requirements (short). The two kernel file layouts and `modules.builtin` go to configuration.md. The `rootflags` symlink caveat goes to rollback.md. Zig goes to README Install |
| Building and installing, Install from a release | README Install |
| Setting up on Arch | README Arch Linux, with the microcode line and the compatibility line |
| Setting up on CachyOS | README CachyOS |
| Files in dist/ | Copy steps go to each README OS section. Void's preserved kernels and `vkpurge` go to troubleshooting.md. The description of each file is dropped (SPEC §9.4 has it). The other-distributions paragraph goes to README Other distributions |
| Commands, options | README Usage (the commands people type). The options go, `limen --help` lists them |
| The log, `limine.conf.old` | troubleshooting.md |
| Setting up limine.conf | configuration.md. `sudo limen init` stays in each OS's steps |
| Dual boot | README Usage (short) and dual-boot.md |
| Snapshot entries | README Usage (short) and snapshots.md. A failing plugin and kernels changed in a snapshot boot go to troubleshooting.md |
| Checking the store | snapshots.md |
| Rolling back to a snapshot | README Usage (short) and rollback.md. The power cut goes to troubleshooting.md, with a link from rollback.md's things to know |
| Secure Boot | README Usage (short) and secure-boot.md |
| Development | development.md |
| AI Use, Mirrors | Unchanged |

## Review Focus

- A reader on GitHub clicks a link or anchor in the README or a docs page and lands nowhere. Task 9 runs `links.py` over every page with no exceptions.
- A setup command changes wording during the move and no longer matches what the VM harness runs (`arch_move_snapshots_out`, `arch_replace_nested_subvolumes`, `vm_secure_boot_switch_on`). Task 8 and task 9 run `verbatim.py`.
- A detail of today's README vanishes with no home. Task 9 walks the table above section by section.
- A GIF is too big to load, doesn't animate, or shows the TianoCore logo or boot messages. Task 7 checks size, frame count, and the first frame after each cut.
- A user on an installed system follows "see limen's docs/rollback.md" and finds nothing. Task 5 lists the release archive and checks the page is in it.

---

### Task 1: Check scripts and docs/configuration.md

**Files:**
- Create: `/tmp/claude-1000/s/253147504352/scratchpad/checks/links.py`, `verbatim.py` (from Global Constraints, not committed)
- Create: `docs/configuration.md`

**Interfaces:**
- Produces: `docs/configuration.md` with the heading `## Kernel file layouts`, linked from the README's Other distributions (task 8).

- [ ] **Step 1: Write both check scripts** from Global Constraints.

- [ ] **Step 2: Write the settings check and see it fail**

Run:
```bash
for key in $(grep -oE '^# [a-z_]+ =' dist/limen.conf | awk '{print $2}'); do
  grep -q "\`$key\`" docs/configuration.md 2>/dev/null || echo "undocumented: $key"
done
```
Expected: one `undocumented:` line for each of the 15 settings (`esp` to `snapshot_cmdline_append`).

- [ ] **Step 3: Write docs/configuration.md**

Two parts:
- `## limine.conf`: the two marker blocks limen owns and that it copies the rest byte for byte, the command line macro `${CMDLINE}`, what `limen init` adds and where (today's README "Setting up limine.conf", condensed), doing it by hand (the two marker lines, the macro line), `rootflags=subvol=` on btrfs and the warning about `subvolid=`, `default_entry` and `remember_last_entry`, the example limine.conf with the Windows entry and the filled kernels block, entry titles from `PRETTY_NAME`, `limen list --all` with its example. Then `## Kernel file layouts`: `vmlinuz-<version>` with `initramfs-<version>.img` (Void), `vmlinuz-<pkgbase>` with `initramfs-<pkgbase>.img` (Arch), and that a kernel gets an entry only while `/usr/lib/modules/<version>/modules.builtin` exists (today's Requirements bullet).
- `## /etc/limen.conf`: that the file is optional, an unknown key is an error, and the packaged `dist/limen.conf` lists every setting commented out. Then every setting in the order of `dist/limen.conf`, as a list item `` `key` (default `value`): `` followed by one or two sentences. Take the meaning from `dist/limen.conf` and SPEC §11. For `secure_boot`, `max_entries`, `reserve`, `skip_types` and `snapshot_cmdline_append`, link the page that explains them (`secure-boot.md`, `snapshots.md`).

- [ ] **Step 4: Run the settings check and the link check**

Run the loop from step 2. Expected: no output.
Run: `python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/links.py docs/configuration.md`
Expected: exit 0, or failures only for `../README.md#...` anchors from the README heading list in Global Constraints and for docs pages that later tasks create. Note which, task 9 re-checks.

- [ ] **Step 5: Commit**

```bash
git add docs/configuration.md
git commit -m "docs: add a configuration page for limine.conf and limen.conf"
```

### Task 2: docs/snapshots.md, docs/rollback.md, docs/troubleshooting.md

**Files:**
- Create: `docs/snapshots.md`, `docs/rollback.md`, `docs/troubleshooting.md`

**Interfaces:**
- Produces: `docs/rollback.md` with `## Moving a nested /.snapshots` and `## Replacing systemd's nested subvolumes` (task 5's message names the page, task 8's Arch and CachyOS steps link the anchors). `docs/snapshots.md` and `docs/troubleshooting.md` as pages.

- [ ] **Step 1: See verbatim.py report the blocks these pages take over**

Run: `python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/verbatim.py docs/*.md`
Expected: exit 1, listing among others the `capture`/`eliminate` block, the snapshots-move block, the `btrfs subvolume delete` block and the four `rollback` blocks.

- [ ] **Step 2: Write the three pages**

From today's README, condensed but with every fact kept, following the table in Global Constraints:
- `docs/snapshots.md`: `## What an entry needs` (btrfs, snapper, the overlay in the initramfs with a link to the README setup of each distribution, the plugin, the snapshots block), `## How entries are made` (the plugin, the store named by BLAKE2b hash, deduplication, renames, deletes, `sync` never adds), the example snapshots block, `## Which snapshots keep an entry` (`max_entries`, `reserve`, `skip_types`, the refusal example), `## Managing entries by hand` (the `capture`/`eliminate` block), the `limen list` example, `## Booted into a snapshot` (what refuses and why), `## Checking the store` (`verify`, the example, `--repair`), `## Turning entries off`.
- `docs/rollback.md`: what it does, `## What it needs` (the `rootflags` path, not a symlink, with the reason from today's Requirements bullet, snapshots outside the root, snapshot support), `## Moving a nested /.snapshots` (the block and the fstab warning), `## Replacing systemd's nested subvolumes` (the block), `## Rolling back` (the four command blocks, the `[y/N]`, `--yes`, `--dry-run`), `## Finishing or undoing` (`--finish`, `--undo`), `## Things to know` (today's list, with the power cut item replaced by a link to troubleshooting.md), `## Rolling back by hand` (`restore-kernels`).
- `docs/troubleshooting.md`: one `##` per situation: undoing a limine.conf change (`limine.conf.old`), where the log is (`/var/log/limen.log`, `log = syslog`), the snapper plugin failed, kernels were changed while booted into a snapshot, the power failed during a rollback (`restore-kernels --force N`), a removed kernel on Void keeps its entry (preserved packages and `vkpurge rm`).

- [ ] **Step 3: Check the moved commands and the links**

Run: `python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/verbatim.py docs/*.md`
Expected: the blocks named in step 1 are no longer listed. Blocks for later tasks (install, CachyOS, `limen init`, `limen scan`, Secure Boot) still are.
Run: `python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/links.py docs/*.md`
Expected: failures only for README anchors and pages of later tasks.

- [ ] **Step 4: Commit**

```bash
git add docs/snapshots.md docs/rollback.md docs/troubleshooting.md
git commit -m "docs: move snapshot entries, rollback and troubleshooting into docs pages"
```

### Task 3: docs/secure-boot.md, docs/dual-boot.md, docs/development.md

**Files:**
- Create: `docs/secure-boot.md`, `docs/dual-boot.md`, `docs/development.md`

**Interfaces:**
- Produces: `docs/secure-boot.md`, named by `dist/limen.conf` in task 5.

- [ ] **Step 1: Write the three pages**

- `docs/secure-boot.md`: today's Secure Boot section in full, with its steps and the Secure Boot block word for word, and the CachyOS note on `limine_x64.efi`.
- `docs/dual-boot.md`: today's Dual boot section in full: what `scan` reads and skips, the example, `efi` against `efi_boot_entry` and BitLocker, `--protocol`, the two things to know.
- `docs/development.md`: today's Development section, then a short paragraph: every feature has scenarios in Void and Arch VMs that boot through Limine the way a real install does and catch regressions, and fuzz tests on Zig's built-in fuzzer cover limen's readers of input it doesn't control. Link `../test/vm/README.md` and `../test/fuzz/README.md`.

- [ ] **Step 2: Check the moved commands and the links**

Run: `python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/verbatim.py docs/*.md`
Expected: the Secure Boot block and the `limen scan` block are no longer listed.
Run: `python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/links.py docs/*.md`
Expected: failures only for README anchors and `btrfs-and-snapper.md`.

- [ ] **Step 3: Commit**

```bash
git add docs/secure-boot.md docs/dual-boot.md docs/development.md
git commit -m "docs: move Secure Boot, dual boot and development into docs pages"
```

### Task 4: docs/btrfs-and-snapper.md

**Files:**
- Create: `docs/btrfs-and-snapper.md`

- [ ] **Step 1: Write the page**

Content is new, from the spec's "btrfs-and-snapper.md in more detail" section. Sections:
- `## A layout that suits limen`: `@` at `/` named by `rootflags=subvol=/@`, `@snapshots` as a top-level sibling at `/.snapshots`, `@home`, `@varlog`, top-level siblings for caches and for each container runtime in use (`/var/lib/docker`, `/var/lib/incus`, `/var/lib/containers` for rootful podman, rootless podman already in `@home`). Never nest subvolumes in `@`, leave the default subvolume at 5 (no `set-default @`), keep the package database inside `@`. Link `rollback.md#moving-a-nested-snapshots` and `rollback.md#replacing-systemds-nested-subvolumes`.
- `## Containers and rollback`: Docker's btrfs driver and an Incus btrfs pool make a subvolume per layer or instance. Inside `@` they stay in `@.old`, `rollback` warns once per subvolume, `--finish` refuses until they move. overlay2 inside `@` rolls container volumes back with the root, and newer data goes when `--finish` deletes the old root. Runtimes kept outside don't roll back their data but their binaries do, so expect to upgrade one again after a rollback across an upgrade (Incus refuses a newer database).
- `## snapper rollback`: it uses `set-default`, while the boot line names `@`, so it doesn't work with this layout. Use `limen rollback`.
- `## An example snapper setup`: SPEC appendix 17.6 rewritten for users, in `sh` with `sudo`, no fish, no `doas`: only the `root` config, pre/post pairs around updates (`sudo snapper -c root create --command 'xbps-install -Su' --cleanup-algorithm number --description 'xbps-install -Su'` on Void, snap-pac on Arch and CachyOS), `skip_types = post` in `/etc/limen.conf` and why, `EMPTY_PRE_POST_CLEANUP=yes`, the daily timeline `set-config` line with `sudo`, manual snapshots before risky changes, and what `max_entries = 10` then shows.

- [ ] **Step 2: Check the links**

Run: `python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/links.py docs/*.md`
Expected: failures only for README anchors.

- [ ] **Step 3: Commit**

```bash
git add docs/btrfs-and-snapper.md
git commit -m "docs: suggest a btrfs layout and a snapper setup for limen"
```

### Task 5: Point limen at the docs and ship them

**Files:**
- Modify: `testdata/sync/rollback-snapshots-inside.case:44,47`
- Modify: `src/rollback_command.zig:1133`
- Modify: `test/vm/void/scenarios/rollback-from-normal-boot.sh:29`, `test/vm/arch/scenarios/rollback-nested-snapshots.sh:6`
- Modify: `dist/limen.conf:23`
- Modify: `.forgejo/scripts/package.sh:42`
- Create: two fragments in `.changes/unreleased/` with `changie new`

**Interfaces:**
- Consumes: `docs/rollback.md` (task 2), `docs/secure-boot.md` (task 3).

- [ ] **Step 1: Change the golden case**

In `testdata/sync/rollback-snapshots-inside.case`, lines 44 and 47, replace `see limen's README` with `see limen's docs/rollback.md`.

- [ ] **Step 2: Run the tests and see the case fail**

Run: `zig build test --summary all`
Expected: FAIL in `rollback-snapshots-inside`, the error text differs.

- [ ] **Step 3: Change the message**

In `src/rollback_command.zig:1133`, `.snapshots_inside`: `"rollback needs the snapshots in a subvolume of their own, outside {s}, see limen's docs/rollback.md"`. The overlay refusal in `src/snapshot_commands.zig:435` stays.

- [ ] **Step 4: Run the tests**

Run: `zig build test --summary all`
Expected: PASS.

- [ ] **Step 5: Update the two VM scenarios' expected text** the same way (not run, CI runs them), and `dist/limen.conf:23` to end `See docs/secure-boot.md in limen's documentation.`

- [ ] **Step 6: Ship the docs in the release archive**

In `.forgejo/scripts/package.sh`, after line 42, copy the top-level `docs/*.md` to `"$stage/share/doc/limen/docs/"` (create it), not `docs/superpowers/`.

Run:
```bash
rm -rf /tmp/claude-1000/s/253147504352/scratchpad/pkg && .forgejo/scripts/package.sh /tmp/claude-1000/s/253147504352/scratchpad/pkg
tar -tzf /tmp/claude-1000/s/253147504352/scratchpad/pkg/*.tar.gz | grep 'share/doc/limen/'
```
Expected: `README.md`, `LICENSE`, `docs/SPEC.md`, `docs/rollback.md` and the other seven pages, and no path with `superpowers`.

- [ ] **Step 7: Release notes**

```bash
changie new --kind Changed --body "A \`rollback\` that refuses because \`/.snapshots\` is nested in the root subvolume says \`see limen's docs/rollback.md\`, which shows how to move it. The comment on \`secure_boot\` in \`/etc/limen.conf\` names \`docs/secure-boot.md\`."
changie new --kind Added --body "The release archive has limen's documentation pages in \`share/doc/limen/docs/\`, next to the README."
```

- [ ] **Step 8: Check nothing else still says the old text**

Run: `grep -rn "limen's README" src testdata test dist`
Expected: only the overlay refusal (`src/snapshot_commands.zig`, its three `testdata/sync/*overlay*.case` files, `test/vm/arch/scenarios/snapshot-without-overlay.sh`) and the comment in `test/vm/lib.sh` that task 9 updates.

- [ ] **Step 9: Lint and commit**

Run: `just lint`. Expected: every check passes.
```bash
git add src testdata test/vm dist .forgejo/scripts/package.sh .changes/unreleased
git commit -m "fix: point the nested snapshots refusal at docs/rollback.md and ship the docs"
```

### Task 6: The demo recorder

**Files:**
- Create: `test/vm/demo/lib.sh`, `test/vm/demo/record.sh`, `test/vm/demo/stories/kernels.sh`, `test/vm/demo/stories/snapshots.sh`
- Create: `test/vm/tests/demo_test.sh`
- Modify: `test/vm/lib.sh` (`vm_start`), `test/vm/vm.just`, `test/vm/README.md` (a short "Demo GIFs" section)

**Interfaces:**
- Consumes: `vm_start`, `vm_wait_ssh`, `vm_ok`, `vm_run`, `vm_copy_in`, `vm_reboot`, `vm_stop`, `console_tail` (test/vm/lib.sh), `void_install_snapshot_support`, `void_kernel_version`, `void_local_repo` (test/vm/void/lib.sh), `info`/`fail`/`error` (test/vm/log.sh).
- Produces, in `test/vm/demo/lib.sh`:
  - `demo_keys <text>`: prints one QEMU qcode per character, one per line. Lowercase letters and digits as themselves, uppercase as `shift-<lower>`, space `spc`, newline `ret`, and `-` `minus`, `_` `shift-minus`, `=` `equal`, `.` `dot`, `/` `slash`, `|` `shift-backslash`, `"` `shift-apostrophe`, `'` `apostrophe`, `:` `shift-semicolon`, `~` `shift-grave_accent`, `$` `shift-4`. Any other character: fails with `no key for '<char>'`.
  - `demo_type <text>`: sends `demo_keys` through the monitor at typing pace, about 80 ms per key with a little jitter.
  - `demo_key <qcode>...`: sends keys with about 400 ms between them (for Limine's menu).
  - `demo_camera_on`, `demo_camera_off`: start and stop a background loop that runs `screendump <file> -f png` about 10 times a second, appending `<file> <b2sum> <seconds since start>` to `$RUN_DIR/frames.txt`. `demo_camera_off` appends a line `cut`.
  - `demo_frame_plan <max hold> <final hold>`: pure, reads `frames.txt` on stdin, prints an ffconcat file (rules below).
  - `demo_wait_prompt`: waits until tty1's shell shows a new prompt.
  - `demo_wait_menu`: waits until Limine's menu is on screen after a reboot.
  - `demo_encode <ffconcat> <gif>`: ffmpeg with a generated palette.
  - `demo_setup`: the unfilmed setup over SSH that both stories share (step 6).
- Produces: `just vm demo <story>`, which writes `assets/demo/<story>.gif`.

`demo_frame_plan` rules: a frame lasts until the next frame of the same camera session. The last frame of a session lasts 0.1 s. Consecutive frames with the same checksum, across a `cut` too, merge into the first of them, with their durations summed and capped at `<max hold>`. The last frame of all lasts `<final hold>`, and is written twice, as ffconcat needs, the second time without a duration.

- [ ] **Step 1: Write the failing tests** in `test/vm/tests/demo_test.sh`, sourcing `testlib.sh` and `test/vm/demo/lib.sh`:

```bash
t_eq $'l\ns\nspc\nminus\na' "$(demo_keys 'ls -a')" "lowercase, space and minus"
t_eq $'shift-a\nshift-backslash\nshift-apostrophe\nshift-minus' "$(demo_keys 'A|"_')" "shifted characters"
t_eq $'x\nret' "$(demo_keys $'x\n')" "a newline is ret"
t_fails "a character without a key" demo_keys 'é'

plan() { demo_frame_plan 1 3 | grep -v '^ffconcat'; }
t_eq $'file \'a\'\nduration 0.1\nfile \'b\'\nduration 0.1\nfile \'c\'\nduration 3\nfile \'c\'' \
  "$(printf 'a A 0.0\nb B 0.1\nc C 0.2\n' | plan)" "distinct frames keep their intervals, the last holds"
t_eq $'file \'a\'\nduration 0.1\nfile \'b\'\nduration 1\nfile \'c\'\nduration 3\nfile \'c\'' \
  "$(printf 'a A 0.0\nb B 0.1\nb2 B 0.2\nb3 B 5.0\nc C 5.1\n' | plan)" "a still screen is cut to the max hold"
t_eq $'file \'a\'\nduration 0.1\nfile \'b\'\nduration 0.1\nfile \'c\'\nduration 0.1\nfile \'d\'\nduration 3\nfile \'d\'' \
  "$(printf 'a A 0.0\nb B 0.1\ncut\nc C 20.0\nd D 20.1\n' | plan)" "a cut drops the time the camera was off"
```

Durations print without trailing zeros (`0.1`, `1`, `3`).

- [ ] **Step 2: Run them and see them fail**

Run: `bash test/vm/tests/demo_test.sh`
Expected: FAIL, `test/vm/demo/lib.sh` does not exist.

- [ ] **Step 3: Write test/vm/demo/lib.sh**

`demo_keys` with a `case` per character, `demo_frame_plan` in awk. The monitor helpers talk to `$RUN_DIR/monitor.sock` with `socat`. `demo_wait_prompt` reads `/dev/shm/demo-prompt` over SSH (the prompt hook of task 6's setup writes a counter there) and waits for it to change, up to 300 s. `demo_wait_menu` watches the bytes of `$RUN_DIR/serial.log` written after the reboot for Limine's menu (Limine has `serial: yes` in the image), up to 120 s. `demo_encode`: `ffmpeg -f concat -safe 0 -i <ffconcat>` with `fps=10`, `split`, `palettegen` and `paletteuse=dither=none:diff_mode=rectangle`, `-loop 0`.

- [ ] **Step 4: Run the tests**

Run: `bash test/vm/tests/demo_test.sh`. Expected: PASS.
Run: `just test`. Expected: PASS, the self-test picks up `demo_test.sh`.

- [ ] **Step 5: Give vm_start a monitor socket**

In `test/vm/lib.sh` `vm_start`, add `-monitor "unix:$RUN_DIR/monitor.sock,server,nowait"` to QEMU's arguments, for every run.

- [ ] **Step 6: Write record.sh and the two stories**

`test/vm/demo/record.sh <story>`, modeled on `test/vm/shell.sh` and `run.sh`'s `boot_guest`: checks `test/vm/demo/stories/<story>.sh` exists, builds limen with `zig build -Doptimize=ReleaseSafe`, makes a `RUN_DIR` under `out/vm/runs/void-demo-<story>-...`, starts the Void image with `vm_start` (default `-display none`, the std VGA is there for `screendump`), copies `zig-out/bin/limen` and `dist/` in, runs `demo_setup`, then the story's `story_setup`, reboots with `vm_reboot`, sets `timeout: no` in `/boot/EFI/limine/limine.conf`, runs `story_film`, then `demo_frame_plan 1 3 <frames.txt >plan.ffconcat`, `demo_encode`, writes `assets/demo/<story>.gif`, stops the VM, and removes `RUN_DIR` on success (keeps it on failure, like `run.sh`).

`demo_setup` (in lib.sh, unfilmed, over SSH as root), in this order:
1. `limen init --cmdline "<the macro init would use> fbcon=font:TER16x32 quiet"`: today's `/proc/cmdline` without `BOOT_IMAGE=` and `initrd=`, plus the two parameters. `console=ttyS0,115200` stays, so boot messages go to the serial log.
2. `void_install_snapshot_support` (dracut snippet, plugin, kernel hook, initramfs rebuild).
3. In limine.conf: delete the image's `/Void Linux (hand-written)` entry, add `term_font_scale: 2x2` to the global options, then `limen sync`.
4. `tester`: login shell `/bin/bash`, `/etc/sudoers.d/demo` with `tester ALL=(ALL) NOPASSWD: ALL`, a `~/.bash_profile` that sources `~/.bashrc` and runs `clear`, a `~/.bashrc` with `PS1='\[\e[1;32m\]tester@void\[\e[0m\]:\w\$ '` and a `PROMPT_COMMAND` that increments the counter in `/dev/shm/demo-prompt`.
5. Autologin: `GETTY_ARGS="--autologin tester --noclear"` in `/etc/sv/agetty-tty1/conf`.
6. `rg`: copy the host's `/usr/bin/rg` to `/usr/local/bin/rg`, and the host's `libpcre2-8.so.0` to `/usr/local/lib/` with `ldconfig` if the guest lacks it. `rg --version` must run as `tester`.
7. `/etc/xbps.d/90-demo.conf` with `repository=/opt/limen-test/repo`, so `xbps-install -y linux6.12` works without `-R` and without warnings.

`stories/kernels.sh`: `story_setup` does nothing more. `story_film`: camera on, type `cat /etc/os-release | rg NAME`, `limen list` (`sudo limen list` if the unprivileged one prints the snapshots permission line), `sudo xbps-install -y linux6.12`, `limen list` again, `sudo reboot`, each followed by `demo_wait_prompt` except the reboot. Camera off, `demo_wait_menu`, camera on, open the "Void Linux (other kernels)" folder so 6.12 shows, hold 3 s, camera off.

`stories/snapshots.sh`: `story_setup` does nothing more. `story_film`: camera on, type `cat /etc/os-release | rg NAME`, `sudo snapper create -d "before update"`, `sudo limen list`, `sudo reboot`. Camera off, `demo_wait_menu`, camera on, open "Void Linux snapshots", select the snapshot, Enter. Camera off, `demo_wait_prompt`, camera on, type `sudo limen list`, `sudo limen rollback`, wait until the screen stops changing for 1 s (the `[y/N]` question), type `y` and Enter, `demo_wait_prompt`, hold 3 s, camera off.

Which Limine keys open a folder and boot an entry: find out on the first recording.

- [ ] **Step 7: Add the recipe** in `test/vm/vm.just`:

```just
[arg('story', help='Story to film: kernels or snapshots')]
[doc('film a demo GIF in the Void image into assets/demo')]
[no-cd]
demo story:
    {{ quote(source_directory()) }}/demo/record.sh {{ story }}
```

And in `test/vm/README.md`, a short section: what `just vm demo <story>` does, that it needs the Void image, `ffmpeg` and `socat`, and that it runs by hand, never in CI.

- [ ] **Step 8: Lint and commit**

Run: `just lint`. Expected: passes (shellcheck, shfmt, recipe lint).
```bash
git add test/vm/demo test/vm/tests/demo_test.sh test/vm/lib.sh test/vm/vm.just test/vm/README.md
git commit -m "test: film demo GIFs of the Void image"
```

### Task 7: Record the two GIFs

**Files:**
- Create: `assets/demo/kernels.gif`, `assets/demo/snapshots.gif`
- Modify: `test/vm/demo/` (only what the first recordings show is needed)

**Interfaces:**
- Consumes: `just vm demo <story>` (task 6).
- Produces: the two GIFs, which the README embeds (task 8).

- [ ] **Step 1: Record the kernels story**

Run: `just vm demo kernels` (the Void image `out/vm/void-80fc17253d0c` is built). On failure, read the kept `RUN_DIR`'s frames and `serial.log`, fix the recorder, and run again.

- [ ] **Step 2: Look at it**

Extract the frames and open a few with the Read tool: the os-release line, the `xbps-install` output, the first frame after the cut (Limine's menu, no TianoCore logo, no boot messages), the opened folder with 6.12, and the last frame.
Run:
```bash
d=/tmp/claude-1000/s/253147504352/scratchpad/frames-kernels; rm -rf "$d"; mkdir -p "$d"
ffmpeg -v error -i assets/demo/kernels.gif "$d/%04d.png"
magick identify assets/demo/kernels.gif | wc -l
stat -c %s assets/demo/kernels.gif
ffprobe -v error -show_entries format=duration -of csv=p=0 assets/demo/kernels.gif
```
Expected: more than 1 frame, at most 3145728 bytes, 20 to 35 seconds. If bigger, add `scale=960:-1:flags=lanczos` to `demo_encode`'s filter and record again. If longer, lower the max hold or the typing pause.

- [ ] **Step 3: Record and check the snapshots story** the same way, into `frames-snapshots`: `just vm demo snapshots`. The frames to look at: the snapshot line in `sudo limen list`, the menu with the snapshot folder open, the first frame after the snapshot boot (a clean prompt), `booted   snapshot 1` in `sudo limen list`, the rollback plan and its closing message.

- [ ] **Step 4: Lint and commit**

Run: `just lint`.
```bash
git add assets/demo test/vm/demo
git commit -m "docs: record the kernels and snapshots demo GIFs"
```

### Task 8: Rewrite README.md

**Files:**
- Modify: `README.md` (rewrite)

**Interfaces:**
- Consumes: the eight docs pages (tasks 1 to 4), `assets/demo/*.gif` (task 7), the anchors in Global Constraints.

- [ ] **Step 1: Write the header**, exactly this, replacing lines 1 to 8 of today's README (the AI:W badge moves into the row):

```html
<div align="center">
  <h1>Limen</h1>
  <img src="assets/limen-icon.svg" alt="The limen icon: three stacked L shapes in lime green" width="150">
  <p>
    Limen keeps the <a href="https://github.com/Limine-Bootloader/Limine">Limine</a> boot menu of a Linux system in
    sync with its kernels and makes btrfs snapshots taken by <a href="https://github.com/openSUSE/snapper">snapper</a>
    bootable. It is a single, dependency-free Zig binary that replaces
    <a href="https://gitlab.com/Zesko/limine-entry-tool">limine-entry-tool</a> and
    <a href="https://gitlab.com/Zesko/limine-snapper-sync">limine-snapper-sync</a>, in under 2 MB stripped!
  </p>
  <p>
    <a href="https://code.hosaka.cc/hosaka/limen/releases/latest"><img alt="Release" src="https://img.shields.io/gitea/v/release/hosaka/limen?gitea_url=https%3A%2F%2Fcode.hosaka.cc&style=flat&color=84cc16"></a>
    <a href="https://code.hosaka.cc/hosaka/limen/actions?workflow=ci.yml"><img alt="CI" src="https://code.hosaka.cc/hosaka/limen/actions/workflows/ci.yml/badge.svg?branch=main"></a>
    <a href="#setup"><img alt="OS: Void | Arch | CachyOS" src="https://img.shields.io/badge/OS-Void%20%7C%20Arch%20%7C%20CachyOS-84cc16?style=flat"></a>
    <a href="#requirements"><img alt="arch: x86_64" src="https://img.shields.io/badge/arch-x86__64-84cc16?style=flat"></a>
    <a href="LICENSE"><img alt="License: GPL-3.0-or-later" src="https://img.shields.io/badge/license-GPL--3.0--or--later-84cc16?style=flat"></a>
    <a href="https://ziglang.org"><img alt="Zig 0.17" src="https://img.shields.io/badge/Zig-0.17-F7A41D?style=flat&logo=zig&logoColor=white"></a>
    <a href="https://0rwx.com"><img alt="AI:W WRITE" src="https://img.shields.io/badge/AI-WRITE-grey?style=flat&logoSize=auto&labelColor=13171f"></a>
  </p>
  <table>
    <tr><th>Snapshots</th><th>Kernels</th></tr>
    <tr>
      <td><a href="assets/demo/snapshots.gif"><img src="assets/demo/snapshots.gif" alt="A snapper snapshot gets a boot entry, boots from Limine's menu and becomes the system again with limen rollback"></a></td>
      <td><a href="assets/demo/kernels.gif"><img src="assets/demo/kernels.gif" alt="Installing a second kernel on Void adds its entry to Limine's menu"></a></td>
    </tr>
  </table>
</div>
```

The badge color `84cc16` is the lime of limen's icon.

- [ ] **Step 2: Write the sections** in the order of Global Constraints, around 200 lines in all. Content per the spec's "README layout" and the table in Global Constraints:
- Features: the seven bullets of the spec, one line each.
- Requirements: x86_64 UEFI booting Limine, the ESP at `/boot` holding the kernels and limine.conf (`esp` in `/etc/limen.conf` for another mount point), and for snapshot entries btrfs, snapper and an initramfs from dracut or mkinitcpio. Link `docs/configuration.md#kernel-file-layouts`.
- Install: the release archive for any distribution (today's `tar` command into `/usr/local`, the files under `/usr/local/share/limen/` used by the setup steps), then today's build block word for word with Zig 0.17.1. One line that Void has a package.
- Void Linux: numbered steps. 1, option one, the hosaka.cc repository: `echo "repository=https://hosaka.cc/void/current" | sudo tee /etc/xbps.d/42-hosaka.conf` and `sudo xbps-install -S limen`, the fingerprint `d4:fe:01:8b:18:0e:5c:ea:25:00:50:a5:b5:77:78:2c`, and that the package installs the kernel hooks, the snapper plugin, the dracut snippet and `/etc/limen.conf`. Option two, the release archive, then copy the two kernel hooks with `post-remove` a symlink, and for snapshot entries `dist/dracut/limen.conf` to `/etc/dracut.conf.d/` and the snapper plugin to `/usr/lib/snapper/plugins/50-limen`. 2, rebuild the initramfs with dracut's overlay (`sudo xbps-reconfigure -f <kernel package>`, for example `linux6.18`). 3, `sudo limen init`, `limen sync --dry-run`, `sudo limen sync`. 4, for snapshot entries, the snapshots block is there when `/.snapshots` existed at `init`, see `docs/snapshots.md`.
- Arch Linux: today's steps 1 to 6 tightened, with the copy steps as commands, step 6 linking `docs/rollback.md#replacing-systemds-nested-subvolumes`, then the microcode line and the compatibility line.
- CachyOS: today's section in today's order, its three blocks word for word, the `/.snapshots` move linking `docs/rollback.md#moving-a-nested-snapshots`, the Secure Boot line linking `docs/secure-boot.md`.
- Other distributions: today's paragraph, condensed, linking `docs/configuration.md#kernel-file-layouts`.
- Usage: a table of `sync`, `list`, `init`, `capture <N>...`, `eliminate <N>...`, `restore-kernels <N>`, `verify`, `rollback [<N>]`, `scan` with one-line purposes, and one line that `-n`/`--dry-run` shows any change without making it and `limen --help` lists the options. Then `### Snapshots` (the plugin, the folder in Limine's menu, capture and eliminate, a trimmed `limen list`, link `docs/snapshots.md`), `### Rolling back` (`sudo limen rollback 12`, reboot, `sudo limen rollback --finish`, `--undo`, link `docs/rollback.md`), `### Dual boot` (`limen scan`, link `docs/dual-boot.md`), `### Secure Boot` (one paragraph, link `docs/secure-boot.md`).
- Documentation: one line per docs page, then `docs/SPEC.md` as the full reference.
- Prior Art: thanks Zesko (`https://gitlab.com/Zesko`) for limine-entry-tool and limine-snapper-sync, with links, says CachyOS ships them as its Limine integration, and what limen learned from each (the spec's list). Warm and neutral, no comparison.
- `# AI Use` and `# Mirrors`: today's text, unchanged.

- [ ] **Step 3: Check commands, links and length**

Run: `python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/verbatim.py README.md docs/*.md`. Expected: exit 0.
Run: `python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/links.py README.md docs/*.md`. Expected: exit 0.
Run: `wc -l README.md`. Expected: around 200, well under 453.

- [ ] **Step 4: Commit**

```bash
git add README.md
git commit -m "docs: rewrite the README as an introduction with demo GIFs"
```

### Task 9: SPEC and harness pointers, and the final check

**Files:**
- Modify: `docs/SPEC.md` (lines 14, 198, 225, 244, 261, 270, 276, 1003, 1151, 1315, 1627, 1642, 1889, 2463, 2475, 2561, 2632, 2775 as of `main`)
- Modify: `test/vm/lib.sh:339`, `test/vm/arch/lib.sh:258,286`, `test/vm/README.md` (the descriptions of `secure-boot-turn-off`, `rollback-other-kernels`, `rollback-nested-snapshots`)

- [ ] **Step 1: Update the SPEC's pointers**

Each "the README's ..." names the new place: the README's setup section of the distribution, or the docs page. Line 14 says the edge cases are in the docs pages and the SPEC. Line 1627 quotes the new message. The two `../README.md#rolling-back-to-a-snapshot` links become `rollback.md`. §3.2 and §3.5 drop "Files in dist/". Nothing else in the SPEC changes.

- [ ] **Step 2: Update the harness comments and test/vm/README.md** to name the docs page where they say "the README".

- [ ] **Step 3: Run every check**

```bash
python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/links.py README.md docs/*.md test/vm/README.md
python3 /tmp/claude-1000/s/253147504352/scratchpad/checks/verbatim.py README.md docs/*.md
grep -n "README's\|README.md#" docs/SPEC.md test/vm/*.sh test/vm/*/lib.sh test/vm/README.md
zig build test --summary all
just test
just lint
```
Expected: both scripts exit 0, the grep finds only pointers that still mean the README's own content (setup sections), and the rest passes.

- [ ] **Step 4: Walk the content table**

For each row of "Where today's README content goes", open `git show main:README.md` at that section and the new home, and check every fact is there. Fix what's missing in the page it belongs to.

- [ ] **Step 5: Commit**

```bash
git add docs/SPEC.md test/vm/lib.sh test/vm/arch/lib.sh test/vm/README.md docs
git commit -m "docs: point the SPEC and the VM harness at the new docs pages"
```
