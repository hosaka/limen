# limen on Arch, part one: kernel entries Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** limen keeps the kernel entries of an Arch system with mkinitcpio or dracut, through a pacman hook, proven
in an Arch VM image.

**Architecture:** A second kernel layout variant, `pkgbase`, sits behind the layout seam and is picked at run
time when the root's modules directories have `pkgbase` files. Arch's ESP file names have the same shape as
Void's (`vmlinuz-<x>`, `initramfs-<x>.img`), only `<x>` is the package instead of the version, so the name
functions stay shared and only discovery and the sub-entry titles differ. On both distributions the
non-default kernels become "other kernels" (Void said "older"). A pacman hook in `dist/arch/` runs
`limen kernel-hook`, and a new VM recipe `test/vm/arch/` builds an Arch image from the bootstrap tarball.

**Tech Stack:** Zig 0.17.1 (std only), bash, QEMU/OVMF, pacman hooks, Forgejo Actions.

**Spec:** `docs/superpowers/specs/2026-12-13-arch-kernel-entries-design.md` (read it first), and `docs/SPEC.md`
for the existing behavior.

## Global Constraints

- Zig 0.17.1, std only. Layout variants are pure: they get file names and lookups from the readers in
  `src/state.zig` and return plain data.
- No distribution names under `src/`, comments and tests included. The `no-distro-names` check in `prek.toml`
  becomes `Void|VOID|xbps|\bArch\b|pacman` (Task 1). Words to use instead: "kernels named after their
  package", "the `pkgbase` layout".
- Void's output changes only where Task 2 changes it, `older` becoming `other`. Apart from that, every
  existing golden case in `testdata/sync/` passes unchanged.
- Exact texts on both layouts (Task 2):
  - directory: `/<title> (other kernels)`
  - sync summary: `limen: kernel <version> is the default, no other kernels` or
    `limen: kernel <version> is the default, other: <version>, <version>`
  - log line: `default <version>, <n> other, …`, the rest as today
- Exact texts on the `pkgbase` layout only (Task 3):
  - top entry comment: `    comment: kernel <version> (<pkgbase>)`
  - sub-entry: `//<pkgbase>` followed by `    comment: kernel <version>`, then the body as on Void
  - refusals: `rollback does not support kernels named after their package yet, nothing was changed` and
    `restore-kernels does not support kernels named after their package yet, nothing was changed`, through the
    command's usual refusal path (stderr `limen: …`, log `<command>: error: …`)
- The pacman hook is `dist/arch/hooks/95-limen.hook`. It is installed by hand to
  `/etc/pacman.d/hooks/95-limen.hook`.
- Docs: few semicolons. Tool output says "as root", never sudo. The limine-* tools are "not compatible with
  limen and must not be used together", never "uninstall first".
- Conventional Commits, signed commits (git signs through oct-git, just commit and check `%G?`), never
  `--no-verify`, never change git config. `just lint` and `zig build test` pass at every commit.
- Two release notes, written with `changie new`: a Changed one in Task 2, an Added one in Task 5. Use Markdown
  backticks for commands, paths and menu text in them.
- The VM image build needs root through doas, which asks for a password: no subagent can run
  `test/vm/arch/build.sh`. Running a built image (`test/vm/run.sh arch`) needs no root.

## Review Focus

- A `pkgbase` file that ends in a newline, or holds only whitespace: the name is the trimmed first line, and an
  empty name counts as no file. Pinned in Task 3's reader test.
- A modules directory with a `pkgbase` file but no `modules.builtin` (a half-removed kernel): it names no kernel,
  as a version without modules does today. Pinned in Task 1.
- A Void-style `vmlinuz-<version>` on a system whose other kernels are named after their package: it is skipped
  with the usual warning, never shown with the wrong label. Pinned in Task 1.
- A `pkgbase` content that is no plain file name (`../x`, `a/b`): it can only match an ESP root listing entry, so
  it names nothing and no path leaves the ESP root. Pinned in Task 1.
