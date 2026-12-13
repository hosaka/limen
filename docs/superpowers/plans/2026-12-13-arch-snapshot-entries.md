# limen on Arch, part two: snapshot entries Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Snapshot entries, `rollback` and `restore-kernels` work on Arch with mkinitcpio or dracut, a pacman guard
stops kernel changes that would break the normal entry, and the Arch VM image proves it.

**Architecture:** The initramfs seam gets a `systemd` variant picked from the root, which renders systemd's volatile
root parameters and makes capture check the initramfs for the overlay. On the `pkgbase` layout the kernel version
comes from the vmlinuz boot header, and restore and rollback name their target files after the package of the
snapshot's modules. A rollback marker on the ESP keeps every kernel file a rollback replaces, so `--undo` can put it
back on both layouts. A new integration entry point, `kernel-guard`, backs a PreTransaction pacman hook.

**Tech Stack:** Zig 0.17.1 (std only, including `std.compress.zstd`, `std.compress.flate` and `std.compress.xz`),
bash, QEMU/OVMF, pacman hooks, mkinitcpio install hooks, snapper, snap-pac.

**Spec:** `docs/superpowers/specs/2026-12-13-arch-snapshot-entries-design.md` (read it first), and `docs/SPEC.md` for
the existing behavior.

## Global Constraints

- Zig 0.17.1, std only. Planning stays pure, readers live in `src/state.zig` (SPEC §5.4, §5.5). New pure code gets
  unit tests and a fuzz test (`test "fuzz: <behaviour>"`, corpus under `test/fuzz/corpus/<src stem>/`).
- No `Void|VOID|xbps|\bArch\b|pacman` under `src/`, comments, tests and messages included. Say "the package
  manager", "kernels named after their package", "the `pkgbase` layout".
- Tool output says "as root", never sudo. Docs use few semicolons.
- Exact parameters: the `systemd` variant renders `systemd.volatile=overlay systemd.mask=systemd-remount-fs.service`,
  the `dracut` variant `rd.overlay=1`. The variant is `systemd` when the root has
  `usr/lib/systemd/systemd-volatile-root`.
- Exact texts (each is printed as `limen: <text>` and logged as `<command>: error: <text>` where it is an error):
  - `<initramfs path> has no overlay for snapshot entries (systemd-volatile-root and the overlay module), see limen's README, nothing was changed`
  - `<initramfs path> uses <compression>, which limen cannot read, nothing was changed`
  - `<initramfs path> is not an initramfs limen can read, nothing was changed`
  - `warning: skipped <esp>/vmlinuz-<pkgbase>: cannot read its kernel version`
  - `warning: skipped <esp>/vmlinuz-<pkgbase>: no modules for <header version>` (the existing warning, with the
    header's version)
  - `restore-kernels runs in a snapshot boot, to roll back from this boot run 'limen rollback <N>', nothing was changed`
    (exit 1)
  - `would keep <path> in the store for rollback --undo` and `kept <path> in the store for rollback --undo`
  - `would put back <path> from the store` and `put back <path> from the store`
  - `cannot undo, the store copy of <path> is missing, nothing was changed` and the same with `is damaged`
  - `kernel packages cannot change in a snapshot boot, they would replace the kernel the normal entry boots, boot that entry first`
  - `kernel packages cannot change before the reboot that finishes the rollback, reboot first`
- The rollback marker is `<esp>/limen/rollback`, a text file: the line `limen rollback 1`, then one line per kept
  file, `replaced <name> <128 hex digest>`, in the order the files were kept.
- dist files: `dist/arch/initcpio/install/limen-overlay`, `dist/arch/mkinitcpio.conf.d/limen.conf`,
  `dist/arch/hooks/00-limen-guard.hook`, next to the existing `dist/arch/hooks/95-limen.hook`.
- Each task updates the SPEC sections of the behavior it changes, in the same commit. The README only changes in
  Task 14, and only for setup (the user: the README is not a complete manual).
- Release notes with `changie new`, Markdown backticks for commands, paths and settings: Added in Tasks 4, 6, 10
  and 11, Changed in Task 7, Fixed in Task 9.
- Conventional Commits, signed commits (git signs through oct-git, just commit and check `%G?`), never
  `--no-verify`, never change git config. `just lint` and `zig build test` pass at every commit.
- The VM image build needs root through doas, which asks for a password: no subagent runs `just vm build` or
  `test/vm/arch/build.sh`. Running scenarios (`just vm test arch [scenario]`) needs no root.

## Rulings the plan adds to the spec

- `restore-kernels`'s normal-boot refusal exits 1. The spec first said 2 "like rollback's boot refusals", but those
  exit 1 (`report.refuseBoot`). Exit 2 is only for usage-like cases. The spec is corrected.
- Snapshot-boot detection keys on each variant's first parameter (`rd.overlay=1`, `systemd.volatile=overlay`). The
  spec is corrected.
- A vmlinuz whose header cannot be read goes to a separate `unreadable` list and `rollback --finish` never deletes
  it. The spec is corrected.
- The initramfs walk stops after the first compressed segment. mkinitcpio and dracut put everything after the
  uncompressed early archive into one compressed segment.
- `kernel-guard` exits 0 when limen's config cannot be read or parsed, instead of the usual exit 2, so a broken
  config never blocks the package manager.

## Review Focus

- A `vmlinuz-<pkgbase>` whose header version has modules, but whose modules directory's `pkgbase` names another
  package: it is skipped with `no modules for <version>`, never shown under the wrong package. Pinned in Task 2.
- An initramfs whose members are named `./usr/lib/...` or `lib/...` (cpio from `find .`, or a `/lib` link), with the
  module compressed as `overlay.ko.zst` or `overlay.ko.xz`: accepted. Pinned in Task 5.
- A rollback marker that is malformed: `sync` fails, `kernel-hook` warns and leaves the snapshots block alone, and
  no store file is collected. Pinned in Task 8.
- An interrupted rollback: after the marker is written, `restore-kernels --force N` keeps a marker-listed file
  before it overwrites it, so `--undo` still works. Pinned in Task 8.
- `kernel-guard` with an unreadable `/etc/limen.conf`, or without `/proc` data: exit 0, the transaction runs. Pinned
  in Task 11 (golden) and Task 12 (VM).

---

### Task 1: Arch image with snapper, snap-pac and `@snapshots`

**Files:**
- Modify: `test/vm/arch/build.sh` (subvolumes ~:281, packages ~:307, fstab ~:320, local repo ~:355, `revision=`)
- Modify: `test/vm/arch/lib.sh` (`arch_after_init`), `test/vm/tests/arch_lib_test.sh`
- Modify: `test/vm/README.md` (the Arch image description)

**Interfaces:**
- Produces: an image with a top-level `@snapshots` mounted at `/.snapshots`, snapper config `root`, snap-pac
  installed with its hooks inactive, `tree` in the local repository `limen-test`. Later tasks' scenarios rely on it.

- [ ] **Step 1: Change `build.sh`**
  - Subvolumes `@` and `@snapshots`. fstab mounts `/.snapshots` with `subvol=/@snapshots`, options as `/`.
  - Packages add `snapper snap-pac`.
  - Snapper config `root` after the Void recipe (`test/vm/void/build.sh` ~:268-277): copy the `default` template to
    `/etc/snapper/configs/root`, `SUBVOLUME="/"`, `ALLOW_USERS="tester"`, `SNAPPER_CONFIGS="root"` in
    `/etc/conf.d/snapper`. Leave snapper's timers disabled.
  - snap-pac's hooks make no snapshot until a scenario turns them on. How is your choice (snap-pac's per-config
    setting in `/etc/snap-pac.ini`, or its skip variable). Check snap-pac's man page in the image, and put a one-line
    `arch_snap_pac_on` helper in `lib.sh` that turns them on.
  - The local repository also gets `tree`, downloaded and signature-checked like the other packages, so a scenario
    can install a package that is not a kernel.
  - Bump `revision=`. Add `snapper` and `snap_pac` versions to the manifest.
