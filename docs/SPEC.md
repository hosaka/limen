# limen specification

limen keeps the [Limine](https://github.com/Limine-Bootloader/Limine) boot menu of a Linux system in sync with
its kernels and makes btrfs snapshots taken by [snapper](https://github.com/openSUSE/snapper) bootable.
It is a single, dependency-free Zig binary that replaces two Java tools and the logic of a shell kernel hook.
It is developed on and for Void Linux, but nothing in the binary is Void-specific (see
[section 5.5](#55-distribution-specific-parts)).

The name is Latin for "threshold", the root of *in limine*, "at the threshold", which is where a boot
loader lives. *e limine*, "out of the threshold", gives the subcommand that removes snapshot entries:
`eliminate`.

This document is the hand-over for implementation. Everything marked **verified** was checked on the target
machine on 2026-12-07/08; everything else is design. Read the whole document before writing code, then work
through the milestones in [section 14](#14-milestones) in order.

License: `GPL-3.0-or-later` (the upstream tools it replaces are GPLv3 too). Follow the commit and comment
conventions in [`AGENTS.md`](../AGENTS.md).

## Contents

1. [Goals and non-goals](#1-goals-and-non-goals)
2. [What limen replaces](#2-what-limen-replaces)
3. [Target system](#3-target-system)
4. [Toolchain: Zig 0.17](#4-toolchain-zig-017)
5. [Architecture](#5-architecture)
6. [limine.conf handling](#6-limineconf-handling)
7. [Kernel entries](#7-kernel-entries)
8. [Snapshot entries](#8-snapshot-entries)
9. [Integration: kernel hook and snapper plugin](#9-integration-kernel-hook-and-snapper-plugin)
10. [Command line interface](#10-command-line-interface)
11. [Configuration file](#11-configuration-file)
12. [Safety invariants, errors and locking](#12-safety-invariants-errors-and-locking)
13. [Testing](#13-testing)
14. [Milestones](#14-milestones)
15. [Later](#15-later)
16. [Open questions](#16-open-questions)
17. [Appendix](#17-appendix)

## 1. Goals and non-goals

### Goals

1. **Kernel entries.** After every kernel install or removal, limine.conf lists the installed kernels, newest
   first, exactly as the current `60-limine` kernel hook does. The logic moves into the binary; limen ships a
   thin hook script that only runs it, which replaces the bash script in the user's chezmoi repo.
2. **Bootable snapshots.** When snapper creates a snapshot of `/`, limen stores the kernel and initramfs the
   snapshot needs on the ESP and adds a boot entry that boots the snapshot read-only with a RAM overlay. When
   snapper deletes the snapshot, the entry and any files no other entry needs disappear.
3. **Never break booting.** limine.conf is replaced atomically with a backup, the bootloader binary is replaced
   atomically, the ESP always keeps room for the next kernel install, and nothing on the ESP is changed while
   booted into a snapshot except by an explicit recovery command.
4. **Small and auditable.** One static binary, Zig standard library only, no runtime dependencies (no JVM,
   no shelling out to `snapper`, `b2sum`, `btrfs` or `rsync`). The whole tool should stay in the low thousands
   of lines.
5. **Idempotent.** Every mutating command rebuilds its output from on-disk state, so running it twice changes
   nothing the second time, and a missed trigger is repaired by the next `limen sync`.
6. **Distribution-neutral.** No Void-specific names, paths or defaults in the binary. What differs between
   distributions sits behind small seams with one file per variant (see
   [section 5.5](#55-distribution-specific-parts)), so adding a distribution or mkinitcpio means adding a
   file, not threading conditions through the core. The MVP implements one variant of each seam.

### Non-goals

These upstream features are deliberately left out. Some are listed in [Later](#15-later).

- Parsing and rewriting arbitrary limine.conf content: the upstream config tree parser, machine-id based
  entry targeting, entry sorting, multiple distributions sharing one limine.conf.
- Installing or registering Limine: `limine-install`, `efibootmgr` boot entries, the fallback loader at
  `\EFI\BOOT\BOOTX64.EFI`, NVRAM scanning, adding other EFI loaders to the menu.
- Unified kernel images (UKIs).
- Restore methods beyond copying kernels back (`rsync`, `replace` and `opensuse`/`snapper rollback` upstream).
  The manual `replace` procedure is documented in the [appendix](#175-manual-rollback-replace-method).
- systemd units, the inotify watcher, debouncing, asynchronous runs, desktop notifications, the polkit/sudo
  auth helper, the restore TUI, translations, `/etc/boot/hooks` pre/post hook directories.
- Hashing every file twice to detect RAM faults; limen hashes once while copying and verifies the copy.
- Writable snapshots (upstream `SNAPSHOT_WRITABLE`).
- Systems without limine, without UEFI, or without a FAT ESP (default mount point `/boot`) that holds the
  kernels.
- Kernel layouts other than `vmlinuz-<ver>`/`initramfs-<ver>.img` and initramfs generators other than dracut,
  for now. The seams in [section 5.5](#55-distribution-specific-parts) leave room for them.

## 2. What limen replaces

Both upstream tools are by Zesko, GPLv3, written in Java plus a fair amount of bash, and need a Java runtime.
Upstream code is a reference for concepts and edge cases, not a template: limen's architecture is
intentionally different.

| Upstream | Size | What limen takes from it |
|---|---|---|
| [limine-entry-tool](https://gitlab.com/Zesko/limine-entry-tool) (commit `5e6be0c`, 2026-11-15) | ~3,600 lines Java, ~2,100 lines shell | Kernel entries, BLAKE2 verification hashes on paths, limine.conf backup before writes, copying the EFI binary from the limine package. |
| [limine-snapper-sync](https://gitlab.com/Zesko/limine-snapper-sync) (commit `f9fc658`, 2026-11-28) | ~6,060 lines Java, ~1,000 lines shell | Snapshot entries, kernel/initramfs store on the ESP with deduplication by hash, space limit, the snapper plugin actions, booting snapshots with an overlay, restoring kernels. |

Files worth reading, relative to each repository root:

**limine-snapper-sync**

- `install/arch-linux/usr/lib/snapper/plugins/10-limine-snapper-sync`: the snapper plugin. Maps
  `create-snapshot-post`, `delete-snapshot-post`, `modify-snapshot-post` and `set-default-snapshot-pre` to
  sync actions and skips "writable copy of #N" snapshots. limen keeps the action mapping and drops the
  `systemd-run`/`setsid` backgrounding, which exists only because upstream v1 called the snapper CLI from
  inside the plugin.
- `install/arch-linux/etc/limine-snapper-sync.conf`: the configuration surface, with long comments that
  explain each concept. limen's equivalents: `LIMIT_USAGE_PERCENT` becomes `reserve`, `MAX_SNAPSHOT_ENTRIES`
  becomes `max_entries`, `SNAPSHOT_KERNEL_PARAMETERS+` becomes `snapshot_cmdline_append`, and
  `ROOT_SNAPSHOTS_PATH` is derived from `/proc/self/mountinfo`.
- `src/main/java/org/limine/snapper/processes/SnapshotManager.java`: the core sync logic (adding, removing,
  limits).
- `src/main/java/org/limine/snapper/objects/Hash.java`: deduplication hashes (sha1, sha256, blake3 or xxhash,
  computed by external tools). limen uses BLAKE2b-512 from the Zig standard library for deduplication and
  limine's boot-time verification at once.
- `src/main/java/org/limine/snapper/processes/Utility.java` (around line 971): the free-space check before
  copying files.
- `src/main/java/org/limine/snapper/formats/json1/*`: the `snapshots.json` manifest stored in
  `<boot>/<machine-id>/limine_history/`. limen uses one small text record per snapshot instead.
- `install/arch-linux/usr/bin/limine-snapper-restore`: the restore methods.
- `install/arch-linux/usr/lib/limine/limine-mutex`: an `flock` on `/run/lock/boot-partition.lock` shared by
  all their tools. limen does the same with its own lock.
- `install/arch-linux/usr/lib/systemd/system/snapper-cleanup.service.d/limine-snapper-override.conf`: runs a
  sync after snapper's cleanup. limen's plugin handles every delete instead.

**limine-entry-tool**

- `install/arch-linux/limine-entry-tool/etc/limine-entry-tool.conf`: `ENABLE_VERIFICATION` (BLAKE2 hashes on
  paths), `CONFIG_BACKUP_THRESHOLD` (limine.conf.old), `ENABLE_ENROLL_LIMINE_CONFIG` (config enrollment, see
  [Later](#15-later)), `KERNEL_CMDLINE[...]`.
- `install/arch-linux/limine-dracut-support/usr/lib/dracut/modules.d/91btrfs-snapshot-overlay/`: upstream's
  own dracut module that puts an overlay on a read-only snapshot root. limen does not need it: dracut 112's
  built-in `overlayfs` module does the same when the kernel command line has `rd.overlay=1` (**verified**, see
  [appendix 17.4](#174-step-0-booting-a-snapshot-by-hand-verified)).
- `install/arch-linux/limine-entry-tool/usr/bin/limine-enroll-config` and `limine-reset-enroll`: the
  enrollment flow, for later.
- `src/main/java/org/limine/entry/tool/processes/LimineWriter.java` and `MacroReplacer.java`: the full-tree
  rewrite approach that limen avoids with marker blocks.

The kernel hook whose logic limen takes over lives in the user's chezmoi repo at
`~/.local/share/chezmoi/system/etc/kernel.d/post-install/executable_60-limine` (installed as
`/etc/kernel.d/post-install/60-limine`, with a `post-remove/60-limine` symlink to it). It is ~90 lines of bash
and the behavior limen's kernel entries must reproduce; read it.

## 3. Target system

The facts below are **verified** on the target machine. Design for them, but avoid hardcoding anything that
can be derived (UUIDs, subvolume names, paths) so the tool also works on other systems.

- **OS:** Void Linux, glibc, x86_64, runit (no systemd), `xbps`. `/etc/os-release` has
  `PRETTY_NAME="Void Linux"`. Time zone `/etc/localtime` → `Asia/Tokyo`.
- **Kernel packages:** `linux6.18` (currently `6.18.67_1`). Each installs `/boot/vmlinuz-<ver>`,
  `/boot/config-<ver>` and `/usr/lib/modules/<ver>/`. The package owns `modules.builtin` and `modules.dep` in
  that directory. Leftover module directories without a kernel exist (`6.18.25_1`, `6.18.26_1` hold only
  `build` and DKMS output in `kernel/`), so a module directory alone does not mean a kernel is installed;
  `modules.builtin` does.
- **Kernel hooks:** xbps runs `/etc/kernel.d/{pre,post}-{install,remove}/*` in lexical order via
  `/usr/libexec/xbps-triggers/kernel-hooks`, with `$1` = package name, `$2` = version, environment
  `ROOTDIR=.` and the working directory set to the target root. `vkpurge` runs the remove hooks too. Current
  post-install hooks: `10-dkms`, `20-initramfs` (dracut), `50-bootsize` (linux-base, warns when free space on
  `/boot` is at most 2 × the largest vmlinuz + initramfs), `50-efibootmgr` (inactive), `60-limine`.
  Post-remove: `20-initramfs` (deletes the initramfs), `50-efibootmgr`, `60-limine`.
  Kernel packages are `preserve`: `xbps-remove` leaves `/boot/vmlinuz-<ver>`, `/boot/config-<ver>` and
  `/usr/lib/modules/<ver>/` on disk, and only dracut's hook deletes the initramfs. `vkpurge rm <ver>` (from
  `base-files`) removes those files and then runs the post-remove hooks.
- **initramfs:** dracut 112, host-only. The initramfs is ~116 MiB, the vmlinuz ~15 MiB. dracut bakes the
  root mount into `etc/cmdline.d/20-root-dev.conf` inside the image:
  `root=UUID=… rootfstype=btrfs rootflags=rw,noatime,compress=zstd:3,ssd,discard=async,space_cache=v2,subvolid=256,subvol=/@,subvol=@`.
  See [section 8.6](#86-snapshot-command-line) for why this matters.
- **ESP:** `/dev/nvme1n1p1`, FAT32, 4 GiB (resized from 1 GiB on 2026-12-07), mounted at `/boot`, holds the
  kernels and initramfs directly. NVRAM `Boot0001` "Void Linux" → `\EFI\limine\BOOTX64.EFI`. There is no
  fallback loader in `\EFI\BOOT\`, so a broken `BOOTX64.EFI` makes the machine unbootable without a USB stick.
- **Limine:** package `limine-12.11.3_1`. Config at `/boot/EFI/limine/limine.conf`, EFI binary copied there
  from `/usr/share/limine/BOOTX64.EFI`. Documentation is installed at `/usr/share/doc/limine/CONFIG.md`
  (config syntax, paths, hashes, macros) and `USAGE.md` (Secure Boot, `limine enroll-config`).
- **btrfs layout (flat):** `/dev/nvme1n1p3`, fs UUID `c3045f5e-0676-408b-a5f5-293f7803b1d8`, subvolumes `@`
  → `/` (subvolid 256), `@home` → `/home`, `@snapshots` → `/.snapshots`, `@varlog` → `/var/log`, all
  top-level. Snapper snapshot N lives at subvolume `/@snapshots/N/snapshot`, metadata at
  `/.snapshots/N/info.xml` (world-readable).
- **snapper:** `snapper-0.13.1_3`, one config `root` (`SNAPPER_CONFIGS="root"` in `/etc/conf.d/snapper`).
  `/etc/snapper/configs/root` is root-only, but `snapper -c root get-config` works as the user because
  `ALLOW_GROUPS=wheel`. The runit service `snapperd` is enabled, and `snooze-hourly` runs the package's
  `/etc/cron.hourly/snapper`, which creates a timeline snapshot when `TIMELINE_CREATE=yes` and runs the
  number, timeline and empty-pre-post cleanups. Snapper has not really been set up yet: `TIMELINE_CREATE=no`.
  The only snapshots are 1 ("Plain Niri", 2026-01-31, has modules for kernel 6.12.67_1) and 2 ("Stable
  v1.0.0", 2026-02-07, kernel 6.12.68_1), both made by hand by uid 1000 through snapperd, with cleanup
  algorithm `timeline`. `/usr/lib/snapper/plugins/` does not exist yet. The planned setup is in
  [appendix 17.6](#176-snapper-setup-on-the-target-system).
- **Current limine.conf** (written by 60-limine):

  ```
  timeout: 3

  ${VOID_CMDLINE}=root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@ rw loglevel=4

  # BEGIN 60-limine
  # written by /etc/kernel.d/post-install/60-limine, edits are overwritten
  /Void Linux
      comment: kernel 6.18.67_1
      protocol: linux
      path: boot():/vmlinuz-6.18.67_1
      module_path: boot():/initramfs-6.18.67_1.img
      cmdline: ${VOID_CMDLINE}
  # END 60-limine

  /Windows
      protocol: efi
      path: uuid(d0727da1-f3df-460e-9088-1b7c5703aa49):/EFI/Microsoft/Boot/bootmgfw.efi
  ```

- **System config** is managed with chezmoi from `~/.local/share/chezmoi/system/` (applied as root with an
  `sdot` alias). limen's shipped hook files will be installed from there (see
  [section 9.4](#94-installation)).

## 4. Toolchain: Zig 0.17

The installed compiler is **Zig 0.17.1** (Void package `zig-0.17_1`, `zig env` reports
`std_dir = /usr/lib/zig/0.17/lib/zig/std`). The standard library changed substantially in 0.15 and 0.16, and
most Zig code and documentation on the internet, and in model training data, is for older versions. **Only
use documentation for 0.17**:

- Language reference: <https://ziglang.org/documentation/0.17.1/>, also installed at
  `/usr/lib/zig/0.17/doc/langref.html`.
- Standard library docs: <https://ziglang.org/documentation/0.17.1/std/>, or run `zig std` for a local copy.
- Release notes: <https://ziglang.org/download/0.17.0/release-notes.html> (read the standard library section
  before writing I/O code).
- The standard library source at `/usr/lib/zig/0.17/lib/zig/std/` is the final authority. When the docs, an
  example or your memory disagree with it, the source wins. Check the signature of every std function before
  using it.
- The `zig init` template at `/usr/lib/zig/0.17/lib/zig/init/` shows the current `build.zig` and
  `build.zig.zon` shape. Generate the project files with `zig init` rather than writing `build.zig.zon` by
  hand (it needs a generated `.fingerprint`).

Never use <https://ziglang.org/documentation/master/>, and don't trust snippets from 0.11 to 0.15.

### 4.1 Standard library pointers (verified against the 0.17.1 source)

| Need | 0.17 API | Notes |
|---|---|---|
| Entry point | `pub fn main(init: std.process.Init) !void` | `init.gpa`, `init.arena` (process lifetime), `init.io`, `init.environ_map`, `init.minimal.args` (`std.process.Args`, iterate with `.iterate()` or `Args.Iterator`). See `std/process.zig` and `std/start.zig`. |
| Files and directories | `std.Io.Dir`, `std.Io.File` | `std.fs` now only holds `std.fs.path` and constants. Every operation takes the `io: std.Io` value, e.g. `dir.openFile(io, sub_path, .{})`, `Dir.cwd()`, `dir.iterate()`, `dir.readFileAlloc(...)`, `dir.statFile(...)`, `dir.deleteFile(...)`, `dir.rename(...)`, `dir.copyFile(...)`, `dir.updateFile(...)`. |
| Atomic replace | `dir.createFileAtomic(io, sub_path, .{ .replace = true })` → `std.Io.File.Atomic`, then `.replace(io)` and always `.deinit(io)` | Writes a temporary file in the same directory and renames it over the target. Use for limine.conf, records, store files and `BOOTX64.EFI`. `replace` renames **without syncing**: call `af.file.sync(io)` before it. |
| Directory sync | none | There is no `Dir.sync`. Sync a directory through its handle: `(std.Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }).sync(io)`. Needed after every rename on the ESP. |
| Reading and writing | `file.reader(io, &buffer)`, `file.writer(io, &buffer)` → `std.Io.Reader` / `std.Io.Writer` | The caller provides the buffer; flush writers before closing. |
| Locking | `file.lock(io, .exclusive)`, `file.tryLock(io, .exclusive)` | `flock`-style; see `std.Io.File.Lock`. |
| BLAKE2b-512 | `std.crypto.hash.blake2.Blake2b512` | Streaming `init`/`update`/`final`. Hex via `std.fmt.bytesToHex(digest, .lower)`. |
| Time zones | `std.tz.Tz.parse(allocator, reader)` | Parses TZif, for `/etc/localtime`. |
| Free space | none | There is no `statfs` wrapper. Use `std.os.linux.syscall2(.statfs, …)` with a local `extern struct` that matches the kernel's x86_64 `struct statfs`, isolated in one small function. |
| XML | none | Write the small extractor described in [section 8.3](#83-snapshot-metadata). |
| Tests | `test "…" { … }` blocks, `std.testing` | `zig build test`. |

### 4.2 Dependency policy

Zig and its standard library only. **No `zig fetch` dependencies** and no C libraries (do not link libc)
unless the user agrees to it in advance. Ask before adding one, explaining what it would replace. The
binary must build static by default (`zig build` for the native Linux target without libc does this).

### 4.3 Build

- `build.zig.zon`: `.name = .limen`, `.minimum_zig_version = "0.17.1"`, no dependencies.
- `zig build` builds `zig-out/bin/limen`. Release builds use `-Doptimize=ReleaseSafe` (keeps bounds and
  overflow checks; size and speed don't matter here).
- `zig build test` runs all unit and golden tests.
- `zig build install --prefix /usr/local` installs the binary to `/usr/local/bin/limen`. The files in `dist/`
  are installed separately (see [section 9.4](#94-installation)).

## 5. Architecture

### 5.1 One binary, runtime detection

There is no compile-time switch for snapshot support: limen does not link libsnapper or libbtrfs, it reads
plain files. Snapshot support turns on at runtime when it applies (see
[section 8.1](#81-when-snapshot-support-is-active)), so the same binary works on ext4 or btrfs-without-snapper
installs and only manages kernel entries there.

### 5.2 Rebuild from state

limen never edits entries in place. Every mutating command:

1. takes the lock (see [section 12.3](#123-locking)),
2. **reads state**: the kernels on the ESP, the records of stored snapshots, snapper's snapshot metadata,
   `/proc/self/mountinfo`, `/proc/cmdline`, limine.conf and the config file,
3. **plans** a list of actions as plain data: files to copy into the store, records to write or delete, the
   complete new limine.conf text, store files to delete,
4. **executes** the plan in a safe order (see [section 12.1](#121-safety-invariants)), or prints it with
   `--dry-run`.

Steps 2 and 3 are pure functions over in-memory data (byte slices and small structs). All filesystem access
sits in thin readers and the executor. This keeps the logic testable with fixtures and golden files, with no
root privileges or real ESP needed.

### 5.3 State on the ESP

limen owns `<esp>/limen/` and nothing else on the ESP, apart from the marker blocks in limine.conf,
`BOOT*.EFI` next to limine.conf, and (only in `restore-kernels`) kernel files in the ESP root.

```
/boot/limen/
  store/<32 hex>    content-addressed copies of vmlinuz and initramfs files
  records/<N>       one small text file per snapshot that has a boot entry
```

- **Store files** are named after the first 32 hex characters (128 bits) of the file's BLAKE2b-512 digest.
  The full 128-character digest is kept in the record and appended to the path in limine.conf. Identical
  files are stored once, no matter how many snapshots use them, so the store only grows when a snapshot is
  taken after the kernel or initramfs changed.
- **Records** say which files snapshot N boots with:

  ```
  limen 1
  kernel 6.18.67_1
  vmlinuz <128 hex digest>
  initramfs <128 hex digest>
  ```

  `limen 1` is a format version. A record with an unknown version or a malformed line is an error, not
  something to skip silently. Snapshot titles, dates and descriptions are not stored; they are read from
  snapper's metadata at render time, so a changed description shows up at the next sync.

There is no JSON manifest, no machine-id directory and no cache: the record directory is the manifest, and
anything else is derived.

### 5.4 Source layout

A suggested layout. Keep pure logic and I/O in separate files.

```
build.zig, build.zig.zon
src/main.zig          argument parsing, command dispatch, exit codes
src/config.zig        /etc/limen.conf parsing and defaults (pure)
src/limine_conf.zig   marker blocks, macro lookup, block replacement (pure)
src/version.zig       version ordering equivalent to sort -V (pure)
src/kernels.zig       kernel block rendering from a list of kernels (pure)
src/layout.zig        kernel layout seam: the interface and the variant switch (section 5.5)
src/layout/versioned.zig   vmlinuz-<ver> / initramfs-<ver>.img / modules/<ver> (pure)
src/initramfs.zig     initramfs generator seam: the interface and the variant switch (section 5.5)
src/initramfs/dracut.zig   overlay kernel parameters for dracut (pure)
src/cmdline.zig       kernel command line tokenizing and rootflags rewriting (pure)
src/mountinfo.zig     /proc/self/mountinfo parsing, snapshot subvolume path, booted snapshot (pure)
src/snapper.zig       info.xml extraction (pure)
src/record.zig        record parsing and formatting (pure)
src/snapshots.zig     capture/prune/gc planning and snapshot block rendering (pure)
src/plan.zig          the action list and the executor (I/O)
src/esp.zig           ESP and limine.conf discovery, statfs, store copy with hashing (I/O)
src/state.zig         reading everything the planner needs (I/O)
src/time.zig          UTC parsing, local time via std.tz
dist/                 hook scripts, snapper plugin, example config, dracut snippet (section 9.4)
testdata/             fixtures and golden files
```

### 5.5 Distribution-specific parts

The core (limine.conf blocks, store, records, planning, executor, the kernel command line rewrite) knows
nothing about any distribution or initramfs generator. What differs between them sits behind two seams. Each
seam is one small file that defines the interface and the only `switch` over its variants, plus a directory
with one file per variant. The core calls the interface and never branches on a variant, so someone adding a
distribution only reads the seam file and writes a new variant file.

| Seam | What it answers | MVP variant | Natural next variants |
|---|---|---|---|
| Kernel layout (`src/layout.zig`) | From the list of file names in the ESP root and a way to ask whether a root has a module directory: which kernels are installed, with each one's version, vmlinuz name and initramfs name (optional), and whether a given root (live or snapshot) has its modules. | `versioned` (`src/layout/versioned.zig`): `vmlinuz-<ver>`, `initramfs-<ver>.img`, `<root>/usr/lib/modules/<ver>/modules.builtin`. Void and Fedora name their files this way. | Debian (`initrd.img-<ver>`), Arch (`vmlinuz-<pkgbase>`, version from `/usr/lib/modules/*/pkgbase`). |
| Initramfs generator (`src/initramfs.zig`) | The kernel parameters that make the initramfs mount the snapshot root read-only with a RAM overlay (appended to snapshot entries, [section 8.6](#86-snapshot-command-line)). | `dracut` (`src/initramfs/dracut.zig`): `rd.overlay=1`. | mkinitcpio (needs an overlay hook; the next one to add). |

Variants are pure: they get file names and lookups from the readers and return plain data, so each has its
own unit tests. In the MVP each seam has a single variant, selected in its seam file; there is no config key
to choose one yet. When a second variant arrives, add a config key (or detection) in the seam file, not in
the core.

Integration files in `dist/` are grouped the same way: by distribution or tool, never mixed (see
[section 9.4](#94-installation)).

## 6. limine.conf handling

### 6.1 Finding it

Relative to the ESP (default `/boot`), the first existing file of `EFI/limine/limine.conf`,
`EFI/BOOT/limine.conf`, `limine/limine.conf`, `limine.conf` (the same order as the current hook; Limine's own
search order is in CONFIG.md, "Location of the config file"). The `limine_conf` config key overrides the
search. If none exists the system does not boot with limine: hook entry points exit 0 silently, interactive
commands fail.

### 6.2 What limen reads and writes

limen does **not** parse limine.conf. It only looks at three things, by exact line match (trailing
whitespace ignored):

```
# BEGIN limen kernels
# END limen kernels
# BEGIN limen snapshots
# END limen snapshots
```

and the line that defines the command line macro, `${CMDLINE}=…` (macro name configurable). Each marker
must appear at most once, each BEGIN before its END, and the blocks must not overlap. The kernels block is
required. The snapshots block is required when snapshot support is active and optional otherwise. Everything
outside the blocks is copied through byte for byte, so the user keeps full control of global options, other
entries (Windows) and their order.

The macro line must exist exactly once, with a non-empty value (limine expands an undefined or empty macro to
an empty string, which would boot without `root=`). Its value is the base command line for kernel entries
(used by reference, `${CMDLINE}`) and for snapshot entries (expanded and rewritten, see [section
8.6](#86-snapshot-command-line)).

When neither kernels marker is present, `sync` and `kernel-hook` fail with a message that names `limen init`
and shows the lines it would add. `limen init [--cmdline VALUE]` adds the macro line (if missing) and the
two kernels markers right before the first menu entry (comment lines directly above that entry stay with it,
so the lines go above them), or at the end of the file; when only the macro is missing it goes directly
above `# BEGIN limen kernels`. The rest stays byte for byte; see the [limen init design](superpowers/specs/2026-12-08-limen-init-design.md).

The blocks hold only entries, with no header comment: the marker lines already say who owns them.
Indentation inside entries is 4 spaces. Line endings are LF.

### 6.3 Writing

1. Build the complete new text. If it equals the current text byte for byte, write nothing. This matters for
   wear on the ESP and, later, for config enrollment.
2. Copy the current file to `limine.conf.old` (overwrite; one generation is enough).
3. Write the new text with `createFileAtomic` in the same directory and `replace` it over limine.conf.
4. Sync the file and the directory.

If anything fails before step 3 completes, limine.conf is unchanged and limen says so.

### 6.4 EFI binary

As the current hook does: for every `BOOT*.EFI` next to limine.conf, if `/usr/share/limine/<same name>`
exists and differs, replace it atomically (temporary file in the same directory, then rename) and report it.
This runs on every `sync` (config `update_efi = yes`, the default). Without a fallback loader, a half-written
`BOOTX64.EFI` would leave the machine unbootable, so the atomic replace is not optional.

## 7. Kernel entries

This is the behavior of today's `60-limine` hook, which the kernels block must reproduce.

- **Discovery** (the kernel layout seam, [section 5.5](#55-distribution-specific-parts); described here for
  the MVP's `versioned` variant): every `<esp>/vmlinuz-<ver>` file whose version also has
  `<root>/usr/lib/modules/<ver>/modules.builtin` (a vmlinuz without modules is skipped with a warning; this
  is stricter than `60-limine`, which lists every vmlinuz). The initramfs `<esp>/initramfs-<ver>.img` is
  optional; without it, the entry has no `module_path`.
- **Order:** newest first by version comparison equivalent to `sort -V`: split into runs of digits and
  non-digits, compare digit runs numerically and the rest bytewise. Test at least `6.18.9_1 < 6.18.10_1`,
  `6.18.67_1 < 6.18.67_2`, `6.12.60_1 < 6.18.1_1`.
- **No kernels:** error, leave limine.conf unchanged (an empty block would leave nothing to boot).
- **Rendering:** the newest kernel is a top-level entry titled with `title` (default: `PRETTY_NAME` from
  `/etc/os-release`, "Void Linux"). Older kernels go into a directory `<title> (older kernels)`, one
  sub-entry per version. Live kernel paths never get a `#hash` suffix: `dracut -f` or
  `xbps-reconfigure -f` regenerates the initramfs in place, and a stale hash would make limine refuse to boot
  it (`hash_mismatch_panic` defaults to yes).

```
# BEGIN limen kernels
/Void Linux
    comment: kernel 6.18.67_1
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: ${CMDLINE}
/Void Linux (older kernels)
//6.18.66_1
    protocol: linux
    path: boot():/vmlinuz-6.18.66_1
    module_path: boot():/initramfs-6.18.66_1.img
    cmdline: ${CMDLINE}
# END limen kernels
```

`boot():` is the partition that holds limine.conf, i.e. the ESP root.

**Warning check:** if the macro value has no `rootflags=` with a `subvol=` (or `subvolid=`) while `/` is
btrfs, warn. The host-only initramfs bakes in `subvolid=256`, which goes stale after a rollback (see
[appendix 17.5](#175-manual-rollback-replace-method)), and only a `rootflags=` on the command line overrides
it.

## 8. Snapshot entries

### 8.1 When snapshot support is active

With `snapshots = auto` (the default), snapshot support is active when all of these hold:

- the root is the running system (`--root` resolves to `/`),
- `snapshots_dir` (default `/.snapshots`) is on btrfs according to `/proc/self/mountinfo`,
- in normal mode, `/` is on the same btrfs filesystem (same `major:minor` in mountinfo).

`snapshots = off` disables it. Then the snapshots block, if present, is rendered empty (the marker lines
only).

### 8.2 Snapshot subvolume paths

Derive the btrfs path of snapshot N from `/proc/self/mountinfo` instead of hardcoding `@snapshots`. Find the
mount whose mount point is the longest prefix of `snapshots_dir`, take its root field (field 4) and append the
rest of the path:

- flat layout (this system): `/.snapshots` is its own mount with root `/@snapshots`, so snapshot N is
  `/@snapshots/N/snapshot`;
- nested layout: `/.snapshots` sits inside the `/` mount with root `/@`, so it is `/@/.snapshots/N/snapshot`.

Real lines from the target system (normal boot) for fixtures:

```
28 1 0:26 /@ / rw,noatime - btrfs /dev/nvme1n1p3 rw,compress=zstd:3,ssd,discard=async,space_cache=v2,subvolid=256,subvol=/@
33 28 259:6 / /boot rw,relatime - vfat /dev/nvme1n1p1 rw,fmask=0022,dmask=0022,codepage=437,iocharset=iso8859-1,shortname=mixed,utf8,errors=remount-ro
35 28 0:26 /@snapshots /.snapshots rw,noatime - btrfs /dev/nvme1n1p3 rw,compress=zstd:3,ssd,discard=async,space_cache=v2,subvolid=259,subvol=/@snapshots
```

Mount points in mountinfo escape space, tab, newline and backslash as octal (`\040`); decode them.

### 8.3 Snapshot metadata

snapper writes `<snapshots_dir>/N/info.xml`, world-readable, for example:

```xml
<?xml version="1.0"?>
<snapshot>
  <type>single</type>
  <num>2</num>
  <date>2026-02-07 13:55:10</date>
  <uid>1000</uid>
  <description>Stable v1.0.0</description>
  <cleanup>timeline</cleanup>
</snapshot>
```

`type` is `single`, `pre` or `post` (`post` snapshots also have `<pre_num>`), `description`, `cleanup` and
`userdata` are optional. `date` is UTC. There is no XML parser in std. Write a small extractor for the
top-level elements `num`, `type`, `date`, `description` and `pre_num`, which decodes the five predefined
entities and numeric character references, and ignores `userdata`. Invalid or missing `num`/`date` makes the
snapshot invalid (warn, no entry).

Do not call the snapper CLI or D-Bus. The snapper man page says plugins must not use snapper, and reading the
files directly means no deadlocks, no asynchronous runs and no debouncing (the reasons upstream needs
`systemd-run`).

### 8.4 Capture

`capture N` (from the plugin on `create-snapshot-post`, or by hand):

1. Read `<snapshots_dir>/N/info.xml`. It must exist and be valid. If its type is listed in `skip_types`, stop
   without an error (the plugin path) or with a message saying why (interactive).
2. Pick the kernel: the newest version that has `<esp>/vmlinuz-<ver>`, `<esp>/initramfs-<ver>.img` **and**
   `<snapshots_dir>/N/snapshot/usr/lib/modules/<ver>/modules.builtin`. The modules check runs against the
   snapshot, not the live root, which also makes capturing an older existing snapshot by hand safe. Snapshot 2
   on the target system, for example, only has modules for 6.12.68_1 and must be refused.
3. Hash both source files with BLAKE2b-512, reading only. If `store/<prefix>` already exists with the same
   size, nothing is written to the store. This is the common case (an hourly timeline snapshot with an
   unchanged kernel) and must stay cheap and quiet. Otherwise copy the file to a temporary file in `store/`
   while hashing it again, sync it, read the copy back and hash it, and rename it into place only when all
   three digests match. A mismatch (including a source that changed between the two reads, e.g. dracut still
   writing it) deletes the copy and fails.
4. Write `records/N` atomically.
5. Run the rest of `sync` (render, prune, gc).

If a record for N already exists, capture does nothing unless `--force` is given (re-capturing an old
snapshot with today's initramfs is a deliberate act).

The initramfs comes from the ESP, not from the snapshot, so it must contain the overlay module: limen ships a
dracut snippet that adds it (`dist/dracut/limen.conf`, see [section 9.4](#94-installation)).

### 8.5 Space guard and pruning

The ESP must always keep room to install the next kernel. Upstream's percentage limit
(`LIMIT_USAGE_PERCENT=85`) is wrong for small ESPs (on a 1 GiB ESP it leaves ~150 MiB for a 131 MiB kernel
pair plus dracut's temporary output), so limen reserves an absolute amount:

- `reserve = auto` (default): 2 × (largest `vmlinuz-*` + largest `initramfs-*.img` in the ESP root). This
  matches linux-base's `50-bootsize` warning threshold, so the warning stays quiet. With today's files that is
  ~262 MiB of 4 GiB.
- `reserve = <MiB>` sets it explicitly.

Planning, in this order:

1. Drop records whose snapshot no longer exists (no `info.xml`).
2. If more than `max_entries` records remain (default 10, `0` = no limit), drop the oldest (lowest snapshot
   number) until the limit holds.
3. Free space after the plan = current free space (statfs `f_bavail × f_bsize`) − bytes of new store files +
   bytes of store files that become unreferenced. While that is below `reserve` and records remain, drop the
   oldest record. If the record being captured would itself be dropped, capture fails with an error that says
   how much space is missing; the snapshot exists but gets no entry.
4. `sync` (for example after a kernel install made the ESP fuller) prunes the same way.

Dropping a record never touches the snapshot itself; it only removes the boot entry. Every dropped record is
reported on stdout.

### 8.6 Snapshot command line

Limine macros are plain text substitution, so the snapshot command line is computed by limen and written out
literally. Start from the value of the `${CMDLINE}` macro and:

1. tokenize on spaces, keeping double-quoted parts together (`acpi_osi="Windows 2020"` is one token),
2. in the last `rootflags=` token, remove every `subvol=` and `subvolid=` option and append
   `subvol=<snapshot N path>`, keeping the other options; if there is no `rootflags=` token, append
   `rootflags=subvol=<snapshot N path>`,
3. append the initramfs generator's overlay parameters (dracut: `rd.overlay=1`, see
   [section 5.5](#55-distribution-specific-parts)), then each token of `snapshot_cmdline_append` (default
   empty), skipping tokens that are already present.

For this system: `root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@snapshots/4/snapshot rw loglevel=4 rd.overlay=1`.

Why a full `rootflags=` is mandatory (**verified** in dracut 112): the host-only initramfs contains
`rootflags=…,subvolid=256,subvol=/@,subvol=@` in `etc/cmdline.d/20-root-dev.conf`. dracut's `getarg`
concatenates `/etc/cmdline.d/*.conf` before `/proc/cmdline` and returns the **last** match, so a `rootflags=`
on the kernel command line replaces the baked value completely. When `rootflags` is given, dracut's
`74rootfs-block/mount-root.sh` also skips merging the options from the root's fstab. Never emit `subvolid=`:
with `subvol=` pointing at a snapshot, it would mismatch and the mount would fail.

`rd.overlay=1` makes dracut's `overlayfs` module (in `/usr/lib/dracut/modules.d/70overlayfs/`) bind-mount the
read-only snapshot at `/run/rootfsbase` and mount an overlay with a tmpfs upper layer as `/`. Without the
module in the initramfs, the argument is ignored and the system boots with a read-only root where most
services fail.

### 8.7 Rendering the snapshots block

Entries are sorted newest first (highest snapshot number). The titles show the snapshot number, the local time
(from `<date>` UTC, converted with `/etc/localtime`; fall back to UTC with a `UTC` suffix) and the description,
or the type when there is no description. Titles are sanitized: control characters become spaces, and the
description is cut to 60 characters. Store paths carry the full digest as limine's verification hash.

```
# BEGIN limen snapshots
/Void Linux snapshots
    comment: read-only root with a RAM overlay, changes are lost at reboot
//4  2026-12-08 11:37  before nvidia update
    comment: snapper snapshot 4 (single), kernel 6.18.67_1
    protocol: linux
    path: boot():/limen/store/0f3a…(32 hex)#0f3a…(128 hex)
    module_path: boot():/limen/store/9c41…(32 hex)#9c41…(128 hex)
    cmdline: root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@snapshots/4/snapshot rw loglevel=4 rd.overlay=1
# END limen snapshots
```

With no records, the block holds only its marker lines: a limine directory needs at least one sub-entry.

The hash suffix is BLAKE2b-512 in lowercase hex, the same output as `b2sum`. CONFIG.md ("Paths") documents the
suffix; M2 must confirm on hardware that limine accepts limen's digests and the long path lines (see
[section 14](#14-milestones)).

### 8.8 Booted into a snapshot

limen is in **snapshot mode** when the `subvol=` in the last `rootflags=` of `/proc/cmdline` (leading `/`
normalized) matches `<snapshot subvolume prefix>/<N>/snapshot`. As a second signal, `/` is an `overlay` mount
in mountinfo.

In snapshot mode, the ESP and limine.conf belong to the live system, and `/` is a temporary copy of an old
one. So `sync`, `capture` and `eliminate` refuse (exit 1 interactively; exit 0 with a warning from the hook
and plugin entry points, so a package install inside the snapshot boot doesn't fail). `list` and
`restore-kernels` work, and `list` shows which snapshot is booted.

### 8.9 Restoring kernels

`restore-kernels N` is the recovery step for a rollback to snapshot N, where `/` will contain N's modules but
the ESP has newer kernels. It:

1. reads `records/N`,
2. copies the store files back to `<esp>/vmlinuz-<ver>` and `<esp>/initramfs-<ver>.img`: skip if identical,
   copy if absent, fail if a different file with that name exists unless `--force`,
3. renders the kernels block against N's module directory
   (`<snapshots_dir>/N/snapshot/usr/lib/modules`) instead of the live root's, so the default entry boots a
   kernel that the rolled-back root has modules for,
4. writes limine.conf.

It is allowed in snapshot mode, which is where it is normally run (see
[appendix 17.5](#175-manual-rollback-replace-method)).

## 9. Integration: kernel hook and snapper plugin

### 9.1 Kernel hook

`dist/void/kernel.d/post-install/60-limen` (post-remove: a symlink with the same name pointing at it). The hook
logic is in the binary; this script only runs it:

```sh
#!/bin/sh
# Keeps limine.conf in sync with the installed kernels.
for limen in /usr/local/bin/limen /usr/bin/limen; do
  [ -x "$limen" ] && exec "$limen" --root "${ROOTDIR:-/}" kernel-hook "$@"
done
exit 0
```

It looks for limen at fixed paths, since the hook's caller controls `PATH`: first `/usr/local/bin`, where a local
build or a release archive puts it, then `/usr/bin`, where a distribution package does.
The `60-` prefix orders it after `20-initramfs` (dracut) and `50-bootsize`. `kernel-hook` is `sync`, with the
lenient exit codes of an integration entry point: exit 0 when there is no limine.conf (another boot loader, or
an image build chroot) and in snapshot mode. `ROOTDIR` is `.` and the working directory is the target root, so
`--root .` resolves to `/` on a normal update and snapshot support stays on.

`kernel-hook` accepts and ignores any arguments: xbps passes the package name and version, other
distributions' hook mechanisms pass other things, and limen rebuilds from state either way. Only the script
in `dist/void/` is Void-specific; another distribution gets its own directory next to it.

### 9.2 snapper plugin

`dist/snapper/plugins/50-limen` (snapper requires the name to start with a digit, runs plugins in
alphabetical order, and treats a non-zero exit as an error of the snapper command):

```sh
#!/bin/sh
# Keeps limine's snapshot entries in sync with snapper.
for limen in /usr/local/bin/limen /usr/bin/limen; do
  [ -x "$limen" ] && exec "$limen" snapper-plugin "$@"
done
exit 0
```

The arguments are `<action> <subvolume> <fstype> [<number>…]` (snapper(8), section PLUGINS). limen acts only
when `subvolume` equals `snapper_subvolume` (default `/`) and `fstype` is `btrfs`:

| Action | limen does |
|---|---|
| `create-snapshot-post / btrfs N` | `capture N` (nothing for a type in `skip_types`) |
| `delete-snapshot-post / btrfs N` | `eliminate N` |
| `modify-snapshot-post / btrfs N` | `sync` (description may have changed) |
| anything else | nothing, exit 0 |

Exit codes: 0 when the action does not apply (other config, other action, snapshot support off, snapshot
mode, not running as root); 1 on a real failure (ESP full, I/O error), so `snapper create` reports it. Capture
copies ~130 MiB when the kernel changed and nothing otherwise. That is fast enough to run synchronously inside
snapper; there is no need to background it.

The man page says it is undefined whether plugins run in the snapper client or in snapperd. The existing
snapshots were created by uid 1000 through snapperd (D-Bus). M2 must verify which process runs the plugin and
as which user.

### 9.3 Logging

Hook and plugin output is easy to miss (xbps prints it; snapperd does not). Every mutating run appends one
line to `/var/log/limen.log` (timestamp, command, outcome, e.g. "captured 4 (kernel 6.18.67_1, 0 new bytes)",
"dropped 1, 2", "limine.conf unchanged"). Warnings and errors also go to stderr. `/var/log` is its own
subvolume here, so the log also survives a snapshot boot.

### 9.4 Installation

`dist/` holds every non-binary file, grouped by distribution or tool:

```
dist/void/kernel.d/post-install/60-limen       → /etc/kernel.d/post-install/60-limen
dist/void/kernel.d/post-remove/60-limen -> ../post-install/60-limen
dist/snapper/plugins/50-limen                  → /usr/lib/snapper/plugins/50-limen
dist/dracut/limen.conf                         → /etc/dracut.conf.d/limen.conf
dist/limen.conf                                → /etc/limen.conf (all keys commented out, with defaults)
```

`dist/dracut/limen.conf` is `add_dracutmodules+=" overlayfs "`. dracut's `overlayfs` module returns
255 from `check()`, so it is only included when requested, and it does nothing unless `rd.overlay` is on the
command line.

limen's build does not install into `/etc` or `/usr/lib`. On the target machine these files will be deployed
by the user's chezmoi `system/` tree, which already holds an equivalent `etc/dracut.conf.d/overlayfs.conf`
(added 2026-12-08). An xbps-src template is [Later](#15-later).

limen does not migrate from other tools: it expects a limine.conf the user maintains by hand and adds its
marker lines and macro to.

## 10. Command line interface

A sketch to start from; refine names and output while implementing, but keep the shape.

```
limen [options] <command> [arguments]

Commands:
  sync                 Rebuild limine.conf from the current state: update the EFI binary, render the
                       kernels and snapshots blocks, drop records of deleted snapshots, prune to
                       max_entries and the space reserve, delete unreferenced store files.
  list                 Show kernels, snapshots with and without entries, store size, ESP free space
                       and reserve, and whether a snapshot is booted.
  init                 Add the kernels block and the command line macro to limine.conf.
                       --cmdline <value> sets the macro's value (default: the running kernel's
                       command line).
  capture <N>...       Store the kernel and initramfs for snapper snapshot N and add its entry.
                       --force re-captures a snapshot that already has a record.
  eliminate <N>...     Remove the entry and record of snapshot N; the snapshot itself is kept.
  restore-kernels <N>  Copy snapshot N's kernel and initramfs back to the ESP root and make the
                       kernels block match N's modules (recovery, see the rollback procedure).
                       --force overwrites a different file with the same name.

Integration entry points (called by the files in dist/, not meant to be typed):
  kernel-hook [<argument>...]   arguments are accepted and ignored
  snapper-plugin <action> <subvolume> <fstype> [<number>...]

Options:
  -n, --dry-run        Print the planned file actions and the new limine.conf; change nothing.
  -c, --config <file>  Config file (default /etc/limen.conf; a missing default file means defaults).
  -r, --root <dir>     Operate on the system mounted at <dir> (default /). Snapshot support is off
                       unless <dir> resolves to /.
  -v, --verbose        Explain decisions (skipped kernels, pruned records, reserve computation).
  -h, --help
  -V, --version
```

Exit codes: 0 success or nothing to do; 1 error (the message says what was and wasn't changed); 2 usage or
configuration error. `kernel-hook` and `snapper-plugin` map "does not apply" cases to 0 as described in
section 9.

Example `list` output on the target system after M2:

```
$ limen list
booted   normal (kernel 6.18.67_1)
esp      /boot: 3.62 GiB free of 4.00 GiB, reserve 262 MiB, store 131 MiB in 2 files
config   /boot/EFI/limine/limine.conf

kernels
  6.18.67_1   default

snapshots
  4  2026-12-08 11:37  single  before nvidia update   kernel 6.18.67_1
  2  2026-02-07 22:55  single  Stable v1.0.0          no entry (no modules for any kernel on the ESP)
  1  2026-01-31 22:41  single  Plain Niri             no entry
```

Example `sync` output:

```
$ doas limen sync
limen: kernel 6.18.67_1 is the default, no older kernels
limen: 1 snapshot entry, dropped 3 (snapshot deleted), removed 2 unreferenced store files (131 MiB)
limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old
```

Mutating commands require root, except with `--dry-run`, which only needs read access.

## 11. Configuration file

`/etc/limen.conf`, optional; every key has a default. Format: `key = value` per line, `#` starts a comment
line, surrounding whitespace is trimmed, an unknown key is an error (exit 2), so typos don't go unnoticed.

```
# esp = /boot
# limine_conf =                       # relative to esp; default: search (section 6.1)
# title =                             # default: PRETTY_NAME from /etc/os-release
# cmdline_macro = CMDLINE
# update_efi = yes                    # copy /usr/share/limine/BOOT*.EFI next to limine.conf
# snapshots = auto                    # auto | off
# snapshots_dir = /.snapshots
# snapper_subvolume = /               # the snapper plugin acts only on this config's subvolume
# skip_types =                        # snapper types without entries: any of single, pre, post
# max_entries = 10                    # 0 = no limit
# reserve = auto                      # auto | MiB
# snapshot_cmdline_append =           # extra parameters for snapshot entries, after the overlay ones
```

No default names a distribution. The target system names its macro `CMDLINE`, so its `/etc/limen.conf` only
needs `skip_types = post`.

## 12. Safety invariants, errors and locking

### 12.1 Safety invariants

The executor must preserve these. Tests should assert them.

1. limine.conf is only written when its content changes, always atomically, always after copying the old one to
   `limine.conf.old`.
2. `sync` never writes the kernels block empty; only `init` writes it empty, when it adds the marker lines.
3. limine.conf never references a file that doesn't exist. Order of execution: copy store files and write
   records, then write limine.conf, then delete records and store files that are no longer referenced.
4. Live kernel paths never get a hash suffix; store paths always do.
5. limen never lets ESP free space drop below the reserve through its own writes.
6. In snapshot mode, nothing on the ESP changes except through `restore-kernels`.
7. limen never runs snapper, btrfs or any other external program.
8. A second run with no state change in between plans no actions.
9. limen only writes under `<esp>/limen/`, the two marker blocks of limine.conf (and, for `init`, the
   `${<cmdline_macro>}=` line and the kernels marker lines), `limine.conf.old`,
   `BOOT*.EFI` next to limine.conf, `<esp>/vmlinuz-*` and `<esp>/initramfs-*.img` (`restore-kernels` only),
   `/var/log/limen.log` and the lock file.
10. Leftover temporary files in `<esp>/limen/` from an interrupted run are deleted by the next mutating run
    (under the lock).

### 12.2 Errors

Errors are plain sentences on stderr, prefixed with `limen:`, that name the file involved and state whether
anything changed, e.g. `limen: the '# END limen kernels' line is missing from /boot/EFI/limine/limine.conf,
nothing was changed`. Use Zig error unions internally and translate them to messages at the command
boundary. No stack traces in release builds for expected failures.

### 12.3 Locking

All mutating commands hold an exclusive lock on `/run/limen.lock` for their whole run (read state, plan,
execute). The kernel hook and the snapper plugin can fire at the same time (an hourly snapshot during a kernel
update). Wait up to 60 seconds with `tryLock` polling, then fail. Read-only commands (`list`, `--dry-run`) take
no lock.

Known gap: xbps has no pre-transaction hook, so a snapshot taken while dracut is still writing a new
initramfs could capture a half-written file. Capture requires both files to exist, and hashing the source
twice only catches a file that changes between the two reads, not one that is already truncated. This is rare
enough to accept for now.

## 13. Testing

- **Unit tests** in each pure module (`test` blocks next to the code): version ordering, cmdline tokenizing
  and rewriting (quoted values, no `rootflags`, `rootflags` with `subvolid`, duplicate `rootflags`), mountinfo
  parsing (flat, nested, octal escapes, snapshot boot with overlay), info.xml extraction (entities, missing
  fields, `pre`/`post`), record round-trips and rejection of malformed records, config parsing, reserve and
  pruning arithmetic.
- **Golden tests** in `testdata/`: an input limine.conf plus a state description produce an expected
  limine.conf. Cases: a stale kernels block next to hand-written entries; one and several kernels; no
  snapshots; several snapshots; pruning by `max_entries`; pruning by reserve; missing markers; duplicate
  markers; missing macro; empty macro; content outside the blocks containing things that look like markers or
  entries. Golden files make rendering changes visible in review.
- **Integration tests** against a temporary directory used as `--root`, with a fake ESP tree. They cover the
  executor (atomic writes, `.old` backup, store copies, gc, temporary file cleanup, idempotence) without root.
  Snapshot support is off under `--root`, so test the snapshot executor through an internal entry point that
  takes the state directly.
- **Hash compatibility:** a test that hashes a fixture file and compares against the digest from `b2sum`
  (recorded in the test).
- **VM tests** in QEMU with UEFI (OVMF) and KVM. Each milestone's acceptance runs here, so experiments and
  reboots never happen on the target machine, which switches to limen only after the acceptance passes. limen maintains its own
  disk images, one per distribution or configuration variant; the first is Void, laid out like the target
  system (FAT ESP at `/boot`, flat btrfs subvolumes, limine), with a second kernel package in a local
  repository inside the image so kernel installs and removals work offline. Images are built on the
  privileged CI runner (loop devices) only when their recipe changes; each test run boots one through a
  throwaway overlay and needs only QEMU. CI runs on a self-hosted Forgejo runner with nested virtualization.
  The harness is described in docs/superpowers/specs/2026-12-08-vm-test-harness-design.md.

## 14. Milestones

**M0: scaffold.** `zig init`, trim the template, `build.zig.zon` as in section 4.3, `main` with
`std.process.Init`, argument parsing, `--help`/`--version`, config file parsing, `zig build test` running.
Add the GPLv3 text as `LICENSE` and state `GPL-3.0-or-later` in the README.

**M1: kernel entries.** `sync` with the kernels block only, the EFI binary update,
`list` (kernels and ESP part), `--dry-run`, locking, the log, the kernel layout seam with the `versioned`
variant, `dist/void/kernel.d/`. Acceptance, in the Void test VM (section 13):

- on a limine.conf with an empty kernels block and a hand-written entry, `limen sync --dry-run` shows the
  entries of section 7 and changes nothing; `limen sync` writes them, keeps `limine.conf.old` and leaves
  everything outside the block byte for byte;
- with `60-limen` installed, `xbps-reconfigure -f` of the kernel package leaves a correct limine.conf; a second
  `limen sync` reports no change;
- installing the second kernel package adds the older kernels directory, `xbps-remove` keeps its entry without the initramfs and `vkpurge rm` takes it away;
- the VM reboots into the default entry.

Then the target machine switches to limen.

**M2: snapshot entries.** Mountinfo and info.xml readers, store, records, `capture`, `eliminate`, the snapshots
block, pruning, the space guard, gc, snapshot mode, the snapper plugin, the initramfs seam with the `dracut`
variant, `dist/snapper/` and `dist/dracut/`, the rest of `list`. Before starting, install a throwaway plugin that only logs its
arguments, `id -u` and its parent process to a file, to learn how snapper 0.13.1 on Void calls plugins
(in the test VM). Acceptance, in the test VM:

- `snapper -c root create -d test` adds an entry; booting it gives `/` as an overlay over
  `/@snapshots/N/snapshot`, which also proves that limine accepts limen's hash suffix and path lines;
- deleting the snapshot removes the entry, and the store files once nothing references them;
- with an artificially high `reserve`, a capture prunes the oldest record or fails with a clear message, and
  the ESP never drops below the reserve;
- in a snapshot boot, `limen sync` refuses and `limen list` shows the booted snapshot;
- after a day with the snapper setup from appendix 17.6, the menu holds the expected entries, `post`
  snapshots have none, and `/var/log/limen.log` shows no errors.

**M3: recovery.** `restore-kernels`, the `rootflags` warning (section 7), and the rollback procedure in the
README, tested end to end in the test VM with a scratch snapshot.

## 15. Later

Ideas that fit the design; none is part of the MVP.

- **Config enrollment** (`limine enroll-config`, upstream `ENABLE_ENROLL_LIMINE_CONFIG`): embed limine.conf's
  BLAKE2b hash into `BOOTX64.EFI` after every write. limen already computes the hash; the order matters
  (update the EFI binary first, then enroll), and with Secure Boot every path needs a hash, which live kernel
  entries don't have.
- `limen rollback N`: automate the `replace` procedure in appendix 17.5.
- Excluding snapshots by description (types are covered by `skip_types`), and skipping "writable copy of #N"
  snapshots if snapper rollback is ever used.
- Caching digests by path, size and mtime, so that an hourly capture with an unchanged kernel doesn't re-hash
  ~130 MiB from the ESP every time. Measure first; it is probably well under a second.
- Capturing all kernels a snapshot has modules for instead of only the newest.
- `limen verify`: re-hash the store and report damaged files.
- An xbps-src template, which would also install `dist/`.
- Test VM images for other distributions and configuration variants (section 13 starts with Void).
- mkinitcpio as a second initramfs generator variant (the natural next one), and other kernel layouts
  (Debian, Arch) with their `dist/` hook directories. Each brings the config key or detection that chooses
  between variants (see [section 5.5](#55-distribution-specific-parts)).
- Logging through syslog (socklog) instead of a file.

## 16. Open questions

- Should a kernel install also create or capture a snapshot automatically? Deferred: the user will decide
  later. Until then snapshots are snapper's job and limen only reacts to them.

## 17. Appendix

### 17.1 Target limine.conf after M2

```
timeout: 3

${CMDLINE}=root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@ rw loglevel=4

# BEGIN limen kernels
/Void Linux
    comment: kernel 6.18.67_1
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: ${CMDLINE}
# END limen kernels

# BEGIN limen snapshots
/Void Linux snapshots
    comment: read-only root with a RAM overlay, changes are lost at reboot
//4  2026-12-08 11:37  before nvidia update
    comment: snapper snapshot 4 (single), kernel 6.18.67_1
    protocol: linux
    path: boot():/limen/store/<32 hex>#<128 hex>
    module_path: boot():/limen/store/<32 hex>#<128 hex>
    cmdline: root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@snapshots/4/snapshot rw loglevel=4 rd.overlay=1
# END limen snapshots

/Windows
    protocol: efi
    path: uuid(d0727da1-f3df-460e-9088-1b7c5703aa49):/EFI/Microsoft/Boot/bootmgfw.efi
```

### 17.2 Limine syntax reminders

From `/usr/share/doc/limine/CONFIG.md` (limine 12.11.3):

- Comments start with `#` and must be on their own line.
- `/Title` opens an entry; `//Title` is a sub-entry of the preceding `/` entry, which then becomes a
  directory. A `comment:` may sit between a directory line and its first sub-entry. `/+Title` makes a
  directory expanded by default.
- `${NAME}=value` defines a macro; an undefined macro expands to an empty string without a warning.
- `boot():/path` is the partition that holds the config file.
- `path#<blake2b hex>` makes limine verify the file before loading it; `hash_mismatch_panic` defaults to yes.

### 17.3 dracut details (verified)

- `/usr/lib/dracut/modules.d/80base/dracut-lib.sh`: `getcmdline` concatenates `/etc/cmdline`,
  `/etc/cmdline.d/*.conf`, `/proc/cmdline` and `/run/initramfs/cmdline.d/*.conf`; `getarg` returns the last
  match. Tested with `/usr/lib/dracut/dracut-util` called as `dracut-getarg`: for a baked
  `rootflags=rw,…,subvolid=256,subvol=/@,subvol=@` followed by `rootflags=subvol=/@snapshots/5/snapshot`, it
  returns `subvol=/@snapshots/5/snapshot`.
- `/usr/lib/dracut/modules.d/74rootfs-block/mount-root.sh`: merges the fstab options of `/` only when no
  `rootflags` argument exists.
- `/usr/lib/dracut/modules.d/70overlayfs/`: `rd.overlay=1` (tmpfs upper layer), `rd.overlay=<device>`
  (persistent), `rd.overlay.readonly`, `rd.overlay.reset`; the overlay is mounted at pre-pivot over
  `/run/rootfsbase`.

### 17.4 Step 0: booting a snapshot by hand (verified)

Done on 2026-12-08 to prove the boot path before writing code. With `add_dracutmodules+=" overlayfs "`
applied and the initramfs regenerated, snapshot 3 was created and this entry added below the managed block:

```
/Snapshot test (3)
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@snapshots/3/snapshot rw loglevel=4 rd.overlay=1
```

Result: `/` was `LiveOS_rootfs` (overlay, `lowerdir=/run/rootfsbase,upperdir=/run/overlayfs`) and
`/run/rootfsbase` was `/dev/nvme1n1p3[/@snapshots/3/snapshot]`. runit's stage 1 remounted the overlay
`rw,noatime` from fstab without errors, every service came up (one unrelated stale `/var/service/popcorn`
link failed), and the desktop with the nvidia driver worked. `/home`, `/var/log`, `/.snapshots` and `/boot`
were the live subvolumes from fstab. That entry did not use a hash suffix or a store path, which M2 still
has to verify.

### 17.5 Manual rollback (replace method)

To make snapshot N the live root again, from a snapshot boot of N (the live `@` is not mounted then):

```sh
doas mount -o subvolid=5 /dev/nvme1n1p3 /mnt
doas mv /mnt/@ /mnt/@.broken            # keep the old root until the rollback is confirmed
doas btrfs subvolume snapshot /mnt/@snapshots/N/snapshot /mnt/@
doas limen restore-kernels N
doas umount /mnt
doas reboot
```

The new `@` has a new subvolume id. That is fine as long as every boot entry passes `rootflags=subvol=/@`
(through `${CMDLINE}`), because the initramfs's baked `subvolid=256` is then overridden (appendix 17.3).
After the reboot, `doas xbps-reconfigure -f linux6.18` regenerates the initramfs with the new id, and
`/mnt/@.broken` can be deleted with `btrfs subvolume delete` once everything works. This corresponds to
upstream's `RESTORE_METHOD=replace`.

### 17.6 Snapper setup on the target system

Snapper is installed and its cron job runs, but it hasn't really been configured (see
[section 3](#3-target-system)). This is the planned setup. limen does not depend on it, but it determines
which snapshots limen will see, so test M2 against it.

- **Only the `root` config.** `/home` and `/var/log` are separate subvolumes, so root snapshots and rollbacks
  never touch user data or logs.
- **Pre/post pairs around updates**, from a fish function (no xbps transaction hooks exist on Void):

  ```fish
  function xu --description 'Update the system between snapper pre and post snapshots'
      snapper -c root create --command 'doas xbps-install -Su' --cleanup-algorithm number \
          --description 'xbps-install -Su'
  end
  ```

  The `pre` snapshot is the one to boot when an update breaks the system. Its entry keeps the kernel from
  before the update in limen's store, even after `vkpurge` removes it from `/boot`. A `post` snapshot is the
  system right after the update and adds little as a boot entry, so the target's `/etc/limen.conf` sets
  `skip_types = post`. `EMPTY_PRE_POST_CLEANUP=yes` removes pairs from updates that changed nothing.
- **A daily timeline:**
  `doas snapper -c root set-config TIMELINE_CREATE=yes TIMELINE_LIMIT_HOURLY=0 TIMELINE_LIMIT_DAILY=7 NUMBER_LIMIT=10`.
  The cron job still creates a snapshot every hour, and the cleanup deletes the previous hour's one unless it
  was the first of its day. So limen sees one capture and one eliminate per hour, which means two limine.conf
  writes per hour while the store stays unchanged. That's acceptable, but the implementation must make the
  unchanged-kernel capture path cheap and quiet.
- **The two existing snapshots** have cleanup algorithm `timeline`, so the timeline cleanup will delete them
  once there are 7 newer daily snapshots. To keep them:
  `snapper -c root modify --cleanup-algorithm '' 1 2`. They can never get entries anyway: they only have
  modules for 6.12 kernels.
- **Manual snapshots** before risky changes: `snapper -c root create -d 'before …'` (no cleanup algorithm, kept
  until deleted by hand).

With `max_entries = 10`, the menu shows the 10 newest of about 8 timeline snapshots and up to 5 pre-update
snapshots.

Not limen's concern, but worth knowing: `/var/cache/xbps` (3.1 GiB, 2068 files on 2026-12-08) is inside `@`, so
every snapshot keeps the package files that existed when it was taken. `doas xbps-remove -O` removes obsolete
packages, and a separate subvolume for the cache would keep it out of snapshots altogether.