- Capture and snapshot entries on the `pkgbase` layout: the record's kernel is the modules version, the store files
  come from `vmlinuz-<pkgbase>` and `initramfs-<pkgbase>.img`. Pinned in Task 3's golden case.

---

### Task 1: Discover kernels named after their package

**Files:**
- Modify: `src/layout.zig` (types, selection, seam tests)
- Create: `src/layout/pkgbase.zig`
- Modify: `prek.toml:42` (the `no-distro-names` pattern)
- Modify: `src/limine_menu.zig:246,321,322` (three test titles say `Arch`, rename them to `Other`)
- Create: `test/fuzz/corpus/layout/` inputs if the fuzz test below gets one (follow `test/fuzz/corpus/init/`)

**Interfaces:**
- Consumes: `version.order`, `versioned.kernelFiles`, `versioned.kernelFileName` (unchanged)
- Produces, in `src/layout.zig`:
  - `pub const Pkgbase = struct { version: []const u8, name: []const u8 };` the package a modules directory
    names in its `pkgbase` file
  - `Input` gains `pkgbases: []const Pkgbase = &.{}` (only versions in `versions_with_modules` appear in it)
  - `Kernel` gains `package: ?[]const u8 = null`
  - `pub const Variant = enum { versioned, pkgbase };`
  - `pub fn variant(input: Input) Variant` → `.pkgbase` when `input.pkgbases.len > 0`
  - `discover` picks the variant with `variant(input)` and sorts as today
  - `kernelFiles`, `kernelFileName`, `modulesMarker`, `hasModules`, `largestFiles` keep their signatures and
    serve both variants (same name shape). The compile-time `active` constant goes.

- [ ] **Step 1: Write the failing tests** in `src/layout.zig`, with a helper that builds an `Input` with
  pkgbases:

```zig
test "kernels named after their package take the newest modules version that names them" {
    // esp: vmlinuz-linux, initramfs-linux.img, initramfs-linux-fallback.img, amd-ucode.img,
    //      vmlinuz-linux-lts, initramfs-linux-lts.img
    // versions_with_modules: 6.18.2-arch1-1, 6.18.3-arch1-1, 6.12.60-1-lts
    // pkgbases: {6.18.2-arch1-1, linux}, {6.18.3-arch1-1, linux}, {6.12.60-1-lts, linux-lts}
    // expect: variant .pkgbase, 2 kernels, 0 skipped
    //   [0] version 6.18.3-arch1-1, package "linux", vmlinuz "vmlinuz-linux", initramfs "initramfs-linux.img"
    //   [1] version 6.12.60-1-lts, package "linux-lts", initramfs "initramfs-linux-lts.img"
}

test "a vmlinuz no modules directory names is skipped" {
    // esp: vmlinuz-linux-zen, vmlinuz-6.18.67_1, vmlinuz-linux
    // versions_with_modules: 6.18.3-arch1-1, 6.18.67_1; pkgbases: {6.18.3-arch1-1, linux}
    // expect: kernels = [linux]; skipped holds linux-zen and 6.18.67_1, each with version = package = the
    //   name after "vmlinuz-" (for 6.18.67_1 the package is "6.18.67_1" too)
}

test "a pkgbase file without modules names nothing" {
    // pkgbases only ever come with versions_with_modules, so build an Input whose pkgbases list a version
    // missing from versions_with_modules: {6.18.2-arch1-1, linux}, versions_with_modules = {}
    // esp: vmlinuz-linux → skipped, no kernels
}

test "a package name that is no file name matches nothing" {
    // pkgbases: {6.18.3-arch1-1, "../linux"}, {6.18.3-arch1-1, "a/b"}; esp: vmlinuz-linux → skipped
}

test "without pkgbase files the versioned layout applies" {
    // the existing "kernels newest first, initramfs optional" input, expect variant .versioned and
    // every kernel's package null
}
```

  Plus a fuzz test, `"fuzz: every vmlinuz is a kernel or skipped once, and a kernel's package names it"`, that
  draws ESP names (`vmlinuz-`/`initramfs-` with package-like and version-like middles, `.img`, `-fallback`) and
  pkgbases, and checks: each `vmlinuz-*` ESP file appears exactly once across kernels and skipped; a kernel's
  `vmlinuz.name` is `"vmlinuz-" ++ package`; its version is the newest pkgbase entry with that name whose
  version is in `versions_with_modules`; its initramfs is set exactly when `initramfs-<package>.img` is listed;
  kernels are newest first.