- [ ] **Step 2: Update `arch_after_init`**

  `limen init` now finds `/.snapshots`, so the expected limine.conf after init has the snapshots marker pair, as
  `void_after_init` does. Update `test/vm/tests/arch_lib_test.sh` to match.
- [ ] **Step 3: Run the shell tests**

  Run: `just test` (runs `test/vm/selftest.sh`). Expected: all pass. Run `just lint`. Expected: all Passed.
- [ ] **Step 4: Commit**

  `git commit -m "test: add snapper, snap-pac and a snapshots subvolume to the Arch image"`
- [ ] **Step 5: The user builds the image**

  The controller asks the user to run `just vm build arch` and continues with Task 2 meanwhile. When the image
  exists, the controller runs `just vm test arch` once. Expected: the five part-one scenarios pass. A failure goes
  back to this task's implementer.

---

### Task 2: Kernel version from the vmlinuz header on `pkgbase`

**Files:**
- Create: `src/layout/bzimage.zig` (parser, unit tests, fuzz test)
- Modify: `src/layout.zig` (types), `src/layout/pkgbase.zig` (discovery), `src/state.zig` (`readLayoutInput`)
- Modify: `src/report.zig` (`printInputWarnings` ~:455)
- Modify: `src/test_support.zig`, `src/sync_cases_test.zig` (new section)
- Modify: `testdata/sync/pkgbase-*.case`
- Modify: `docs/SPEC.md` §7

**Interfaces:**
- Produces, in `src/layout/bzimage.zig`:
  - `pub const head_len: usize = 0x10400;` the bytes a reader passes in. They cover any 16-bit offset plus the
    version string.
  - `pub fn kernelVersion(head: []const u8) ?[]const u8`
- Produces, in `src/layout.zig`:
  - `pub const VmlinuzVersion = struct { name: []const u8, version: ?[]const u8 };`
  - `Input` gains `vmlinuz_versions: []const VmlinuzVersion = &.{}`. It is filled only when `pkgbases.len > 0`, one
    entry per ESP root file starting with `vmlinuz-`.
  - `Discovery` gains `unreadable: []const EspFile = &.{}`
- Produces, in `src/test_support.zig`: `pub fn bzImage(arena: Allocator, version: []const u8) Allocator.Error![]u8`.
  It is 0x600 bytes: `HdrS` at 0x202, protocol `0x020F` (u16 LE) at 0x206, offset `0x0300` (u16 LE) at 0x20E, and
  `<version> (builder@host) #1 SMP` NUL-terminated at 0x500.
- Produces, in the golden format: a section `--- bzimage <path>` whose first line is the version. It writes
  `test_support.bzImage(version)` to that path.

- [ ] **Step 1: Write the parser tests**

```zig
test "the version is the first word of the header's version string" {
    const image = try test_support.bzImage(arena, "7.3.8-arch1-1");
    try testing.expectEqualStrings("7.3.8-arch1-1", kernelVersion(image).?);
}
test "no version without the HdrS magic, before protocol 2.00, or out of range" {
    // magic cleared at 0x202 -> null; u16 at 0x206 = 0x01FF -> null;
    // offset at 0x20E pointing past head.len -> null; offset 0 -> null
}
test "a version is 1 to 64 printable bytes without a slash" {
    // "" -> null, "a/b" -> null, 65 x 'a' -> null, "6.18.67_1" -> "6.18.67_1"
}
```
  Also a fuzz test `test "fuzz: kernel version from a boot header"`. On any bytes, a returned version is a non-empty
  slice of the input with no space, NUL or `/`.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL, `kernelVersion` and `bzImage` not defined.
- [ ] **Step 3: Implement `kernelVersion` and `bzImage`**

  The rules: `HdrS` at 0x202, the protocol at 0x206 must be at least 0x0200, the 16-bit offset at 0x20E must be
  non-zero, and the string starts at 0x200 + offset. The version ends at the first space or NUL. Both are
  little-endian. These offsets match `file`'s output on a real kernel, checked on 2026-12-13.
- [ ] **Step 4: Write the discovery tests in `src/layout/pkgbase.zig`**

  Use `vmlinuz_versions` entries:
  - `"the header version picks the modules directory"`: `vmlinuz-linux` has 7.3.8-arch1-1. Modules 7.3.7-arch1-1
    and 7.3.8-arch1-1 both have `pkgbase` `linux`. The kernel's version is 7.3.8-arch1-1.
  - `"a header version without modules is skipped with that version"`: `vmlinuz-linux-lts` has 6.18.67-1-lts, and
    only 6.18.60-1-lts has modules. It is skipped with version 6.18.67-1-lts.
  - `"a header version whose modules name another package is skipped"`: `vmlinuz-linux` has 6.18.60-1-lts, whose
    `pkgbase` is `linux-lts`. It is skipped.
  - `"an unreadable header is neither a kernel nor skipped"`: version null. The file is in `unreadable` only.
- [ ] **Step 5: Implement discovery by header and the reader**
  - `pkgbase.discover` takes the version from `vmlinuz_versions`. A kernel needs modules for that version and a
    matching `pkgbase` entry. `newestVersion` goes away.
  - `state.readLayoutInput` reads the first `head_len` bytes of each `vmlinuz-*` file in the ESP root, only when
    `pkgbases.len > 0`. A read error is a read failure like the other ESP reads.
  - `printInputWarnings` prints the unreadable warning from the Global Constraints.
- [ ] **Step 6: Add the golden section and update the `pkgbase` cases**

  Add `bzimage` to `sync_cases_test.zig` and to its format comment. In `testdata/sync/pkgbase-*.case`, write each
  `vmlinuz-<pkgbase>` with a `--- bzimage` section of the version its modules have. Then update the expected store
  names and digests (the content changed). Add `pkgbase-unreadable-header.case`: a text `vmlinuz-linux` gives the
  unreadable warning on stderr, and the other kernels still render.
- [ ] **Step 7: Update SPEC §7**

  Say that on `pkgbase` the version comes from the header, with the rules of Step 3, and give both warnings.
- [ ] **Step 8: Verify and commit**

  Run: `zig build test` and `just lint`. Expected: all pass.
  `git commit -m "feat: read the kernel version from the vmlinuz header on the pkgbase layout"`

---

### Task 3: `verify --repair` finds live files on `pkgbase`

**Files:**
- Modify: `src/layout.zig`, `src/verify_command.zig` (`findSource` ~:58-78)
- Create: `testdata/sync/verify-repair-pkgbase.case`, `testdata/sync/verify-repair-pkgbase-other-version.case`
- Modify: `docs/SPEC.md` §8.10

**Interfaces:**
- Consumes: `layout.Input.vmlinuz_versions` (Task 2)
- Produces: `pub fn liveFiles(arena: Allocator, input: Input, ver: []const u8) Allocator.Error!?KernelFiles` in
  `src/layout.zig`:
  - versioned: `kernelFiles(ver)`
  - pkgbase: the names of the `vmlinuz-<p>` whose header version is `ver`, with its `initramfs-<p>.img`. Null when
    none has it.

- [ ] **Step 1: Write the tests**
  - Unit: `"live files on pkgbase follow the header version"`: given `vmlinuz-linux` 7.3.8 and `vmlinuz-linux-lts`
    6.18.67, `liveFiles(..., "6.18.67-1-lts")` gives `vmlinuz-linux-lts` and `initramfs-linux-lts.img`, and an
    unknown version gives null.
  - Golden `verify-repair-pkgbase.case`: a damaged store file is restored from `vmlinuz-linux`, whose header has the
    record's version.
  - Golden `verify-repair-pkgbase-other-version.case`: the header has another version. The file is left damaged and
    reported as today.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement**

  `findSource` reads the layout input once per run (`state.readLayoutInput`) and replaces `layout.kernelFiles(kernel)`
  with `layout.liveFiles(input, kernel)`. The digest comparison decides, as today.
- [ ] **Step 4: Update SPEC §8.10, verify and commit**

  Run: `zig build test` and `just lint`. Expected: pass.
  `git commit -m "feat: let verify --repair find live kernels named after their package"`

---

### Task 4: Overlay parameters follow the root

**Files:**
- Modify: `src/initramfs.zig`. Create: `src/initramfs/systemd.zig`
- Modify: `src/state.zig` (`SnapshotState`, `readSnapshotState`), `src/commands.zig` (`activeSnapshotInput` ~:216)
- Modify: `src/snapshots.zig` (`Input` ~:106, `environment` ~:65-68, the tests)
- Create: `dist/arch/initcpio/install/limen-overlay`, `dist/arch/mkinitcpio.conf.d/limen.conf`
- Modify: `dist/dracut/limen.conf` (the comment only)
- Create: `testdata/sync/snapshots-systemd-params.case`, `testdata/sync/list-snapshot-boot-volatile.case`
- Modify: `docs/SPEC.md` §5.5, §8.6, §8.8, §9.4

**Interfaces:**
- Produces, in `src/initramfs.zig`:
  - `pub const Variant = enum { dracut, systemd };`
  - `pub const volatile_root = "usr/lib/systemd/systemd-volatile-root";`
  - `pub fn variant(has_volatile_root: bool) Variant`
  - `pub fn overlayParams(v: Variant) []const []const u8`
  - `pub fn isOverlayCmdline(text: []const u8) bool`, true when the cmdline has `rd.overlay=1` or
    `systemd.volatile=overlay` (token match through `cmdline.hasTokens`)
- Produces: `state.SnapshotState.initramfs: initramfs.Variant` and `snapshots.Input.initramfs: initramfs.Variant = .dracut`.
  `activeSnapshotInput` sets both `.overlay = initramfs.overlayParams(read.initramfs)` and `.initramfs`.

- [ ] **Step 1: Write the tests**
  - `initramfs.zig`:
    - `"the systemd variant renders the volatile root"`: the two parameters in order.
    - `"the dracut variant renders rd.overlay"`.
    - `"either variant's first parameter marks an overlay cmdline"`: `systemd.volatile=overlay` alone is true,
      `rd.overlay=10` is false.
  - `snapshots.zig`: `"an overlay root with systemd.volatile is a snapshot boot"`. An overlay mountinfo with
    `rootflags=subvol=/@` and `systemd.volatile=overlay` gives `.booted = .{ .snapshot = null }`.
  - Golden `snapshots-systemd-params.case`: the tree has `usr/lib/systemd/systemd-volatile-root`, and `sync` renders
    an existing record's entry with `... rw quiet systemd.volatile=overlay systemd.mask=systemd-remount-fs.service`.
  - Golden `list-snapshot-boot-volatile.case`: `list` in such a boot shows what it shows today for a snapshot boot
    whose number is unknown (`.snapshot = null`), not a normal boot.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement the seam, the reader and detection**
  - `readSnapshotState` sets `initramfs` from `state.exists(io, target.root, initramfs.volatile_root)`.
  - `environment` uses `initramfs.isOverlayCmdline`.
  - The existing tests and cases that hardcode `rd.overlay=1` keep it: their roots have no volatile-root binary.
- [ ] **Step 4: Write the dist files**
  - `limen-overlay` is bash, with `build()` and `help()` as in the spec's spike:
    - `add_module overlay`
    - `add_systemd_unit systemd-volatile-root.service`
    - `add_binary /usr/lib/systemd/systemd-volatile-root`
    - Before them, `build()` fails with `error "limen-overlay needs the systemd hook in HOOKS"` and `return 1` when
      `HOOKS` lacks `systemd`.
  - `limen.conf` holds `HOOKS+=(limen-overlay)` with a one-line comment saying why.
  - The dracut file's comment says that both `rd.overlay` and systemd's volatile root need the module.
  - shellcheck and shfmt must pass on the hook (`just lint`).