- [ ] **Step 2: Run the tests to see them fail**

  Run: `zig build test --summary all 2>&1 | tail -20`
  Expected: compile errors for `pkgbases`, `variant`, `package`.

- [ ] **Step 3: Implement** `src/layout/pkgbase.zig` with `pub fn discover(arena: Allocator, input: layout.Input)
  Allocator.Error!layout.Discovery`, and the seam changes listed under Interfaces. Discovery goes through the
  ESP's `vmlinuz-<x>` files (`x` non-empty), looks `x` up among `pkgbases` whose version has modules, takes the
  newest such version, and finds `initramfs-<x>.img` with the shared name function. A miss goes to `skipped`
  with `version = package = x`. Add `_ = pkgbase;` to the seam's reference test.

- [ ] **Step 4: Widen the distribution-name check.** In `prek.toml`, the `no-distro-names` entry's pattern becomes
  `Void|VOID|xbps|\bArch\b|pacman` (TOML: `\\b`). Rename the three `Arch` test titles in `src/limine_menu.zig`
  to `Other`.

- [ ] **Step 5: Run the tests and the lint**

  Run: `zig build test --summary all 2>&1 | tail -5 && just lint`
  Expected: all tests pass, lint exits 0. Also run `just fuzz run 20K` and expect no crash.

- [ ] **Step 6: Commit**

```bash
git add src/layout.zig src/layout/pkgbase.zig src/limine_menu.zig prek.toml test/fuzz/corpus
git commit -m "feat: discover kernels named after their package"
```

### Task 2: Call the non-default kernels "other kernels"

**Files:**
- Modify: `src/kernels.zig:5` (the directory name), `src/report.zig:589-626` (`logOutcome`, `printDefaultKernel`)
- Modify: every expected text that says `older kernels`, `<n> older` or `older: `:
  `testdata/sync/*.case`, `src/*.zig` tests, `test/vm/void/lib.sh`, `test/vm/void/scenarios/*.sh`,
  `test/vm/tests/void_lib_test.sh`, `README.md`, `docs/SPEC.md` (§7 and the example outputs)
- Create: a changie note

**Interfaces:**
- Consumes: nothing new
- Produces: the texts in Global Constraints, which Task 3 builds on

- [ ] **Step 1: Change the expected texts first.** Replace, in the files above, `(older kernels)` with
  `(other kernels)`, `no older kernels` with `no other kernels`, `is the default, older: ` with
  `is the default, other: ` and `, <n> older, ` with `, <n> other, `. Grep for `older` afterwards and leave every
  other use alone (`is older than the newest`, `an older snapshot`, `<older>` in helper comments). Rename the
  test `"older kernels go into a directory, …"` in `src/kernels.zig` to say `other`, and the
  `void_set_default_path` message in `test/vm/void/lib.sh` to say "other kernels entry".

- [ ] **Step 2: Run the tests to see them fail**

  Run: `zig build test --summary all 2>&1 | tail -20`
  Expected: the renderer, report and golden tests fail on `older`.

- [ ] **Step 3: Change the three texts in the code** (`entries_directory`, the two strings in
  `printDefaultKernel`, the format in `logOutcome`).

- [ ] **Step 4: Release note**

```bash
changie new --kind Changed --body 'The menu directory of the kernels besides the default is now `<title> (other kernels)`, and `sync` and the log say `other` where they said `older`.'
```

- [ ] **Step 5: Run the tests, the lint and the Void VM scenarios**

  Run: `zig build test --summary all 2>&1 | tail -5 && just lint && test/vm/run.sh void`
  Expected: all pass. The Void image needs no rebuild: the scenarios and `lib.sh` are outside the recipe hash.

- [ ] **Step 6: Commit**

```bash
git add src testdata test/vm README.md docs/SPEC.md .changes
git commit -m "feat: call the kernels besides the default other kernels"
```

### Task 3: Read pkgbase files and render the package entries

**Files:**
- Modify: `src/state.zig` (`readVersionsWithModules`, `readLayoutInput`, a new reader test)
- Modify: `src/kernels.zig` (`renderEntries`, its tests)
- Create: `testdata/sync/pkgbase-several-kernels.case`, `pkgbase-skipped.case`, `pkgbase-list.case`,
  `pkgbase-capture.case`
- Modify: `docs/SPEC.md` §5.5 (the seams table and the paragraph under it) and §7 (discovery and rendering
  per layout, with the design's Arch example)

**Interfaces:**
- Consumes: Task 1's `Input.pkgbases`, `Pkgbase`, `Kernel.package`, Task 2's texts
- Produces:
  - `state.readLayoutInput` fills `pkgbases`: for each version with `modules.builtin` whose
    `usr/lib/modules/<ver>/pkgbase` exists, the first line of the file, trimmed of whitespace, skipped when
    empty. A missing file is no error, any other read error goes through `noteFailure` like the marker check.
  - `kernels.renderEntries` keeps its signature, a kernel's `package` decides its titles and comments

- [ ] **Step 1: Write the failing tests**
  - `src/kernels.zig`, test `"kernels named after their package"`: two kernels with packages `linux`
    (6.18.3-arch1-1) and `linux-lts` (6.12.60-1-lts), rendered with the title
    `Linux` (`Arch Linux` would trip the distribution-name check under `src/`). Expected text, exactly:

```
/Linux
    comment: kernel 6.18.3-arch1-1 (linux)
    protocol: linux
    path: boot():/vmlinuz-linux
    module_path: boot():/initramfs-linux.img
    cmdline: ${CMDLINE}
/Linux (other kernels)
//linux-lts
    comment: kernel 6.12.60-1-lts
    protocol: linux
    path: boot():/vmlinuz-linux-lts
    module_path: boot():/initramfs-linux-lts.img
    cmdline: ${CMDLINE}
```

  - `src/state.zig`, test `"pkgbase files name the package, trimmed, and only with modules"`: a tmp root with
    `usr/lib/modules/6.18.3-arch1-1/{modules.builtin,pkgbase}` (`"linux\n"`),
    `usr/lib/modules/6.12.60-1-lts/{modules.builtin,pkgbase}` (`"  linux-lts \n"`),
    `usr/lib/modules/6.18.2-arch1-1/pkgbase` without `modules.builtin`, and
    `usr/lib/modules/6.18.4-arch1-1/{modules.builtin,pkgbase}` with `"\n"`. Expect exactly two pkgbases,
    `{6.18.3-arch1-1, linux}` and `{6.12.60-1-lts, linux-lts}` (in any order).
  - Golden cases, in the existing format (`tree`, `mountinfo`, `cmdline`, `command`, `limine.conf`, `expected`,
    `stdout`, `error`, `log`):
    - `pkgbase-several-kernels.case`: `sync` with `linux` and `linux-lts` as in Task 1's first test, plus
      `initramfs-linux-fallback.img` and `amd-ucode.img` on the ESP. Expect the block above (title `Linux`, as in
      the other cases), stdout `limen: kernel 6.18.3-arch1-1 is the default, other: 6.12.60-1-lts`, and the
      log line with `1 other`.
    - `pkgbase-skipped.case`: `sync` with `vmlinuz-linux-zen` that no modules directory names. Expect the
      warning `limen: warning: skipped /boot/vmlinuz-linux-zen: no modules for linux-zen` and
      `no other kernels`.
    - `pkgbase-list.case`: `list` on the several-kernels tree. Expect the versions as on Void, the default
      marked.
    - `pkgbase-capture.case`: `capture 5` with snapshot 5 holding `usr/lib/modules/6.18.3-arch1-1/modules.builtin`.
      Expect `records/5` with `kernel 6.18.3-arch1-1`, store files whose digests are those of `vmlinuz-linux`
      and `initramfs-linux.img`, and the snapshot entry as on Void.

- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test --summary all 2>&1 | tail -20`
  Expected: the renderer test and the golden cases fail.

- [ ] **Step 3: Implement** the reader and the renderer: with a package, the top comment gets ` ({package})`, the
  sub-entry title is the package and the sub-entry gets `    comment: kernel {version}`.

- [ ] **Step 4: Update SPEC** §5.5: the kernel layout row lists both variants and the run-time selection, and the
  paragraph under the table says the layout is picked by detection, in the seam file. §7: discovery per
  layout (the design's rules, fallback and microcode images are not kernels), the Arch
  example block, the sub-entry title per layout.

- [ ] **Step 5: Run the tests and the lint**

  Run: `zig build test --summary all 2>&1 | tail -5 && just lint`
  Expected: all pass, every golden case from before this task unchanged.

- [ ] **Step 6: Commit**

```bash
git add src testdata/sync docs/SPEC.md
git commit -m "feat: render kernels named after their package"
```

### Task 4: Refuse rollback and restore-kernels on the pkgbase layout

**Files:**
- Modify: `src/rollback_command.zig` (`RollbackJob.run`, `FinishJob.run`, `UndoJob.run`)
- Modify: `src/restore_command.zig` (`RestoreJob.run`)
- Create: `testdata/sync/rollback-kernels-by-package.case`, `rollback-undo-kernels-by-package.case`,
  `rollback-finish-kernels-by-package.case`, `restore-kernels-by-package.case`
- Modify: `docs/SPEC.md` §8.9 and §8.11 (one sentence each: not supported on the `pkgbase` layout yet, the
  refusal text)

**Interfaces:**
- Consumes: `state.readLayoutInput`, `layout.variant`
- Produces: nothing new for later tasks

- [ ] **Step 1: Write the failing golden cases.** Each starts from the existing case of the same mode
  (`rollback.case`, `rollback-undo.case`, `rollback-finish.case`, `restore-dry-run.case` or the closest fitting
  one) and adds `usr/lib/modules/<ver>/pkgbase <<< linux` to the tree. Expected: limine.conf and the tree
  unchanged, the refusal text from Global Constraints on stderr and in the log, the exit of the other refusals.

- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test --summary all 2>&1 | tail -20`
  Expected: the four new cases fail, the rollback ones going ahead with the rollback.

- [ ] **Step 3: Implement** the check as the first thing each job's `run` does: read the layout input of `target`
  and refuse with `outcome.refuse` when `layout.variant(input) == .pkgbase`. A read failure takes the job's usual
  read-failure path.

- [ ] **Step 4: Update SPEC** §8.9 and §8.11.

- [ ] **Step 5: Run the tests and the lint**

  Run: `zig build test --summary all 2>&1 | tail -5 && just lint`
  Expected: all pass.

- [ ] **Step 6: Commit**

```bash
git add src testdata/sync docs/SPEC.md
git commit -m "feat: refuse rollback where kernels are named after their package"
```

### Task 5: The pacman hook and the Arch setup docs

**Files:**
- Create: `dist/arch/hooks/95-limen.hook`
- Modify: `README.md` (an Arch setup section, the Files in `dist/` table and its paragraph)
- Modify: `docs/SPEC.md` §9.1 (the pacman hook next to the Void shim) and §9.4 (`dist/arch/`)
- Create: a changie note

**Interfaces:**
- Consumes: `limen kernel-hook` as it is
- Produces: the hook file Task 6 installs into the image

- [ ] **Step 1: Write the hook.** Its content:
  - `[Trigger]` `Type = Path`, `Operation = Install`, `Operation = Upgrade`, `Operation = Remove`,
    `Target = usr/lib/modules/*/vmlinuz`
  - `[Action]` a `Description`, `When = PostTransaction`, and an `Exec` that runs `limen kernel-hook` from
    `/usr/local/bin/limen`, else `/usr/bin/limen`, and exits 0 when neither is executable, like
    `dist/void/kernel.d/post-install/60-limen`. pacman runs `Exec` without a shell, so use
    `/bin/sh -c '…'`. No `--root`, no `NeedsTargets`.
  - Check the file with `bash -n` on the extracted `sh -c` body and `shellcheck -s sh` on it.

- [ ] **Step 2: README.** A section for Arch next to the Void setup:
  - install from the release archive, as now
  - copy `dist/arch/hooks/95-limen.hook` to `/etc/pacman.d/hooks/`
  - `/boot` must be the ESP, since Limine reads only FAT
  - microcode comes from the initramfs (mkinitcpio's `microcode` hook and dracut's default), limen adds no
    microcode lines
  - rollback and `restore-kernels` are not supported on Arch yet
  - then `limen init` and `limen sync`
  - one sentence: limine-entry-tool and limine-snapper-sync are not compatible with limen and must not be used
    together

  The Files in `dist/` table gains the hook row, and its paragraph says what the hook does.

- [ ] **Step 3: SPEC** §9.1 and §9.4.

- [ ] **Step 4: Release note**

```bash
changie new --kind Added --body 'Arch support for kernel entries: limen finds kernels named after their package (`/boot/vmlinuz-linux`), with mkinitcpio or dracut, and `dist/arch/hooks/95-limen.hook` keeps them current. `rollback` and `restore-kernels` are not supported there yet.'
```

- [ ] **Step 5: Lint**

  Run: `just lint`
  Expected: exit 0.

- [ ] **Step 6: Commit**

```bash
git add dist/arch README.md docs/SPEC.md .changes
git commit -m "feat: add a pacman hook for Arch"
```

### Task 6: The Arch VM image and the first-use scenario

**Files:**
- Create: `test/vm/arch/build.sh`, `test/vm/arch/lib.sh`, `test/vm/arch/scenarios/first-use.sh`, and whatever the
  first boot needs (follow `test/vm/void/`)
- Create: `test/vm/tests/arch_lib_test.sh` for the pure helpers in `test/vm/arch/lib.sh`
- Modify: `test/vm/tests/build_test.sh` (the same elevation checks for the Arch recipe, with `ARCH_MIRROR_URL`)
- Modify: `.forgejo/workflows/ci.yml` (the VM job becomes a matrix over `void` and `arch`)
- Modify: `test/vm/README.md` (the Arch recipe, `ARCH_MIRROR_URL`) and `docs/SPEC.md` §13

**Interfaces:**
- Consumes: `test/vm/lib.sh` as it is, `dist/arch/hooks/95-limen.hook` from Task 5
- Produces, in `test/vm/arch/lib.sh`: `arch_setup` (copies limen and the hook in, runs `limen init` and
  `limen sync`, as `void_setup` does), `arch_kernel_version <pkgbase>`, `arch_repo_version <pkg>`,
  `arch_install_local <pkg…>`, `arch_remove <pkg…>`, and `arch_fill_block` / `arch_after_init` counterparts of
  the Void helpers that write the Arch kernels block. Task 7 uses them.

- [ ] **Step 1: Write `build.sh`** after `test/vm/void/build.sh`: the same elevation, output, hash and step
  structure, with:
  - the bootstrap tarball `archlinux-bootstrap-x86_64.tar.zst` from `${ARCH_MIRROR_URL:-https://geo.mirror.pkgbuild.com}/iso/latest/`,
    checked against `sha256sums.txt` from the same directory, unpacked on the host, pacman run inside it
    (with `/proc`, `/sys`, `/dev` mounted and the keyring initialized and populated)
  - a FAT ESP at `/boot`, a btrfs root in subvolume `@`, `rootflags=subvol=/@`, limine.conf at
    `/boot/EFI/limine/limine.conf` with a hand-written entry, as in the Void image
  - packages `base linux mkinitcpio limine btrfs-progs openssh` and what the harness needs
  - a local repository in the image holding `linux-lts`, `dracut` with its dependencies, and a second version of
    `linux` for an in-place upgrade (from the Arch Linux Archive, `https://archive.archlinux.org/packages/l/linux/`,
    checked by pacman's signature check). Scenarios must not need the network.
  - `revision=1`, as the Void recipe has

  Run `shellcheck` and `shfmt` through `just lint`. The build itself cannot run here.

- [ ] **Step 2: Write `lib.sh`, `arch_lib_test.sh`, `first-use.sh`.** first-use: `arch_setup`, limine.conf equals
  `arch_after_init` filled with the one kernel, then `vm_reboot` boots limen's entry (remove the hand-written
  entry first, as `kernel-install-remove.sh` does on Void), and the booted kernel is the expected version.

- [ ] **Step 3: CI.** The VM job gets `strategy: matrix: image: [void, arch]`, `ARCH_MIRROR_URL:
  ${{ vars.ARCH_MIRROR_URL }}`, `zstd` in the installed packages, and `${{ matrix.image }}` in place of `void` in
  the fetch, build, run, publish and log-upload steps (artifact name `vm-logs-${{ matrix.image }}`).

- [ ] **Step 4: Docs.** `test/vm/README.md`: the Arch recipe, its variable, what its local repository holds.
  SPEC §13: the Arch image.

- [ ] **Step 5: Check what can be checked**

  Run: `just lint && test/vm/selftest.sh`
  Expected: both pass.

- [ ] **Step 6: Commit**

```bash
git add test/vm .forgejo/workflows/ci.yml docs/SPEC.md
git commit -m "test: add an Arch VM image and its first-use scenario"
```

- [ ] **Step 7: Pause for the image build.** The controller asks the user to run `just vm build arch` and
  waits. Build failures go back to this task's implementer as fixups, each one followed by another build by
  the user.

- [ ] **Step 8: Run first-use**

  Run: `test/vm/run.sh arch first-use`
  Expected: the scenario passes.

### Task 7: The Arch kernel scenarios

**Files:**
- Create: `test/vm/arch/scenarios/kernel-install-remove.sh`, `kernel-upgrade.sh`, `dracut.sh`, `kernel-hook.sh`
- Modify: `docs/SPEC.md` §14 (a milestone entry for this part) and §15 (later: the AUR package built from
  source, the fallback image, UKIs and `kernel-install`, older installs)

**Interfaces:**
- Consumes: Task 6's `arch_*` helpers and the image's local repository

- [ ] **Step 1: Write the scenarios**, after the Void ones:
  - `kernel-install-remove`: install `linux-lts` from the local repository, limine.conf gets the
    `(other kernels)` directory with `//linux-lts`, a reboot into that sub-entry boots `linux-lts`, removing it
    takes the directory away and leaves no `vmlinuz-linux-lts` on the ESP.
  - `kernel-upgrade`: upgrade `linux` from the local repository, the top entry's comment shows the new version,
    the paths stay `vmlinuz-linux` and `initramfs-linux.img`, and a reboot boots the new version.
  - `dracut`: install `dracut`, remove `mkinitcpio`, reinstall `linux`, as a user would. limine.conf is unchanged,
    a reboot boots, and the booted initramfs is dracut's (show it with a check that only dracut's initramfs
    passes, for example its `/run/initramfs/` leftovers or the journal's `dracut` lines).
  - `kernel-hook`: with limine.conf moved away, a kernel transaction succeeds and limen writes nothing to the
    ESP. With `/usr/local/bin/limen` moved away, a kernel transaction succeeds and limine.conf does not change.

- [ ] **Step 2: Run them**

  Run: `test/vm/run.sh arch`
  Expected: all Arch scenarios pass.

- [ ] **Step 3: SPEC** §14 and §15.

- [ ] **Step 4: Lint and commit**

```bash
just lint
git add test/vm/arch docs/SPEC.md
git commit -m "test: cover kernel install, upgrade, removal and dracut on Arch"
```