- [ ] **Step 5: Update the SPEC and add the release note**
  - SPEC: §5.5 (the second variant and how it is picked), §8.6 step 3, §8.8 (the detection rule), §9.4 (the two new
    files and where they go).
  - `changie new --kind Added`: snapshot entries get their RAM overlay with mkinitcpio, through systemd's volatile
    root. Name both new files and `mkinitcpio -P`.
- [ ] **Step 6: Verify and commit**

  Run: `zig build test` and `just lint`. Expected: pass.
  `git commit -m "feat: boot snapshot entries through systemd's volatile root when the root has it"`

---

### Task 5: Initramfs reader

**Files:**
- Create: `src/initramfs/image.zig` (walker, unit tests, fuzz test). Wire it into `src/initramfs.zig`'s `test` block.
- Modify: `src/test_support.zig`

**Interfaces:**
- Produces, in `src/initramfs/image.zig`:
  - `pub const unit_path = "usr/lib/systemd/system/systemd-volatile-root.service";`
  - `pub const Found = struct { volatile_root_unit: bool = false, overlay_module: bool = false };`
  - `pub const Scan = union(enum) { found: Found, unsupported: []const u8, malformed };`
  - `pub fn scan(arena: Allocator, reader: *std.Io.Reader, kernel_version: []const u8) error{ ReadFailed, OutOfMemory }!Scan`
  - `pub fn builtinHasOverlay(modules_builtin: []const u8) bool`, true when a line is `kernel/fs/overlayfs/overlay.ko`
- Produces, in `src/test_support.zig`:
  - `pub const Compression = enum { none, gzip, zstd, lz4 };`
  - `pub const ArchivePart = struct { compression: Compression, members: []const []const u8 };`
  - `pub fn initramfsImage(arena: Allocator, parts: []const ArchivePart) Allocator.Error![]u8`. It writes each part
    as a newc archive (`070701`, 4-byte padding, `TRAILER!!!`). gzip uses stored deflate blocks with CRC-32 and
    ISIZE. zstd is one frame with raw blocks and a content size. lz4 writes the legacy magic `02 21 4C 18` and eight
    bytes. A member ending in `/` is a directory, others are empty files.

- [ ] **Step 1: Write the tests**

```zig
test "a zstd main archive after an uncompressed early archive has both members" {
    // parts: none{"kernel/x86/microcode/GenuineIntel.bin"},
    //        zstd{unit_path, "usr/lib/modules/7.3.8-arch1-1/kernel/fs/overlayfs/overlay.ko.zst"}
    // scan(..., "7.3.8-arch1-1") == .found{ true, true }
}
test "gzip and plain archives are read" {}
test "names with ./ or lib/ and compressed modules count" {
    // "./usr/lib/systemd/system/systemd-volatile-root.service", "lib/modules/V/kernel/fs/overlayfs/overlay.ko.xz"
}
test "the module of another kernel version does not count" {}
test "lz4 is unsupported by name, junk is malformed" {
    // lz4 part -> .unsupported "lz4"; bytes "hello" -> .malformed; a truncated header -> .malformed
}
test "overlay is builtin when modules.builtin lists it" {}
```
  Also a fuzz test `test "fuzz: initramfs walk"`. Any bytes give a result or `ReadFailed`, with no panic and no leak.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement `scan`**
  - Skip NUL padding between parts.
  - `070701` and `070702` start a cpio archive, read to `TRAILER!!!`.
  - Other parts are recognized by their magic: gzip `1f 8b`, zstd `28 b5 2f fd`, xz `fd 37 7a 58 5a 00`, lz4
    `02 21 4c 18`, lzma `5d 00 00`, bzip2 `42 5a 68`, lzop `89 4c 5a 4f`.
  - gzip, zstd and xz are decompressed as a stream and walked as cpio. The first compressed segment ends the walk
    (ruling).
  - The zstd window buffer follows the frame header, up to 64 MiB. Above that, report
    `.unsupported = "zstd with a window over 64 MiB"`.
  - Names: strip a leading `./` or `/`, and treat `lib/` like `usr/lib/`. The module is
    `usr/lib/modules/<ver>/kernel/fs/overlayfs/overlay.ko`, optionally ending in `.gz`, `.xz` or `.zst`.
  - A name over 4096 bytes is malformed. File data is discarded, not stored. Stop early once both are found.
- [ ] **Step 4: Verify and commit**

  Run: `zig build test` and `just lint`. Expected: pass.
  `git commit -m "feat: read an initramfs for the files a volatile root needs"`

---

### Task 6: Capture refuses an initramfs without the overlay

**Files:**
- Modify: `src/initramfs.zig`, `src/state.zig`, `src/snapshot_commands.zig` (`hashSources` ~:354-397, `CapturePlan`)
- Modify: `src/sync_cases_test.zig` (new section)
- Create: `testdata/sync/capture-overlay-*.case`, `testdata/sync/plugin-overlay-missing.case`
- Modify: `docs/SPEC.md` §8.4

**Interfaces:**
- Consumes: `image.scan`, `image.builtinHasOverlay` (Task 5), `snapshots.Input.initramfs` (Task 4)
- Produces, in `src/initramfs.zig`:
  - `pub const Check = union(enum) { ok, missing, unsupported: []const u8, malformed };`
  - `pub fn judge(scan: image.Scan, builtin: bool) Check`
- Produces, in `src/state.zig`:
  - `pub fn checkOverlay(io: Io, arena: Allocator, target: Target, config: Config, num: u32, initramfs_name: []const u8, ver: []const u8, failure: *ReadFailure) !initramfs.Check`
  - It streams the ESP file through `image.scan` and reads `<snapshots_dir>/<num>/snapshot/usr/lib/modules/<ver>/modules.builtin`.
- Produces, in the golden format: a section `--- initramfs <path>`. Lines `archive none|gzip|zstd|lz4` start a part,
  other lines are member names. It writes `test_support.initramfsImage`.

- [ ] **Step 1: Write the golden cases**

  Every case's root has `usr/lib/systemd/systemd-volatile-root`.
  - `capture-overlay.case`: the zstd image has both members. Captured, and the entry has the systemd parameters.
  - `capture-overlay-missing.case`: the unit is missing. The refusal text, exit 1, conf unchanged, no record.
  - `capture-overlay-builtin.case`: no module in the image, but the snapshot's `modules.builtin` lists it. Captured.
  - `capture-overlay-lz4.case`: the `uses lz4, which limen cannot read` text.
  - `capture-overlay-in-store.case`: the same initramfs digest is already in the store, and the image lacks the
    overlay. Captured without a check (SPEC §8.4 step 3).
  - `capture-overlay-dry-run.case`: `capture --dry-run` refuses the same way.
  - `plugin-overlay-missing.case`: `snapper-plugin create-snapshot-post ...` exits 1 with the refusal. The record
    is not written, as for the other capture refusals.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL (unknown section `initramfs`, then the wrong outcomes).
- [ ] **Step 3: Implement**
  - In `hashSources`, after `storeHasFile` finds the initramfs new, and only when `ready.snapshots.initramfs == .systemd`,
    call `state.checkOverlay`.
  - A non-`ok` check becomes a capture refusal through `CapturePlan.refused`, so it prints, logs and exits like
    the other capture refusals, in the plugin too. Its text is the matching one from the Global Constraints, with
    the ESP display path of the initramfs.
  - `judge`: `ok` needs the unit, and either the module or `builtin`.
- [ ] **Step 4: Update SPEC §8.4 and add the release note**

  `changie new --kind Added`: on a root with systemd's volatile root, `capture` and the snapper plugin refuse an
  initramfs without the overlay, so no snapshot entry hangs at boot.
- [ ] **Step 5: Verify and commit**

  Run: `zig build test` and `just lint`. Expected: pass.
  `git commit -m "feat: refuse to capture an initramfs that cannot boot a volatile root"`

---

### Task 7: `restore-kernels` in a snapshot boot only, and on `pkgbase`

**Files:**
- Modify: `src/layout.zig`, `src/restore.zig` (`Input`, `KernelsInput`, `Problem`, `planRestore`,
  `filesAfterCopies`, `planKernels`)
- Modify: `src/state.zig` (`readRestoreInput`, `readExisting`, `readKernelsInput`)
- Modify: `src/restore_command.zig` (`RestoreJob.run`, `describeProblem`)
- Modify: `testdata/sync/restore-*.case`. Delete `testdata/sync/restore-kernels-by-package.case`.
- Modify: `docs/SPEC.md` §8.9

**Interfaces:**
- Consumes: `layout.VmlinuzVersion`, `Input.vmlinuz_versions` (Task 2)
- Produces:
  - `pub fn targetFiles(arena: Allocator, input: Input, ver: []const u8) Allocator.Error!?KernelFiles` in
    `src/layout.zig`. It gives the names kernel `ver` gets under the layout of `input`'s root.
    - versioned: `kernelFiles(ver)`
    - pkgbase: `vmlinuz-<p>` and `initramfs-<p>.img` for the `pkgbases` entry of `ver`. Null when there is none.
  - `restore.Input` and `restore.KernelsInput` each gain `pkgbases: []const layout.Pkgbase = &.{}` (from the root
    being planned for, snapshot N or the old root) and `vmlinuz_versions: []const layout.VmlinuzVersion = &.{}`
    (the ESP's).
  - `restore.Problem` gains `no_package: []const u8`, with the text
    `snapshot <N> names no package for its stored kernel <K> in <snapshots_dir>/<N>/snapshot/usr/lib/modules/<K>/pkgbase`.
  - `planKernels` discovers with all four `layout.Input` fields. `filesAfterCopies` also sets the copied vmlinuz's
    header version to the record's kernel.

- [ ] **Step 1: Write the tests**
  - Unit (layout): `"targets on pkgbase take the package of the snapshot's modules"`, and
    `"targets on versioned take the version"`.
  - Unit (restore): `"a pkgbase record without a package fails with no_package"`.
  - Golden: move every restore case that runs in a normal boot to a snapshot boot of its snapshot. Use the overlay
    mountinfo and cmdline of `restore-snapshot-boot.case`. Their outcomes stay the same. The list:
    - `restore-differs`, `restore-force`, `restore-identical`
    - `restore-initramfs-missing`, `restore-kernel-name-slash`, `restore-no-modules`
    - `restore-no-record`, `restore-no-rootflags`, `restore-no-space`
    - `restore-store-file-missing`, `restore-subvolid`
  - New golden cases:
    - `restore-normal-boot.case` (versioned) and `restore-normal-boot-pkgbase.case`: the refusal text, exit 1, log
      `restore-kernels: error: restore-kernels runs in a snapshot boot, to roll back from this boot run 'limen rollback 12', nothing was changed`,
      nothing changed.
    - `restore-replaced-root.case`: allowed (mountinfo `/@.old`, cmdline `subvol=/@`).
    - `restore-other-root.case`: `restore-kernels --root /mnt 12` without mountinfo is allowed.
    - `restore-pkgbase-differs.case`: snapshot boot of 12. N has modules 7.3.7-arch1-1 with `pkgbase` `linux`, and
      the ESP's `vmlinuz-linux` header says 7.3.8-arch1-1. Without `--force`, `differs`.
    - `restore-pkgbase-force.case`: with `--force`, N's store files are written as `vmlinuz-linux` and
      `initramfs-linux.img`, and the block shows `comment: kernel 7.3.7-arch1-1 (linux)`.
    - `restore-pkgbase-no-package.case`: the `no_package` text.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement**
  - `RestoreJob.run` starts with the refusal: when `env.booted == .normal and ctx.live != null`, call
    `outcome.refuse(ctx, .interactive, ...)` with the Global Constraints text, before any read.
  - Remove the `refusesPackageNamedKernels` call there. The function stays for rollback until Task 10.
  - `readRestoreInput` reads N's `pkgbases` (the `readPkgbases` logic, on N's snapshot tree) before `readExisting`,
    which hashes `targetFiles`' names. It reads the ESP headers when N's `pkgbases` are not empty.
  - `readKernelsInput` reads `pkgbases` from `system` and the headers the same way.
- [ ] **Step 4: Update SPEC §8.9 and add the release note**

  SPEC: where restore runs, the targets on `pkgbase`, and the new problem. Drop the "not supported" sentence for
  restore only. `changie new --kind Changed`: `restore-kernels` refuses in a normal boot. It runs in a snapshot boot,
  before the reboot that finishes a rollback, or with `--root`.
- [ ] **Step 5: Verify and commit**

  Run: `zig build test` and `just lint`. Expected: pass.
  `git commit -m "feat: restore kernels only from a snapshot boot, also when named after their package"`

---

### Task 8: Rollback keeps the kernel files it replaces

**Files:**
- Create: `src/rollback_marker.zig` (parse, format, unit and fuzz tests). Import it in `src/main.zig`'s test block.
- Modify: `src/restore.zig` (`Copy`, `Input`, `Restore`), `src/execute.zig`, `src/state.zig`, `src/snapshots.zig`
  (`Input`, `isReferenced` ~:182), `src/commands.zig` (`activeSnapshotInput`)
- Modify: `src/rollback_command.zig` (`carryOut` ~:170-212, the preface and messages), `src/restore_command.zig`
- Modify: rollback goldens whose copies replace a different file. Create the cases below.
- Modify: `docs/SPEC.md` §8.9, §8.11, and the store garbage collection text

**Interfaces:**
- Produces, in `src/rollback_marker.zig`:
  - `pub const path = "limen/rollback";`
  - `pub const max_entries = 16;`
  - `pub const Entry = struct { name: []const u8, digest: record.Digest };`
  - `pub fn parse(arena: Allocator, text: []const u8) error{ Malformed, OutOfMemory }![]const Entry`
  - `pub fn format(arena: Allocator, entries: []const Entry) Allocator.Error![]const u8`
  - A name is a plain ESP root file name: non-empty, with no `/`, NUL or whitespace. Duplicate names are malformed.
- Produces, in `src/restore.zig`:
  - `Copy.replaces: bool` becomes `replaced: ?record.Digest`, the digest of the file at that name before the copy.
  - `pub const Keep = enum { none, replaced, listed };` and `Input.keep: Keep = .none`. Rollback plans with
    `.replaced`, `restore-kernels` with `.listed`.
  - `Input.marker: []const rollback_marker.Entry = &.{}`
  - `pub const Kept = struct { name: []const u8, digest: record.Digest, size: u64, in_store: bool };` and
    `Restore.keeps: []const Kept`
  - `Restore.marker: ?[]const rollback_marker.Entry`, the marker to write first. It is null when there is nothing
    to keep, or when every kept file is already listed.
- Produces:
  - `state.readMarker(io, arena, target, failure) !?[]const rollback_marker.Entry`. It gives null when the file is
    absent, and a read failure with `error.Malformed` when it does not parse.
  - `state.SnapshotState.marker`, and `snapshots.Input.marker_digests: []const record.Digest = &.{}`, which
    `isReferenced` honors.

- [ ] **Step 1: Write the tests**
  - Unit (marker):
    - `"a marker round-trips"`
    - `"a marker with a bad header, a slash in a name, a short digest or a duplicate is malformed"`
    - The fuzz test `"fuzz: rollback marker"`: `parse(format(parse(x)))` equals `parse(x)`.
  - Unit (restore): `"keep replaced lists every replaced file, in_store when the store has its digest"`, and
    `"keep listed keeps only files whose digest the marker lists"`.
  - Golden:
    - `rollback-keeps-replaced.case`: versioned. The ESP has a rebuilt `initramfs-6.18.60_1.img`, and rollback 12
      replaces it.
      - The rebuilt file is in `boot/limen/store/<its 32 hex>`.
      - `boot/limen/rollback` holds the exact marker.
      - stdout has `limen: kept /boot/initramfs-6.18.60_1.img in the store for rollback --undo`.
      - The log line gains `, kept 1 file`.
    - `rollback-keeps-in-store-already.case`: the replaced digest is already a store file. The marker lists it and
      nothing is renamed.
    - `rollback-dry-run-keeps.case`: the `would keep` line and no marker.
    - `rollback-conf-write-fails-after-marker.case`: a replaced file, and the conf write fails. The rollback stands
      (no exchange back). The error says it stands and names both `limen restore-kernels --force 12` (in snapshot
      12's entry) and `limen rollback --undo`. The marker remains.
    - `snapshots-marker-pins.case`: `sync` in a normal boot keeps a store file that only the marker lists.
    - `snapshots-marker-malformed.case`: `sync` fails with the read failure, and no store file is deleted.
    - `snapshots-marker-malformed-hook.case`: `kernel-hook` warns and copies the snapshots block through.
    - `restore-keeps-marker-listed.case`: snapshot boot with a marker listing the digest of the live
      `vmlinuz-6.18.60_1`. `restore-kernels --force 12` moves it into the store before writing N's file.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement**
  - `planRestore` fills `keeps` and `marker` from `Input.keep`.
  - In `carryOut`, after the exchange is synced and before `publishRestores`:
    1. Write the marker (`esp.writeAtomic` under `limen/`, then sync the directory).
    2. Rename each `Kept` that is not `in_store` to `limen/store/<digest[0..32]>`, syncing the store directory and
       the ESP root. Use iterate-opened handles as `execute.syncDeletions` does.
    3. Publish N's files.
  - A failure before the marker is written unwinds as today. After it, the rollback stands, with the message above.
  - `restore-kernels` passes `.listed` and the marker from `state.readMarker`, and keeps listed files the same way
    before copying. It writes no marker.
- [ ] **Step 4: Update the SPEC**

  §8.11: the marker, its format, the order of the run, failures and power cuts as the design's "Failures and power
  cuts". §8.9: restore keeps marker-listed files. The garbage collection text: marker digests are in use.
- [ ] **Step 5: Verify and commit**

  Run: `zig build test` and `just lint`. Expected: pass.
  `git commit -m "feat: keep the kernel files a rollback replaces, listed in a rollback marker"`

---

### Task 9: `rollback --undo` puts kept files back, `--finish` deletes the marker

**Files:**
- Modify: `src/rollback.zig` (pure helpers), `src/rollback_command.zig` (`UndoJob`, `carryOutUndo` ~:624, `FinishJob`)
- Modify: `src/commands.zig` (`Amend`, `amendInput`), `src/plan.zig`, `src/execute.zig`
- Create: the cases below
- Modify: `docs/SPEC.md` §8.11

**Interfaces:**
- Consumes: `rollback_marker`, `state.readMarker`, `restore.Kept` (Task 8)
- Produces: `commands.Amend.drop_marker: bool = false`. `--finish` sets it. The planned run then ignores the
  marker's digests for garbage collection and deletes `limen/rollback` as the last step of `execute`.

- [ ] **Step 1: Write the golden cases**
  - `rollback-undo-puts-back.case`: after a rollback with a marker:
    - `--undo` copies the kept initramfs back (`limen: put back /boot/initramfs-6.18.60_1.img from the store`).
    - It exchanges and renders.
    - The marker is absent.
    - The log line gains `, put back 1 file`.
  - `rollback-undo-store-copy-missing.case` and `rollback-undo-store-copy-damaged.case`: the refusal texts, and
    nothing changed (no exchange).
  - `rollback-undo-already-back.case`: the ESP file already has the marker's digest. It is skipped, the rest runs,
    and the marker is deleted.
  - `rollback-undo-dry-run-puts-back.case`: the `would put back` line.
  - `rollback-finish-marker.case`: `--finish` deletes the marker, and the store files only it listed are deleted
    in the same run.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement**
  - `--undo` reads the marker before any change.
  - For each entry whose ESP file differs, it checks the store copy: present, hashing to the digest (else the
    refusal texts). It also checks that the ESP has room for the largest copy (the `restore-kernels` no-space text
    shape).
  - Then it copies each back with `store.stage` and `store.publish`, then exchanges, syncs, renders, and deletes the
    marker last, syncing `limen/`.
  - The kernels plan sees the ESP as it will be after the put-back. A listed name gets its store copy's size and,
    when headers are read, its store copy's header version.
  - Without a marker, `--undo` behaves as today.
- [ ] **Step 4: Update SPEC §8.11 and add the release note**

  `changie new --kind Fixed`: `rollback --undo` puts back a kernel or initramfs that `rollback` replaced, such as an
  initramfs rebuilt for a version both roots share.
- [ ] **Step 5: Verify and commit**

  Run: `zig build test` and `just lint`. Expected: pass.
  `git commit -m "fix: put back the kernel files a rollback replaced when it is undone"`

---

### Task 10: `rollback` on `pkgbase`

**Files:**
- Modify: `src/restore_command.zig` (delete `refusesPackageNamedKernels`), `src/rollback_command.zig` (its three calls
  ~:80, :427, :545)
- Delete: `testdata/sync/rollback-kernels-by-package.case`, `rollback-finish-kernels-by-package.case`,
  `rollback-undo-kernels-by-package.case`
- Create: the cases below
- Modify: `docs/SPEC.md` §8.11

**Interfaces:**
- Consumes: `layout.targetFiles`, `KernelsInput.pkgbases` and `.vmlinuz_versions` (Task 7), the marker (Tasks 8, 9)

- [ ] **Step 1: Write the golden cases** (all on `pkgbase`, with `bzimage` sections)
  - `rollback-pkgbase.case`: from a normal boot. N has `linux` 7.3.7-arch1-1, and the ESP's `vmlinuz-linux` is
    7.3.8-arch1-1.
    - N's files are written as `vmlinuz-linux` and `initramfs-linux.img`.
    - The 7.3.8 files are kept in the store and listed in the marker.
    - The block shows 7.3.7-arch1-1.
  - `rollback-pkgbase-other-kernels.case`: `vmlinuz-linux-lts` is 6.18.67-1-lts, and N has modules for
    6.18.60-1-lts only. After the rollback the block has no `linux-lts` entry.
  - `rollback-finish-pkgbase.case`: booted normally into N.
    - `--finish` deletes `vmlinuz-linux-lts` and `initramfs-linux-lts.img`, whose header version has no modules.
    - A `vmlinuz-linux-zen` with an unreadable header stays.
  - `rollback-undo-pkgbase.case`: `--undo` puts the 7.3.8 files back, and the block shows 7.3.8-arch1-1 again.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL (the refusal).
- [ ] **Step 3: Implement**

  Delete the refusal function and its calls. Fix whatever the cases show still assumes versioned names.
- [ ] **Step 4: Update SPEC §8.11 and add the release note**

  Drop the "not supported" sentence. `changie new --kind Added`: `rollback`, `rollback --undo`, `rollback --finish`
  and `restore-kernels` work on Arch.
- [ ] **Step 5: Verify and commit**

  Run: `zig build test` and `just lint`. Expected: pass.
  `git commit -m "feat: roll back kernels named after their package"`

---

### Task 11: The kernel guard

**Files:**
- Modify: `src/cli.zig` (`Command`, `parse` ~:191-219, `help_text` ~:34-89, the fuzz argument list), `src/main.zig`
  (`entry_point` ~:95, config errors ~:68-78, dispatch ~:128-140), `src/commands.zig`
- Modify: `src/sync_cases_test.zig` (dispatch ~:315-330, read-only handling)
- Create: `dist/arch/hooks/00-limen-guard.hook`, the cases below
- Modify: `test/vm/arch/lib.sh` (`arch_install_hook` installs both hooks)
- Modify: `docs/SPEC.md` §9.1, §9.4, §10

**Interfaces:**
- Produces: `cli.Command.kernel_guard` (`kernel-guard`, arguments accepted and ignored like `kernel-hook`), and
  `pub fn kernelGuard(ctx: *const Context) Exit` in `src/commands.zig`.

- [ ] **Step 1: Write the tests**
  - Unit (cli): `"kernel-guard ignores everything after it"`.
  - Golden, all read-only (no `expected`, no second run, no log):
    - `kernel-guard-snapshot-boot.case`: the snapshot text, exit 1.
    - `kernel-guard-volatile.case`: overlay root, `rootflags=subvol=/@` and `systemd.volatile=overlay`. Exit 1.
    - `kernel-guard-replaced-root.case`: the rollback text, exit 1.
    - `kernel-guard-normal.case` and `kernel-guard-not-live.case` (no mountinfo): exit 0, empty stdout and stderr.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement**
  - `kernelGuard` returns `.ok` when `ctx.live` is null. Otherwise it computes `commands.snapshotEnvironment(ctx)`
    and refuses `.snapshot` and `.replaced_root` with the Global Constraints texts (stderr `limen: <text>`, exit 1).
  - Every other case returns `.ok` silently. No lock, no root check, no log.
  - `main.zig` treats it as an entry point, and returns 0 without output when the config cannot be read or parsed
    for this command (ruling).
  - Help text: `  kernel-guard [<argument>...]` after the `kernel-hook` line.
  - The hook file:

```ini
[Trigger]
Type = Path
Operation = Install
Operation = Upgrade
Operation = Remove
Target = usr/lib/modules/*/vmlinuz

[Action]
Description = Checking that the kernel packages may change...
When = PreTransaction
Exec = /bin/sh -c 'for limen in /usr/local/bin/limen /usr/bin/limen; do [ -x "$limen" ] && exec "$limen" kernel-guard; done; exit 0'
AbortOnFail
```
- [ ] **Step 4: Update the SPEC and add the release note**

  §9.1: the guard. Say why it exists, its hook, why `00-` (before snap-pac's `05-` pre snapshot and the generators'
  `60-` remove hooks), the positive-detection rule, and why upgrades that only rebuild the initramfs pass. §9.4: the
  file. §10: the help line. `changie new --kind Added`: on Arch, `dist/arch/hooks/00-limen-guard.hook` stops kernel
  package changes in a snapshot boot and before the reboot that finishes a rollback.
- [ ] **Step 5: Verify and commit**

  Run: `zig build test` and `just lint`. Expected: pass. When the Task 1 image exists, also run
  `just vm test arch`. Expected: the part-one scenarios pass with the guard installed.
  `git commit -m "feat: add a guard against kernel package changes in a snapshot boot"`

---

### Task 12: Arch scenarios for snapshot boots, snap-pac and the guard

**Files:**
- Modify: `test/vm/arch/lib.sh`
- Create: `test/vm/arch/scenarios/snapshot-boot.sh`, `snapshot-without-overlay.sh`, `snapshot-boot-dracut.sh`,
  `snap-pac.sh`, `kernel-guard.sh`
- Modify: `test/vm/tests/arch_lib_test.sh`, `test/vm/README.md` (scenario list)

**Interfaces:**
- Consumes: the Task 1 image, every earlier task, the void helpers as models (`void_install_snapshot_support`,
  `void_snapshot_entry`, `void_set_default_entry`, `void_assert_snapshot_root`)
- Produces, in `test/vm/arch/lib.sh`:
  - `arch_install_snapshot_support` installs the mkinitcpio hook and drop-in, runs `mkinitcpio -P`, installs the
    snapper plugin, runs `arch_setup`, and checks that `lsinitcpio` lists the unit and the module.
  - `arch_snapshot_entry <N>`, `arch_set_default_entry <title>`
  - `arch_assert_snapshot_root <N>`: `/` is an overlay, and a btrfs mount of `/@snapshots/<N>/snapshot` exists in
    `/proc/self/mountinfo`.

- [ ] **Step 1: Write the scenarios** (every scenario starts from a fresh guest)
  - `snapshot-boot`:
    - A snapper snapshot gets an entry, and that entry boots.
    - `arch_assert_snapshot_root N`, `systemctl is-system-running` prints `running`, a write to `/` works.
    - `limen list` names the booted snapshot.
  - `snapshot-without-overlay`: with snapshot support but without the hook and drop-in, `limen capture N` fails with
    the overlay text, and the plugin leaves N without an entry.
  - `snapshot-boot-dracut`:
    - Install dracut and `dist/dracut/limen.conf`, remove mkinitcpio, and reinstall `linux`.
    - The same boot and assertions as `snapshot-boot`.
  - `snap-pac`:
    - `arch_snap_pac_on`, then upgrade `linux` from the local repository.
    - The pre snapshot's record holds the old kernel and the post snapshot's the new one.
  - `kernel-guard`:
    - In a snapshot boot, upgrading `linux` fails with the guard's text. `pacman -Q linux` and the ESP's
      `vmlinuz-linux` digest are unchanged.
    - Installing `tree` succeeds.
    - Back in a normal boot, with a broken `/etc/limen.conf`, a `linux` upgrade succeeds.
- [ ] **Step 2: Run them**

  Run: `just vm test arch snapshot-boot snapshot-without-overlay snapshot-boot-dracut snap-pac kernel-guard`.
  Expected: 5 passed. A failure is debugged with `test/vm/log.sh` and the kept run dir, not by weakening an
  assertion.
- [ ] **Step 3: Verify and commit**

  Run: `just test` and `just lint`. Expected: pass.
  `git commit -m "test: prove snapshot boots, snap-pac and the kernel guard on Arch"`

---

### Task 13: Arch scenarios for recovery, and the Void refusal

**Files:**
- Create: `test/vm/arch/scenarios/rollback.sh`, `rollback-other-kernels.sh`, `restore-kernels.sh`, `verify-repair.sh`
- Modify: one existing Void scenario that already has snapshot support (for example
  `test/vm/void/scenarios/manual-rollback.sh`), plus any Void scenario that ran `restore-kernels` in a normal boot
- Modify: `test/vm/README.md`

- [ ] **Step 1: Write the scenarios**
  - `rollback`:
    - After a snap-pac upgrade of `linux`, `rollback` to the pre snapshot from a normal boot.
    - Before the reboot, a `linux` reinstall is refused by the guard.
    - `vmlinuz-linux`'s header has the old version, and the marker exists.
    - The reboot boots the old kernel (`uname -r`).
    - `rollback --undo` puts the new kernel back, and the reboot boots it.
    - Then a rollback again, finished with `--finish` after its reboot, as SPEC §8.11 requires after an undo. The
      marker and the old root are gone.
  - `rollback-other-kernels`: `linux-lts` is installed after the snapshot. The rollback drops its entry, and
    `--finish` deletes its files.
  - `restore-kernels`: refused in a normal boot (exit 1, the text). In a snapshot boot of N it needs `--force`, then
    writes N's files.
  - `verify-repair`: a damaged store file is restored from the live `vmlinuz-linux`.
  - Void: `restore-kernels N` in a normal boot is refused with the text. A Void scenario that ran it in a normal boot
    moves that step to a snapshot boot or to the replaced-root state.
- [ ] **Step 2: Run them**

  Run: `just vm test arch` and `just vm test void`. Expected: every Arch scenario (part one's five plus nine new)
  and all 18 Void scenarios pass.
- [ ] **Step 3: Verify and commit**

  Run: `just test` and `just lint`. Expected: pass.
  `git commit -m "test: prove rollback, restore and repair on Arch, and the restore refusal on Void"`

---

### Task 14: README setup and SPEC wrap-up

**Files:**
- Modify: `README.md` (Arch section ~:36-52, files table ~:54-62, command table ~:86)
- Modify: `docs/SPEC.md` §5.4 (new source files), §13 (the Arch image), §14 (milestone M8), §15 (drop the Arch
  snapshot item)

- [ ] **Step 1: README, setup only**
  - The Arch steps:
    - Copy both pacman hooks.
    - For snapshot entries, copy `limen-overlay` to `/etc/initcpio/install/` and the drop-in to
      `/etc/mkinitcpio.conf.d/`, run `mkinitcpio -P` (with dracut, the existing dracut snippet), and install the
      snapper plugin.
  - Remove "`rollback` and `restore-kernels` are not supported on Arch yet" and the mkinitcpio caveat paragraph.
  - The files table gets the three new `dist/arch/` files. The command table gets
    `kernel-guard [<argument>...]` with "Entry point for the pacman guard hook, not meant to be typed."
  - Nothing else: no text on the guard's behavior, the restore refusal or the other-kernels drop.
- [ ] **Step 2: SPEC**

  §5.4 lists `src/initramfs/systemd.zig`, `src/initramfs/image.zig`, `src/layout/bzimage.zig` and
  `src/rollback_marker.zig`. §13 describes the image's snapper, snap-pac and `@snapshots`. §14 adds
  **M8: snapshot entries on Arch** in the style of M7. §15 drops the item part two delivered.
- [ ] **Step 3: Verify and commit**

  Run: `just lint` and `zig build test`. Expected: pass.
  `git commit -m "docs: describe the Arch snapshot setup and part two in the SPEC"`
