# limen specification

limen keeps the [Limine](https://github.com/Limine-Bootloader/Limine) boot menu of a Linux system in sync with
its kernels and makes btrfs snapshots taken by [snapper](https://github.com/openSUSE/snapper) bootable.
It is a single, dependency-free Zig binary that replaces two Java tools ([section 2](#2-what-limen-replaces)). It is
developed on Void Linux and supports Void, Arch and CachyOS ([section 3](#3-supported-systems)). Nothing in the binary
is specific to a distribution (see [section 5.5](#55-distribution-specific-parts)).

The name is Latin for "threshold", the root of *in limine*, "at the threshold", which is where a boot
loader lives. *e limine*, "out of the threshold", gives the subcommand that removes snapshot entries:
`eliminate`.

This document is the reference for limen's behavior, for contributors and for the edge cases and exceptions that the
README leaves out. It changes with each new feature and each change in behavior. Everything marked **verified** was
checked by hand on the reference machine ([appendix 17.9](#179-the-reference-machine)), or in the test VMs where it
says so.

License: `GPL-3.0-or-later` (the upstream tools it replaces are GPLv3 too). Follow the commit and comment
conventions in [`AGENTS.md`](../AGENTS.md).

## Contents

1. [Goals and non-goals](#1-goals-and-non-goals)
2. [What limen replaces](#2-what-limen-replaces)
3. [Supported systems](#3-supported-systems)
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
   first ([section 7](#7-kernel-entries)). The logic is in the binary, and the kernel hooks limen ships only run it
   ([section 9.1](#91-kernel-hook)).
2. **Bootable snapshots.** When snapper creates a snapshot of `/`, limen stores the kernel and initramfs the
   snapshot needs on the ESP and adds a boot entry that boots the snapshot read-only with a RAM overlay. When
   snapper deletes the snapshot, the entry and any files no other entry needs disappear. Snapshot entries are
   optional: limine.conf opts in with the snapshots markers ([section 6.2](#62-what-limen-reads-and-writes)),
   and kernel entries work without snapper.
3. **Never break booting.** limine.conf is replaced atomically with a backup, the bootloader binary is replaced
   atomically, the ESP always keeps room for the next kernel install, and nothing on the ESP is changed while
   booted into a snapshot except by an explicit recovery command.
4. **Small and auditable.** One static binary, Zig standard library only, no runtime dependencies (no JVM,
   no shelling out to `snapper`, `b2sum`, `btrfs` or `rsync`). The one exception is sbctl, run only with
   `secure_boot = yes` to sign a Limine binary limen rewrites ([section 6.4](#64-efi-binaries)). The whole tool
   should stay in the low thousands of lines.
5. **Idempotent.** Every mutating command rebuilds its output from on-disk state, so running it twice changes
   nothing the second time, and a missed trigger is repaired by the next `limen sync`.
6. **Distribution-neutral.** No names, paths or defaults of a distribution in the binary. What differs between
   distributions sits behind two small seams with one file per variant (see
   [section 5.5](#55-distribution-specific-parts)). The kernel layout has `versioned` for `vmlinuz-<ver>` and
   `pkgbase` for `vmlinuz-<pkgbase>`. The initramfs generator's overlay has `dracut`, for dracut's `overlayfs`
   module, and `systemd`, for systemd's volatile root, which mkinitcpio with limen's hook or dracut puts in the
   initramfs. Adding a distribution or an initramfs generator means adding a file, not threading conditions through
   the core.

### Non-goals

These upstream features are deliberately left out. Some are listed in [Later](#15-later).

- Parsing and rewriting arbitrary limine.conf content: the upstream config tree parser, machine-id based
  entry targeting, entry sorting, multiple distributions sharing one limine.conf.
- Installing or registering Limine: `limine-install`, `efibootmgr` boot entries, the fallback loader at
  `\EFI\BOOT\BOOTX64.EFI`. limen never writes EFI variables. It does update the Limine binaries that are already
  on the ESP, the fallback loader included ([section 6.4](#64-efi-binaries)).
- Adding other systems to the menu itself. `scan` reads the firmware's boot entries and prints Limine entries for the
  user to paste ([section 6.5](#65-entries-for-other-systems)).
- Unified kernel images (UKIs).
- Restore methods other than `replace` (upstream's `rsync` and `opensuse`/`snapper rollback`). `rollback` implements
  `replace` ([section 8.11](#811-rolling-back)).
- systemd units, the inotify watcher, debouncing, asynchronous runs, desktop notifications, the polkit/sudo
  auth helper, the restore TUI, translations, `/etc/boot/hooks` pre/post hook directories.
- Hashing every file twice to detect RAM faults; limen hashes once while copying and verifies the copy.
- Writable snapshots (upstream `SNAPSHOT_WRITABLE`).
- Systems without limine, without UEFI, or without a FAT ESP (default mount point `/boot`) that holds the
  kernels.
- Kernel layouts other than `vmlinuz-<ver>`/`initramfs-<ver>.img` and `vmlinuz-<pkgbase>`/`initramfs-<pkgbase>.img`,
  and initramfs generators other than dracut, for now. The seams in [section 5.5](#55-distribution-specific-parts) leave room for them.

## 2. What limen replaces

Both upstream tools are by Zesko, GPLv3, written in Java plus a fair amount of bash, and need a Java runtime.
Upstream code is a reference for concepts and edge cases, not a template: limen's architecture is
intentionally different.

| Upstream | Size | What limen takes from it |
|---|---|---|
| [limine-entry-tool](https://gitlab.com/Zesko/limine-entry-tool) (commit `5e6be0c`, 2026-11-15) | ~3,600 lines Java, ~2,100 lines shell | Kernel entries, BLAKE2 verification hashes on paths, limine.conf backup before writes, copying the EFI binary from the limine package, the firmware entry scan (`limine-scan`), config enrollment with signing by sbctl. |
| [limine-snapper-sync](https://gitlab.com/Zesko/limine-snapper-sync) (commit `f9fc658`, 2026-11-28) | ~6,060 lines Java, ~1,000 lines shell | Snapshot entries, kernel/initramfs store on the ESP with deduplication by hash, space limit, the snapper plugin actions, booting snapshots with an overlay, restoring kernels. |

Files worth reading, relative to each repository root:

**limine-snapper-sync**

- `install/arch-linux/usr/lib/snapper/plugins/10-limine-snapper-sync`: the snapper plugin. Maps
  `create-snapshot-post`, `delete-snapshot-post`, `modify-snapshot-post` and `set-default-snapshot-pre` to
  sync actions and skips "writable copy of #N" snapshots. limen keeps the mapping of the three `-post` actions
  (section 9.2) and drops the `systemd-run`/`setsid` backgrounding, which exists only because upstream v1
  called the snapper CLI from inside the plugin.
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
  paths), `CONFIG_BACKUP_THRESHOLD` (limine.conf.old), `ENABLE_ENROLL_LIMINE_CONFIG` (config enrollment, limen's
  `secure_boot`, see below), `KERNEL_CMDLINE[...]`.
- `install/arch-linux/limine-dracut-support/usr/lib/dracut/modules.d/91btrfs-snapshot-overlay/`: upstream's
  own dracut module that puts an overlay on a read-only snapshot root. limen does not need it: dracut 112's
  built-in `overlayfs` module does the same when the kernel command line has `rd.overlay=1` (**verified**, see
  [appendix 17.4](#174-step-0-booting-a-snapshot-by-hand-verified)).
- `install/arch-linux/limine-entry-tool/usr/bin/limine-enroll-config` and `limine-reset-enroll`: the
  enrollment flow.
- `src/main/java/org/limine/entry/tool/processes/LimineWriter.java` and `MacroReplacer.java`: the full-tree
  rewrite approach that limen avoids with marker blocks.
- `src/main/java/org/limine/entry/tool/processes/EfiScanner.java` and `Main.java` (`scanEfiEntries`): `limine-scan`.
  It matches `efibootmgr`'s text output with a regular expression, lets the user pick an entry and rename it, mounts
  the entry's partition to check that it is FAT, and writes the entry into limine.conf. limen reads the EFI variables
  itself, asks nothing and prints the entries instead ([section 6.5](#65-entries-for-other-systems)).

**Config enrollment.** With `ENABLE_ENROLL_LIMINE_CONFIG=yes`, limine-entry-tool 1.41.1 enrolls the hash of the ESP's
limine.conf into `EFI/limine/limine_<arch>.efi` after each write, and then signs it in place with sbctl when sbctl is
set up. A pre hook first restores a pristine binary from a backup. The fallback `EFI/BOOT/BOOTX64.EFI` is never
enrolled or signed, and nothing handles a crash between the two hooks. limen's `secure_boot = yes` keeps the same
setup booting ([section 6.4](#64-efi-binaries)), in its own way. It reads from the ESP whether each Limine binary is
enrolled and signed, and keeps it that way, so a binary the user left plain stays plain, wherever it sits. It prepares
every binary and limine.conf's new text before its first change, so a failure while preparing, sbctl's included,
changes nothing, and only renames and syncs sit between a binary's rename and limine.conf's ([section 6.3](#63-writing)). And the installed kernels' entries boot hashed copies in limen's store
([section 7](#7-kernel-entries)), so an initramfs rebuilt outside limen's hooks cannot stop the boot.

**On CachyOS.** Its installer sets the upstream tools up with Limine: limine-mkinitcpio-hook, which includes
limine-entry-tool, and limine-snapper-sync. They are not compatible with limen and must not be used together. On Arch
and CachyOS, limen's pacman hooks and snapper plugin do their work ([section 3](#3-supported-systems)).

## 3. Supported systems

limen supports Void Linux, Arch Linux and CachyOS. It works out at run time what differs between them
([section 5.5](#55-distribution-specific-parts)), so this section says what each distribution brings, how limen hooks
into it and what it needs from the user. The facts marked **verified** were read on the reference machine
([appendix 17.9](#179-the-reference-machine)).

### 3.1 Requirements

Every system needs:

- UEFI, with Limine as the boot loader. limen updates the Limine binaries on the ESP, but never installs Limine or
  writes an EFI variable ([non-goals](#non-goals)).
- A FAT ESP that holds the kernels, their initramfs images and limine.conf, mounted at `/boot` unless `esp` names
  another mount point ([section 6.1](#61-finding-it)). Limine reads only FAT, so the kernels have to be on it.
- Kernels in one of the two layouts of [section 7](#7-kernel-entries), each with its modules in
  `/usr/lib/modules/<ver>/`.
- The kernels block and the command line macro in limine.conf ([section 6.2](#62-what-limen-reads-and-writes)), which
  `limen init` adds.

Each of these features needs more:

- **Snapshot entries:** `/` on btrfs, and snapper with its snapshots in a btrfs subvolume at `snapshots_dir`, by
  default `/.snapshots`, on the same file system ([section 8.1](#81-when-snapshot-support-is-active)). The initramfs
  sets up the overlay for the read-only root ([section 8.6](#86-snapshot-command-line)), with dracut's snippet or
  limen's mkinitcpio hook ([section 9.4](#94-installation)). The snapper plugin ([section 9.2](#92-snapper-plugin))
  and the snapshots block in limine.conf complete it.
- **Rollback:** the snapshots in a subvolume of their own, outside the root subvolume, and `${CMDLINE}` naming the root
  subvolume by path with `rootflags=subvol=` ([section 8.11](#811-rolling-back)).
- **Secure Boot:** sbctl, with its keys enrolled in the firmware, the Limine binaries enrolled and signed as the
  README's setup does it, and `secure_boot = yes` ([section 6.4](#64-efi-binaries)).

### 3.2 Void Linux

- **Kernels** (**verified**): a kernel package such as `linux6.18` installs `/boot/vmlinuz-<ver>`, `/boot/config-<ver>`
  and `/usr/lib/modules/<ver>/`, whose `modules.builtin` and `modules.dep` the package owns. That is the `versioned`
  layout. A module directory alone does not mean that a kernel is installed, as DKMS output can outlive its kernel,
  so `modules.builtin` marks one. Kernel packages are `preserve`: `xbps-remove` leaves `/boot/vmlinuz-<ver>`,
  `/boot/config-<ver>` and `/usr/lib/modules/<ver>/` on disk, and only dracut's hook deletes the initramfs. So limen
  keeps a removed kernel's entry, without its initramfs, until `vkpurge rm <ver>` (from `base-files`) removes those
  files and then runs the post-remove hooks.
- **initramfs:** dracut. Snapshot entries boot with `rd.overlay=1` and dracut's `overlayfs` module, which
  `dist/dracut/limen.conf` adds ([section 9.4](#94-installation)).
- **Hooks** (**verified**): xbps runs `/etc/kernel.d/{pre,post}-{install,remove}/*` in lexical order via
  `/usr/libexec/xbps-triggers/kernel-hooks`, with `$1` = package name, `$2` = version, environment `ROOTDIR=.` and the
  working directory set to the target root. `vkpurge` runs the remove hooks too. limen's `60-limen`, in
  `post-install` and `post-remove`, runs after `20-initramfs` (dracut) and `50-bootsize` (linux-base, which warns
  when free space on `/boot` is at most 2 × the largest vmlinuz + initramfs) ([section 9.1](#91-kernel-hook)). xbps
  has no hook that runs before or after a transaction ([section 9](#9-integration-kernel-hook-and-snapper-plugin),
  [section 12.3](#123-locking)), so Void has no kernel guard, and a package with the `initramfs-regenerate` trigger
  rebuilds every initramfs through dracut's kernel hook alone.
- **snapper:** dbus starts snapperd on demand. The package does not create `/usr/lib/snapper/plugins/`
  ([appendix 17.7](#177-step-0-how-snapper-calls-plugins-verified)). Nothing takes snapshots around an xbps
  transaction, so pre and post snapshots of an update are the user's own, as in
  [appendix 17.6](#176-snapper-setup-on-the-target-system).
- **From the user:** the files of `dist/void/`, the post-remove hook kept a symlink, and limine.conf set up with
  `limen init`. For snapshot entries, `dist/dracut/limen.conf` with the initramfs generated again, and the snapper
  plugin. The README has the steps under "Files in dist/", "Setting up limine.conf" and "Snapshot entries".
- **Tested** in the Void VM image ([section 13](#13-testing)).

### 3.3 Arch Linux

- **Kernels:** mkinitcpio's or dracut's `90-` install hook puts `vmlinuz-<pkgbase>` and `initramfs-<pkgbase>.img` on
  the ESP, for example `vmlinuz-linux`, and `/usr/lib/modules/<ver>/pkgbase` names the package. That is the `pkgbase`
  layout, which reads each kernel's version from its boot header ([section 7](#7-kernel-entries)). The fallback image
  and the microcode images are not kernels. Microcode comes from the initramfs (mkinitcpio's `microcode` hook,
  dracut's default), so limen adds no microcode lines.
- **initramfs:** mkinitcpio, or dracut. The root has systemd's volatile root, so snapshot entries boot with
  `systemd.volatile=overlay` ([section 8.6](#86-snapshot-command-line)). With mkinitcpio, limen's `limen-overlay`
  hook adds what that needs, and `HOOKS` must have `systemd`. With dracut, `dist/dracut/limen.conf` does, as on Void
  ([section 9.4](#94-installation)).
- **Hooks:** the pacman hook `95-limen.hook` runs `limen kernel-hook` after a kernel is installed, upgraded or
  removed and after limine is upgraded, and `00-limen-guard.hook` runs `limen kernel-guard` before a kernel package
  changes ([section 9.1](#91-kernel-hook)). With snap-pac, snapper takes a pre and a post snapshot around each pacman
  transaction, and the plugin gives them entries. mkinitcpio's own pacman hook also rebuilds the initramfs on changes
  where limen's hook does not fire ([section 9](#9-integration-kernel-hook-and-snapper-plugin)).
- **From the user:** the README's "Setting up on Arch": the two pacman hooks, the ESP at `/boot`, where a kernel
  installed before needs installing again, and limine.conf set up with `limen init`. For snapshot entries, limen's
  mkinitcpio hook and drop-in with `mkinitcpio -P`, or dracut's snippet, and the snapper plugin. Before the first
  rollback, plain directories in place of the subvolumes `/var/lib/machines` and `/var/lib/portables`, which
  systemd makes at its first boot ([section 8.11](#811-rolling-back)).
- **Tested** in the Arch VM image ([section 13](#13-testing)).

### 3.4 CachyOS

CachyOS is Arch with its own repositories, and limen works on it as on Arch, with the kernels `linux-cachyos` and
`linux-cachyos-lts`. What differs:

- **Limine:** limine.conf sits at the ESP's root, `/boot/limine.conf`, and Limine at `EFI/limine/limine_x64.efi`, with
  a fallback copy at `EFI/BOOT/BOOTX64.EFI`. limen updates both ([section 6.4](#64-efi-binaries)).
- **The limine-* tools:** the installer sets up Limine with limine-mkinitcpio-hook, which includes limine-entry-tool,
  and with limine-snapper-sync. They are not compatible with limen and must not be used together.
- **snapper:** `/.snapshots` is nested in `@`, which `rollback` refuses ([section 8.11](#811-rolling-back)).
- **From the user:** the README's "Setting up on CachyOS": the limine-* tools disabled and removed, the kernels
  installed again so that mkinitcpio's own hook writes them to the ESP root, `/.snapshots` moved into a top-level
  `@snapshots`, then Arch's steps, and the installer's `default_entry` and `remember_last_entry` deleted, which
  `limen init` warns about. A Secure Boot setup from limine-entry-tool has an enrolled binary, so `secure_boot = yes`
  comes before limen's first write to limine.conf ([section 6.4](#64-efi-binaries)).
- **Tested** in the Arch VM image, whose scenarios `limine-binaries` and `rollback-nested-snapshots` cover the Limine
  binaries and the move of `/.snapshots`. The README's CachyOS steps passed once on a local CachyOS image, whose
  recipe was then removed ([section 13](#13-testing)).

### 3.5 Other distributions

A distribution whose kernels fit one of the two layouts can run `limen kernel-hook` from its package manager, as the
README describes under "Files in dist/". Only Void and Arch have hook files in `dist/` and a test image.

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
| Atomic replace | `dir.createFileAtomic(io, sub_path, .{ .replace = true })` → `std.Io.File.Atomic`, then `Dir.rename` of `std.fmt.hex(af.file_basename_hex)` to `af.dest_sub_path` in `af.dir`, `af.file_exists = false`, and always `.deinit(io)` | Writes a temporary file in the same directory, to be renamed over the target. Use for limine.conf, records, store files and `BOOTX64.EFI`. Sync `af.file` before the rename, so the data is on the device before a name points at it, and again after it: on FAT the rename leaves the moved file's start cluster and size in its inode until that inode is written, and a directory sync does not write it. `.replace(io)` would rename without syncing and close the file first, so limen renames with `Dir.rename` itself, and `.deinit(io)` closes the file. |
| Directory sync | none | There is no `Dir.sync`. Sync a directory through its handle: `(std.Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }).sync(io)`. Needed after every rename on the ESP. It does not write the renamed file's inode, so it comes in addition to the file's sync after the rename, not instead of it. |
| Reading and writing | `file.reader(io, &buffer)`, `file.writer(io, &buffer)` → `std.Io.Reader` / `std.Io.Writer` | The caller provides the buffer; flush writers before closing. |
| Locking | `file.lock(io, .exclusive)`, `file.tryLock(io, .exclusive)` | `flock`-style; see `std.Io.File.Lock`. |
| BLAKE2b-512 | `std.crypto.hash.blake2.Blake2b512` | Streaming `init`/`update`/`final`. Hex via `std.fmt.bytesToHex(digest, .lower)`. |
| Time zones | `std.tz.Tz.parse(allocator, reader)` | Parses TZif, for `/etc/localtime`. |
| Dropping a file's cached pages | `std.os.linux.fadvise(fd, 0, 0, std.os.linux.POSIX_FADV.DONTNEED)` | Returns a raw `usize`, check it with `std.os.linux.errno`. For `verify`, which must hash what the device holds ([section 8.10](#810-verifying-the-store)). Isolate it in one small function like `statfs`. |
| Free space | none | There is no `statfs` wrapper. Use `std.os.linux.syscall2(.statfs, …)` with a local `extern struct` that matches the kernel's x86_64 `struct statfs`, isolated in one small function. |
| Detached mount | `std.os.linux.fsopen`, `fsconfig`, `fsmount` | Return raw `usize`, check with `std.os.linux.errno`. `MOUNT_ATTR` has no defaults, pass `@bitCast(@as(u32, 0))`. `fsmount` gives an `O_PATH` fd, so open `.` below it for ioctls and `syncfs`. For `rollback` ([section 8.11](#811-rolling-back)). |
| Exchange two names | `std.os.linux.renameat2(…, .{ .EXCHANGE = true })` | Raw `usize`. |
| Syslog socket | `std.os.linux.socket`, `connect`, `sendto` | Raw `usize`, check with `std.os.linux.errno`. `SOCK.NONBLOCK` and `MSG.DONTWAIT` make a stalled receiver fail the send instead of blocking it. For `log = syslog` ([section 9.3](#93-logging)), isolated in `src/syslog.zig`. |
| Sync a file system | `std.os.linux.syncfs(fd)` | Raw `usize`, refuses an `O_PATH` fd. |
| btrfs ioctls | `std.os.linux.ioctl(fd, request, @intFromPtr(&args))`, `std.os.linux.IOCTL.IOW` and `IOWR` | Local `extern struct`s matching `include/uapi/linux/btrfs.h`, all in `src/btrfs.zig`. Not on an `O_PATH` fd: `Dir.openDir` with `.iterate = true` gives a real one. |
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
installs and only manages kernel entries there. Where support is active, snapshot entries still need the
snapshots markers in limine.conf ([section 6.2](#62-what-limen-reads-and-writes)).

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

limen owns `<esp>/limen/` and nothing else on the ESP, apart from the marker blocks in limine.conf, the Limine
binaries under `EFI/` and next to limine.conf ([section 6.4](#64-efi-binaries)), and (only in `restore-kernels` and
the three forms of `rollback`) kernel files in the ESP root.

```
/boot/limen/
  store/<32 hex>    content-addressed copies of vmlinuz and initramfs files
  records/<N>       one small text file per snapshot that has a boot entry
  rollback          the kernel files a rollback replaced in the ESP root, kept in the store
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
  something to skip silently, except that the kernel hook then leaves the snapshots block as it is and updates the
  kernel entries (section 9.1). Snapshot titles, dates and descriptions are not stored; they are read from
  snapper's metadata at render time, so a changed description shows up at the next sync.
- **The rollback marker** lists the kernel files that a rollback replaced in the ESP root, by name and full digest.
  The store keeps each of them under its digest, for `rollback --undo` to put back
  ([section 8.11](#811-rolling-back)):

  ```
  limen rollback 1
  replaced initramfs-6.18.60_1.img <128 hex digest>
  ```

  `limen rollback 1` is a format version. Each name is a plain file name in the ESP root, listed once, and the
  marker lists at most 16 files. A marker that breaks any of this is malformed, with the same consequences as a
  malformed record. A store file whose digest the marker lists is in use
  ([section 8.5](#85-space-guard-and-pruning)). `rollback` writes the marker before the first file moves, and only
  `rollback --undo` and `rollback --finish` delete the marker of the rollback in progress, after everything else they
  change on the ESP. A rollback that replaces no file deletes a marker left over from an earlier one.

There is no JSON manifest, no machine-id directory and no cache: the record directory is the manifest, and
anything else is derived.

### 5.4 Source layout

Pure logic and I/O live in separate files.

```
build.zig, build.zig.zon
src/main.zig          entry point: arguments, config file, context, exit codes
src/cli.zig           argument parsing (pure)
src/config.zig        /etc/limen.conf parsing and defaults (pure)
src/commands.zig      sync, list, init, kernel-hook and kernel-guard: reading, planning, executing, messages, lock
                      and log
src/snapshot_commands.zig   capture, eliminate and the snapper plugin on top of commands.zig
src/context.zig       the command context: root, config, writers, exit codes and the outcome of a run
src/report.zig        messages describing problems and results of a run
src/init_command.zig  the init command: locked run, planning and writing the block
src/list_command.zig  the list command on top of list.zig
src/restore_command.zig   the restore-kernels command: locked run, reading, messages
src/verify_command.zig    the verify command: reading and hashing, the read-only report and the locked repair run
src/verify.zig        what verify found: grouping the records' store files, the report lines, the repair's input (pure)
src/rollback.zig      the names, checks and replaced-root detection of rollback, the files --finish deletes and
                      the files --undo puts back (pure)
src/rollback_command.zig  the rollback command: the top level, the swap, the kernel restore, --finish and --undo
src/btrfs.zig         the detached top-level mount and the btrfs ioctls of rollback (I/O)
src/scan_command.zig  the scan command: reading EFI variables, finding mounted partitions, the case walk, messages
src/scan.zig          firmware boot entry decoding and their rendering as Limine entries (pure)
src/icon.zig          limen's icon as terminal art for --version: rendering, shimmer and gating
src/test_support.zig  helpers shared by the tests
src/fuzz_support.zig  saved fuzz inputs and the text generator of the fuzz tests
src/state.zig         reading everything the planner needs (I/O)
src/plan.zig          the sync plan: limine.conf text and the actions on the ESP (pure)
src/restore.zig       restore-kernels planning: copies from the store and the kernels block (pure)
src/execute.zig       carrying out a plan (I/O)
src/limine_conf.zig   marker blocks, macro lookup, block replacement (pure)
src/limine_menu.zig   the top-level entries of limine.conf as Limine shows them, for list --all (pure)
src/init.zig          the lines that init adds to limine.conf (pure)
src/kernels.zig       kernel block rendering from a list of kernels (pure)
src/version.zig       version ordering equivalent to sort -V (pure)
src/layout.zig        kernel layout seam: the interface and the variant switch (section 5.5)
src/layout/versioned.zig   vmlinuz-<ver> / initramfs-<ver>.img / modules/<ver> (pure)
src/layout/bzimage.zig     the kernel version from a vmlinuz header, for kernels named after their package (pure)
src/initramfs.zig     initramfs generator seam: the interface and the variant switch (section 5.5)
src/initramfs/dracut.zig   overlay kernel parameters for dracut (pure)
src/initramfs/systemd.zig  overlay kernel parameters for systemd's volatile root (pure)
src/initramfs/image.zig    reading an initramfs for the files a volatile root needs (pure, on a reader)
src/rollback_marker.zig    the rollback marker: the kernel files a rollback replaced (pure)
src/os_release.zig    the entry title from os-release (pure)
src/cmdline.zig       kernel command line tokenizing and rootflags rewriting (pure)
src/mountinfo.zig     /proc/self/mountinfo parsing and snapshot subvolume paths (pure)
src/snapper.zig       info.xml extraction (pure)
src/record.zig        record parsing and formatting (pure)
src/snapshots.zig     snapshot support and boot detection, capture/prune/gc planning, snapshots block rendering (pure)
src/reserve.zig       the reserve in bytes (pure)
src/store.zig         store copy with hashing, store and record listing (I/O)
src/esp.zig           limine.conf discovery, ESP listing, statfs, atomic writes (I/O)
src/efi_binary.zig    recognising a Limine EFI binary and its CPU type (pure)
src/list.zig          list output (pure)
src/time.zig          UTC parsing, local time via std.tz
src/lock.zig          the lock file (I/O)
src/log.zig           /var/log/limen.log lines (I/O)
src/syslog.zig        log lines to /dev/log (I/O)
src/reason.zig        error names as words for messages (pure)
src/join.zig          joining names into one list, as in "A, B and C" (pure)
src/sync_cases_test.zig   the golden case runner (section 13)
assets/               limen's icon and logo (pixel-art SVGs)
dist/                 hook scripts, snapper plugin, example config, dracut and mkinitcpio files (section 9.4)
testdata/             fixtures and golden files
test/vm/              the VM test harness and its scenarios (section 13)
test/fuzz/            the fuzzer's run script and saved inputs (section 13)
```

### 5.5 Distribution-specific parts

The core (limine.conf blocks, store, records, planning, executor, the kernel command line rewrite) knows
nothing about any distribution or initramfs generator. What differs between them sits behind two seams. Each
seam is one small file that defines the interface and the only `switch` over its variants, plus a directory
with one file per variant. The core calls the interface and never branches on a variant, so someone adding a
distribution only reads the seam file and writes a new variant file.

| Seam | What it answers | Variants |
|---|---|---|
| Kernel layout (`src/layout.zig`) | From the list of file names in the ESP root and a way to ask whether a root has a module directory: which kernels are installed, with each one's version, vmlinuz name and initramfs name (optional), and whether a given root (live or snapshot) has its modules. | `versioned` (`src/layout/versioned.zig`): `vmlinuz-<ver>`, `initramfs-<ver>.img`, `<root>/usr/lib/modules/<ver>/modules.builtin`. Void and Fedora name their files this way. `pkgbase` (`src/layout/pkgbase.zig`): `vmlinuz-<pkgbase>`, `initramfs-<pkgbase>.img`, the version from the vmlinuz boot header ([section 7](#7-kernel-entries)), with a modules directory of that version whose `pkgbase` file names the package. Arch, and derivatives that keep its file names, name their files this way. |
| Initramfs generator (`src/initramfs.zig`) | The kernel parameters that make the initramfs mount the snapshot root read-only with a RAM overlay (appended to snapshot entries, [section 8.6](#86-snapshot-command-line)). | `dracut` (`src/initramfs/dracut.zig`): `rd.overlay=1`. `systemd` (`src/initramfs/systemd.zig`): `systemd.volatile=overlay` and `systemd.mask=systemd-remount-fs.service`, for a root that has `usr/lib/systemd/systemd-volatile-root`. It works under mkinitcpio and under dracut. |

Variants are pure: they get file names and lookups from the readers and return plain data, so each has its
own unit tests. The kernel layout is picked at run time by detection, in the seam file: `pkgbase` when at least
one `<root>/usr/lib/modules/<ver>/` has both `modules.builtin` and a `pkgbase` file with a non-empty first line,
else `versioned`. The initramfs variant follows the root and not the generator: `systemd` when the root has
`usr/lib/systemd/systemd-volatile-root`, else `dracut`. No config key chooses either one. A new variant adds its
detection to the seam file, not to the core.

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

limen does **not** parse limine.conf. To find and write its blocks it only looks at three things, by exact line match
(trailing whitespace ignored):

```
# BEGIN limen kernels
# END limen kernels
# BEGIN limen snapshots
# END limen snapshots
```

and the line that defines the command line macro, `${CMDLINE}=…` (macro name configurable). Each marker
must appear at most once, each BEGIN before its END, and the blocks must not overlap. The kernels block is
required. The snapshots block is optional: the pair is the opt-in for snapshot entries, so snapper is not
required. Without the pair, `sync` and `kernel-hook` manage the kernels block only and leave the records and
the store alone, with no error, even when snapshot support is active
([section 8.1](#81-when-snapshot-support-is-active)); `capture` and `eliminate` fail with a message that shows
the two lines to add, and the snapper plugin exits 0. Everything outside the blocks is copied through byte for
byte, so the user keeps full control of global options, other entries (Windows) and their order.

The macro line must exist exactly once, with a non-empty value (limine expands an undefined or empty macro to
an empty string, which would boot without `root=`). Its value is the base command line for kernel entries
(used by reference, `${CMDLINE}`) and for snapshot entries (expanded and rewritten, see [section
8.6](#86-snapshot-command-line)).

When neither kernels marker is present, `sync` and `kernel-hook` fail with a message that names `limen init`
and shows the lines it would add. `limen init [--cmdline VALUE]` adds the macro line (if missing) and the
two kernels markers right before the first menu entry (comment lines directly above that entry stay with it,
so the lines go above them), or at the end of the file; when only the macro is missing it goes
above `# BEGIN limen kernels`. When snapshot support is active, `init` adds the two snapshots markers
below the kernels markers it adds. It adds them only together with the kernels pair: a file that already has
the kernels pair gets no snapshots pair from `init`, and a snapshots pair already in the file is kept. To get
snapshot entries in such a file, the user adds the two snapshots lines by hand. `init` puts one blank line
between each part it adds and around them, without doubling a blank line already there, and none at the start
or the end of the file. The rest stays byte for byte;
see the [limen init design](superpowers/specs/2026-12-08-limen-init-design.md).

The blocks hold only entries, with no header comment: the marker lines already say who owns them.
Indentation inside entries is 4 spaces. Line endings are LF.

`list --all` is the one reader of the entries themselves. `init` also reads where the first entry line is and the
global `default_entry` and `remember_last_entry`, to place its lines and to warn. `list --all` reads the entry lines,
their `protocol` and `if_fw_type` options and those two globals the way Limine does, and writes nothing from them.
It is described in [section 10](#10-command-line-interface).

### 6.3 Writing

1. Build the complete new text. If it equals the current text byte for byte, write nothing. This matters for
   wear on the ESP and, with `secure_boot = yes`, for the enrolled binaries, which are rewritten with it.
2. Copy the current file to `limine.conf.old` (overwrite; one generation is enough).
3. Write the new text to a temporary file in the same directory (`createFileAtomic`), sync it and rename it over
   limine.conf.
4. Sync the file again, then the directory. On FAT the rename leaves the file's start cluster and size in its inode
   until that inode is written, and a directory sync does not write it, so without the second sync a power cut in
   the next 30 seconds or so could leave limine.conf empty or pointing at the space the old file freed. FAT has no
   sync order that closes both windows: the file first leaves the temporary's entry naming the new file's clusters
   until the directory sync, the directory first leaves limine.conf on the freed space until the file sync. So the
   order is chosen per path. The file goes first here, for the EFI binary and for the records. An empty `records/N`
   fails every later run ([section 8.4](#84-capture-and-eliminate)). The directory goes first for store copies
   ([section 8.4](#84-capture-and-eliminate)).

If anything fails before step 3 completes, limine.conf is unchanged and limen says so.

With `secure_boot = no`, a write is refused while a Limine binary with a hash of limine.conf enrolled reads this
limine.conf, as its Limine would stop at the next boot ([section 6.4](#64-efi-binaries)).

With `secure_boot = yes`, the Limine binaries are written in step with limine.conf. Before its first change, a run
that rewrites a Limine binary prepares, in this order:

- every binary it rewrites, as a synced temporary file in the binary's own directory, signed by sbctl where the
  binary on the ESP is signed
- every text it writes to limine.conf, as the synced temporary file of step 3, both texts of a two-phase run
  ([section 12.1](#121-safety-invariants)) included
- the copy of step 2

A failure there, sbctl's included, removes the temporary files and changes nothing, as the copy comes last. Then each
limine.conf write is the renames of the binaries enrolled for its text, each followed by a sync of the file and of its
directory, then the rename of limine.conf and the syncs of step 4. A one-phase run copies the store files before it. A
two-phase run does it for the first text, deletes what that text no longer names and copies what the second one adds,
then does it for the second text. Only these renames and syncs sit between a binary's rename and limine.conf's, and
outside them every enrolled binary matches limine.conf on the ESP. A failure after the copy of step 2 and before the
first rename of limine.conf, such as a store copy that fails, leaves limine.conf unchanged and `limine.conf.old` equal
to it, so the generation that `limine.conf.old` held before is gone. A power cut before a rename leaves the temporary
file, named with 16 hex digits, next to the binary or limine.conf.
Unlike the leftovers in `<esp>/limen/` ([invariant 10](#121-safety-invariants)), nothing deletes it. Its name does
not end in `.efi`, so no run takes it for a Limine binary ([section 6.4](#64-efi-binaries)), and it only holds the
space of its file until it is deleted by hand.

A failure between a binary's rename and limine.conf's leaves a binary Limine stops at. The message then says so and
ends with the command that enrolls the binary for the text on the ESP, to run before rebooting:
`could not sync /boot/EFI/limine/limine_x64.efi after writing it: input/output error, /boot/EFI/limine/limine.conf is unchanged, and a Limine binary is enrolled for the limine.conf that was not written, which stops Limine at the next boot, run limen sync again before rebooting`.
That command is `limen sync` for `sync`, `capture`, `eliminate`, the kernel hook and the snapper plugin. `init`,
`restore-kernels` and `verify --repair` name themselves instead, as in `run limen restore-kernels 4 again before
rebooting`, and the rollback commands name theirs ([section 8.11](#811-rolling-back)).

**After a power cut between the renames.** A power cut in that moment leaves the binaries enrolled for the new text
and limine.conf at the old one. Limine stops at the next boot with `!!! CHECKSUM MISMATCH FOR CONFIG FILE !!!`, so the
same run has to come from another boot. limen has no tool of its own for it:

1. Boot another system, from the firmware's boot menu or a live USB. With Secure Boot on, it has to be one the
   firmware's keys let boot, or Secure Boot is turned off in the firmware until the repair is done.
2. Mount the root subvolume, and the ESP at its `/boot`, and enter it with a chroot that also mounts `/proc`, `/sys`
   and `/dev`, such as `arch-chroot` or `xchroot`.
3. Run `limen sync` in the chroot. It enrolls the binaries for the text on the ESP and signs them with the system's
   own keys, which a `--root` run cannot do ([section 6.4](#64-efi-binaries)). Unless the snapshots subvolume is
   mounted too, snapshot support is inactive there, and the snapshots block is copied through as it is
   ([section 8.1](#81-when-snapshot-support-is-active)).

### 6.4 EFI binaries

limen keeps every Limine binary on the ESP equal to the one the limine package ships, wherever it sits and with no
setting. That covers a Limine next to limine.conf, as at `EFI/limine/BOOTX64.EFI`, and one elsewhere under `EFI/`,
such as `EFI/limine/limine_x64.efi` and the fallback loader `EFI/BOOT/BOOTX64.EFI` with limine.conf at the ESP root.

**Candidates.** Every regular file whose name ends in `.efi`, ignoring ASCII case:

- in limine.conf's directory
- anywhere under `<esp>/EFI/`, at any depth

A directory is listed once, also when limine.conf sits under `EFI/`, and an ESP without `EFI/` is no error. Files
outside these places are left alone, limen's store included. A file larger than the read limit for EFI binaries
(16 MiB) is no candidate, and is not read.

**Recognising Limine.** A file is a Limine binary when:

- it is a PE image: `MZ` at offset 0, and `PE\0\0` at the offset in the u32 at 0x3C, inside the file
- it contains `++CONFIG_B2SUM_SIGNATURE++`, the marker `limine enroll-config` writes the config hash after. The
  marker stays in an enrolled binary.

Its CPU type is the COFF `Machine` field, the u16 right after `PE\0\0`.

**Packaged binaries.** The `.efi` files directly in `efi_dir` (default `/usr/share/limine`) that are Limine binaries,
keyed by CPU type. When two have the same CPU type, the first by name wins, as Limine ships one per type. A packaged
file that cannot be read fails the run, naming it. Without any packaged Limine binary there is nothing to pair, and no
binary is updated.

**Update.** Each installed Limine binary whose CPU type has a packaged binary is replaced when their bytes differ. The
replace is atomic: a temporary file in the binary's own directory, then a rename, synced as in
[section 6.3](#63-writing). The binaries land before limine.conf. Without a fallback loader, a half-written binary
would leave the machine unbootable, so the atomic replace is not optional. An installed Limine binary with no packaged
binary of its type is left alone, silently, and so is every file that is not Limine, such as Windows' boot manager or
shim.

**Messages.** Each replaced binary is reported with its ESP path and the packaged file, in path order:

```
limen: updated /boot/EFI/BOOT/BOOTX64.EFI from /usr/share/limine/BOOTX64.EFI
limen: updated /boot/EFI/limine/limine_x64.efi from /usr/share/limine/BOOTX64.EFI
```

A dry run says `would update` instead.

**Signed and enrolled binaries.** A Limine binary is enrolled when the 128 bytes after the marker are not all `0`,
the hash of limine.conf that `limine enroll-config` writes there. It is signed when its PE certificate table (data
directory entry 4) has a non-zero size. Both are read from the binary on the ESP. With `secure_boot = no`, the
default, limen never replaces such a binary with the plain packaged one, which would undo the hash or the signature,
and never runs sbctl. Where the update would replace it, the binary is left as it is with a warning, and the run goes
on:

```
limen: warning: /boot/EFI/limine/limine_x64.efi is signed, so it was not updated from /usr/share/limine/BOOTX64.EFI, set secure_boot = yes in /etc/limen.conf to have limen sign it
limen: warning: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled, so it was not updated from /usr/share/limine/BOOTX64.EFI, set secure_boot = yes in /etc/limen.conf to have limen enroll it again
```

A binary that equals the packaged one once its hash and its signature are left out is current, and gets no warning.

With `secure_boot = no`, an enrolled binary also refuses every run that would write limine.conf, when its Limine reads
the file limen writes.
That is the first that exists of `limine.conf` in the binary's own directory, then `boot/limine/limine.conf`,
`boot/limine.conf`, `limine/limine.conf` and `limine.conf` from the ESP root. The new text would not match the hash,
and Limine would stop at the next boot. So every command that would write it fails before it changes anything, `init`
included and also with `update_efi = no`:

```
limen: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled, which this change would break, set secure_boot = yes in /etc/limen.conf, nothing was changed
```

The snapper plugin exits 0 and logs it instead ([section 9.2](#92-snapper-plugin)). A run that writes no limine.conf
goes ahead, and so does one with an enrolled binary that reads another file, which belongs to another config.

**With `secure_boot = yes`.** limen keeps every Limine binary on the ESP as the user set it up, enrolled, signed or
both, across limine.conf changes and package updates. For each Limine binary, of every CPU type, the run works out
what it should become:

- content: the packaged binary of its CPU type where the update above would replace it, otherwise its own bytes,
  either one without a signature
- hash: where it is enrolled and its Limine reads limine.conf, the hash of the text the run leaves on the ESP, the new
  text or the current one when the run writes none. Otherwise its 128 bytes stay as they are.
- signature: where it is signed, sbctl signs the result. Otherwise it gets none.

It is rewritten when content or hash differ from the binary on the ESP, with the signature left out of the
comparison. So a package update rewrites it, a limine.conf change rewrites every enrolled binary, and a second run
rewrites nothing. `update_efi = no` turns off only the update from the packaged binaries: an enrolled binary is still
enrolled again from its own bytes, as limen's own write to limine.conf would otherwise stop the next boot. Each
rewritten binary is reported, with `would` and the infinitive in a dry run, which runs no sbctl:

```
limen: enrolled limine.conf in /boot/EFI/limine/limine_x64.efi and signed it
limen: updated /boot/EFI/limine/limine_x64.efi from /usr/share/limine/BOOTX64.EFI, enrolled limine.conf and signed it
limen: updated /boot/EFI/BOOT/BOOTX64.EFI from /usr/share/limine/BOOTX64.EFI
```

A binary written in both phases of a two-phase run is reported once, and the log's `EFI updated` count counts it once.
An enrolled binary that reads another file, or none, belongs to another config, and is left as it is:

```
limen: warning: Limine started from /boot/EFI/other/BOOTX64.EFI reads /boot/EFI/other/limine.conf, so its enrolled hash was left as it is
limen: warning: Limine started from /boot/EFI/other/BOOTX64.EFI finds no limine.conf, so its enrolled hash was left as it is
```

limen signs with `sbctl sign -o <signed> <unsigned>`, never with `-s`, on copies in `/run/limen-sign`, a directory it
creates with mode 0700 and removes after each signing. The temporary paths never enter sbctl's database. sbctl is looked
up in the absolute entries of `PATH`, skipping relative ones, which depend on a working directory that a hook does not
choose. When `PATH` is unset or empty, as it can be in hooks, it is looked up in `/usr/local/sbin`, `/usr/local/bin`,
`/usr/sbin`, `/usr/bin`, `/sbin` and `/bin`. Its copy must be signed and equal the prepared binary once the signature is
left out. sbctl's keys belong to the running system, so a `--root` run that needs signing fails. Every one of these
failures changes nothing:

```
limen: could not sign /boot/EFI/limine/limine_x64.efi with sbctl: <sbctl's last error line>, nothing was changed
limen: sbctl's copy of /boot/EFI/limine/limine_x64.efi is not a signed copy of it, nothing was changed
limen: could not sign /mnt/boot/EFI/limine/limine_x64.efi: signing uses the running system's keys, run limen inside the system instead of with --root, nothing was changed
```

An enrolled binary whose hash sits in a wider slot, as in Limine's development branch, is not enrolled into. A run
that would rewrite it fails with `limen: /boot/EFI/limine/limine_x64.efi has a limine.conf hash slot this limen does
not support yet, nothing was changed`. An unenrolled binary with such a slot is handled like any plain one.

**Files that cannot be read.** The candidates include Windows' and other vendors' files, and a damaged one must not
block every kernel hook. A candidate that cannot be read, or a directory that cannot be listed, gets a warning in
every command, also with `update_efi = no` or without a packaged binary, and the run goes on:

```
limen: warning: could not read /boot/EFI/Microsoft/Boot/bootmgfw.efi (input/output error), it was not checked for Limine
limen: warning: could not list /boot/EFI/Vendor (permission denied), its files were not checked for Limine
```

**Settings.** This runs on every `sync`, kernel hook and snapper plugin run, with `update_efi = yes`, the default.
`update_efi = no` turns it all off, except the refusal of a write an enrolled binary would not match and the warnings
about candidates that cannot be read, as the refusal reads the same candidates. A configured
`efi_dir` that does not exist gets the warning `limen: warning: efi_dir <path> does not exist, the EFI binaries were
not updated`, and the rest of the sync goes on. A missing default `efi_dir` is quiet, as on a system whose Limine was
not installed from a package. An `efi_dir` that exists but holds no Limine binary, configured or the default, gets
`limen: warning: efi_dir <path> holds no Limine binary, the EFI binaries were not updated`. That is a wrong path, or a
limine package that no longer ships the binaries limen recognises, and either way nothing would keep the ESP's
binaries current.

**What it costs.** Each run reads every `.efi` under `EFI/`, which on an ESP shared with Windows is a few MB. Several
Linux systems sharing one ESP, each with its own Limine, would all get this system's Limine. One Limine per ESP is the
usual case, and several distributions sharing one limine.conf is a non-goal ([section 1](#non-goals)).

### 6.5 Entries for other systems

`limen scan` is for setting up dual boot. It reads the firmware's boot entries and prints a Limine entry for each one
that starts another system, ready to paste into limine.conf after the global options and outside limen's blocks. It
writes nothing: not limine.conf, not the ESP, and never an EFI variable. What the user pastes is theirs, like every
line outside the blocks ([section 6.2](#62-what-limen-reads-and-writes)), so `scan` does not look for entries that
limine.conf already has, and nothing keeps pasted entries in step with the firmware. Upstream's `limine-scan` asks the
user to pick an entry and rename it, then writes it into limine.conf. `scan` asks nothing and leaves the pasting to the
user.

**What it reads.** EFI variables in the global namespace (`8be4df61-93ca-11d2-aa0d-00e098032b8c`) through efivarfs at
`/sys/firmware/efi/efivars/`, whose boot variables every user can read: `BootOrder`, `BootCurrent`, and the
`Boot####` variable of each number in `BootOrder`, in that order. Limine's `efi_boot_entry` searches only the entries
that `BootOrder` lists, so `scan` reads the same ones. A number in `BootOrder` without its variable is skipped.

Each efivarfs file holds the variable's 4 attribute bytes, then an `EFI_LOAD_OPTION` (UEFI specification 2.10,
section 3.1.3): a 32-bit attribute field, the length of the device path list, the description as a NUL-terminated
UTF-16 string, the device path list, and optional data, which `scan` ignores. The decoder walks the nodes of the
first device path. Two kinds matter: a Hard Drive node (type 4, subtype 1) gives the partition, with a GPT partition
GUID when its signature type is 2, and the File Path nodes (type 4, subtype 4) give the file, joined into one path.
GUIDs are stored with their first three fields little-endian. A variable that does not decode (a length that runs
past the end, a description without its NUL, a node shorter than its 4-byte header) is skipped with a warning that
names it. One broken variable should not hide the others.

**What it leaves out.** An entry is skipped when:

- it is `BootCurrent`, the entry this boot came through, which on a normal boot is Limine itself.
- it is not active (`LOAD_OPTION_ACTIVE` clear), or its category is not boot (an application entry).
- it has no File Path node, such as the `UEFI:CD/DVD Drive` placeholders that boot through a BBS node.

Entries with the same description are all printed, and `scan` does not warn about them: the firmware's boot entries
are the user's to sort out. `efi_boot_entry` cannot tell such entries apart. Limine boots the first entry in
`BootOrder` with that description, even one that `scan` skips, such as an inactive one, so every pasted
`efi_boot_entry` entry with that description boots the same firmware entry, whatever its comment says. With
`-v`, each skipped entry gets a line on stderr with the reason, e.g.
`limen: skipped Boot0001 "Void Linux": this system booted through it`.

**Two ways to start another system.** Limine has two protocols for it (CONFIG.md, "EFI Chainload protocol" and "EFI
Boot Entry protocol"):

- `protocol: efi` with `path: guid(<partition GUID>):/<path>` loads the file itself. The path gets no hash suffix: the
  firmware checks a chainloaded image's signature instead (CONFIG.md, "Paths"), and the other system's updates
  replace the file. Limine hands the loaded program its partition and path, so shim, GRUB and systemd-boot find the
  files next to them (Limine 12.11.3, `common/protos/chainload.c`).
- `protocol: efi_boot_entry` with `entry: <description>` sets the firmware's `BootNext` to that entry and restarts the
  machine, so the firmware boots it as if it had been picked from its own menu. It costs one more firmware start.
  Limine finds the entry by its description, ignoring ASCII case, and takes the first match in `BootOrder`
  (`common/protos/efi_boot_entry.c`). The protocol exists since Limine 11.0.0. An older Limine shows an error when
  such an entry is chosen, and the other entries still boot.

By default, Windows gets `efi_boot_entry` and every other entry gets `efi`. Windows is the entry whose file path is
`\EFI\Microsoft\Boot\bootmgfw.efi`, ignoring ASCII case. The reason is BitLocker. Loaded by Limine, Windows' boot
manager starts after a program that the firmware measures into the TPM and Windows doesn't expect, so BitLocker can
ask for its recovery key, and again after every Limine update. Through `BootNext`, the firmware starts the boot
manager itself, as it does without Limine. For other systems the direct load saves a firmware restart.

`--protocol efi` or `--protocol efi_boot_entry` writes every entry in that form, for example for another system that
seals its disk key to the boot chain too. Only an entry whose file follows a Hard Drive node with a GPT partition
GUID can be named in a `guid()` path, and only when Limine can read its path as a value: no `${`, which Limine expands
as a macro, no `#`, which starts a hash suffix, and nothing that cannot stand in one UTF-8 line. Any other entry gets
`efi_boot_entry`, also under `--protocol efi`, which then warns. `--protocol` with another command is a usage error,
`'--protocol' only applies to scan`, and so is a value other than these two.

**The path's case.** On FAT, Limine matches a name case-insensitively only when it fits the 8.3 short form, and
longer names must match their case on disk (CONFIG.md, "Paths"). The firmware's path is not always in that case:
Windows registers `\EFI\MICROSOFT\BOOT\BOOTMGFW.EFI`, while the directory on disk is `Microsoft`. So for an `efi` entry,
`scan` looks for the partition among the mounted file systems: the block device whose
`/sys/class/block/<name>/uevent` has `PARTUUID=<partition GUID>`, then a `/proc/self/mountinfo` line with that
device's major:minor and root `/`. When the partition is mounted, `scan` walks the path from the mount point, matching
each name ignoring ASCII case, and prints the names as they are on disk. When it cannot check the path (the partition
is not mounted, or a directory cannot be read), it prints the firmware's path, and warns when a name in it is too long
for 8.3:

```
limen: warning: the case of /EFI/MICROSOFT/BOOT/BOOTMGFW.EFI (Boot0000) was not checked, its partition is not mounted. Limine matches long names by case: mount the partition and scan again, or check the path by hand
```

When the partition is mounted and the file is not on it, `scan` prints the firmware's path and warns that the file is
missing.

**The output.** stdout holds only the entries, in `BootOrder` order with a blank line between them, indented with 4
spaces like limen's blocks, so it can be pasted as it is:

```
$ limen scan
/Windows Boot Manager
    comment: firmware entry Boot0000
    protocol: efi_boot_entry
    entry: Windows Boot Manager

/Fedora
    comment: firmware entry Boot0003
    protocol: efi
    path: guid(4f68bce3-e8cd-4db1-96e7-fbcaf984b709):/EFI/fedora/shimx64.efi
```

The title is the description, and the comment names the firmware entry it was made from. Limine reads a
line that starts with `/` as an entry, and further `/` and `+` signs right after it as nesting and an expanded
directory, and a value ends at the line's end. A description with a leading `/` or `+`, or with characters that cannot
stand in one UTF-8 line, needs cleaning: the title is always one line that Limine reads as a top-level entry, and
`entry:` is the exact description or the entry is not written with `efi_boot_entry`. How to clean them is the
builder's call.

Messages go to stderr with the `limen:` prefix. With nothing to print, `scan` says
`limen: no firmware boot entries to add, -v shows the skipped ones` and exits 0. Warnings leave the exit code at 0.
Without `/sys/firmware/efi/efivars` (a BIOS boot), with an empty one (efivarfs not mounted), or when `BootOrder`
cannot be read, it fails with exit 1 and names the path. A missing `BootOrder` variable means no entries.

`scan` needs no root, takes no lock, writes no log line, and needs neither limine.conf nor the ESP. It reads the config
file like every command, but no key in it applies. It works in a snapshot boot, and `--dry-run` changes nothing,
because `scan` never writes. `--root` is a usage error, `'--root' does not apply to scan`: the firmware belongs to the
running machine, not to a system mounted somewhere.

## 7. Kernel entries

This is the behavior of today's `60-limine` hook, which the kernels block must reproduce.

- **Discovery** (the kernel layout seam, [section 5.5](#55-distribution-specific-parts)), per layout:
  - `versioned`: every `<esp>/vmlinuz-<ver>` file whose version also has
    `<root>/usr/lib/modules/<ver>/modules.builtin` (a vmlinuz without modules is skipped with a warning; this
    is stricter than `60-limine`, which lists every vmlinuz). The initramfs `<esp>/initramfs-<ver>.img` is
    optional, without it the entry has no `module_path`.
  - `pkgbase`, used when a modules directory with `modules.builtin` has a `pkgbase` file with a non-empty first line: every `<esp>/vmlinuz-<pkgbase>` file
    for which a modules directory with `modules.builtin` has that package in the first line of its `pkgbase`
    file. The kernel's version is read from the file's x86 boot header, because a modules directory of an older
    version may linger and a package can ship a kernel newer than its modules. The header needs `HdrS` at 0x202,
    a protocol of at least 2.00 at 0x206 and a non-zero 16-bit offset at 0x20E. The version string starts at
    0x200 plus that offset and ends at the first space or NUL. Limen reads only the first 0x10400 bytes, and the
    version must be 1 to 64 printable bytes without a slash. The file is a kernel when a modules directory of
    that version has `modules.builtin` and names the package in its `pkgbase` file. The initramfs
    `<esp>/initramfs-<pkgbase>.img` is optional. A vmlinuz of which the header gives a version without such
    modules is skipped with `limen: warning: skipped <esp>/vmlinuz-<pkgbase>: no modules for <version>`. A
    vmlinuz without a readable header is neither a kernel nor skipped by version, and gives
    `limen: warning: skipped <esp>/vmlinuz-<pkgbase>: cannot read its kernel version`.
    `initramfs-<pkgbase>-fallback.img`, the `*-ucode.img` microcode images and every other file
    on the ESP are not kernels.
- **Order:** newest first by version comparison equivalent to `sort -V`: split into runs of digits and
  non-digits, compare digit runs numerically and the rest bytewise. Test at least `6.18.9_1 < 6.18.10_1`,
  `6.18.67_1 < 6.18.67_2`, `6.12.60_1 < 6.18.1_1`.
- **No kernels:** error, leave limine.conf unchanged (an empty block would leave nothing to boot).
- **Rendering:** the newest kernel is a top-level entry titled with `title` (default: `PRETTY_NAME` from
  `/etc/os-release`, "Void Linux"). The other kernels go into a directory `<title> (other kernels)`, one
  sub-entry per kernel, titled with the version on `versioned` and with the package on `pkgbase`. On `pkgbase`
  the top entry's comment names the package and the sub-entries carry the version as a comment.
  With `secure_boot = no`, the default, live kernel paths never get a `#hash` suffix: `dracut -f` or
  `xbps-reconfigure -f` regenerates the initramfs in place, and a stale hash would make limine refuse to boot
  it (`hash_mismatch_panic` defaults to yes). With `secure_boot = yes` the entries boot store copies instead, see
  below.

```
# BEGIN limen kernels
/Void Linux
    comment: kernel 6.18.67_1
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: ${CMDLINE}
/Void Linux (other kernels)
//6.18.66_1
    protocol: linux
    path: boot():/vmlinuz-6.18.66_1
    module_path: boot():/initramfs-6.18.66_1.img
    cmdline: ${CMDLINE}
# END limen kernels
```

On `pkgbase`, with `title` from os-release's `PRETTY_NAME`:

```
# BEGIN limen kernels
/Arch Linux
    comment: kernel 6.18.3-arch1-1 (linux)
    protocol: linux
    path: boot():/vmlinuz-linux
    module_path: boot():/initramfs-linux.img
    cmdline: ${CMDLINE}
/Arch Linux (other kernels)
//linux-lts
    comment: kernel 6.12.60-1-lts
    protocol: linux
    path: boot():/vmlinuz-linux-lts
    module_path: boot():/initramfs-linux-lts.img
    cmdline: ${CMDLINE}
# END limen kernels
```

`boot():` is the partition that holds limine.conf, i.e. the ESP root.

**With `secure_boot = yes`.** The entries boot copies in limen's store with their full digests, as snapshot entries
do ([section 8.7](#87-rendering-the-snapshots-block)), so an enrolled Limine checks the kernels it boots:

```
    path: boot():/limen/store/4dda06d531b134faa5e633931bea5494#<128 hex digest>
    module_path: boot():/limen/store/c4d8cd0e00463475c347484431ed5fb2#<128 hex digest>
```

Each run hashes the vmlinuz and initramfs of every kernel it renders, and copies a file into the store when its digest
has no copy there yet. Copies are named by content, so a snapshot of the same kernel shares them, and a store file of
the same size is taken to be the same file, as in a capture ([section 8.4](#84-capture-and-eliminate)). A rebuild
outside limen's hooks, such as a `dracut -f` by hand, leaves the entry on the previous copy, which still boots.
limen's next run copies the new file and renders its digest. The copies come first in the space guard
([section 8.5](#85-space-guard-and-pruning)). A copy that the kernels block named and no longer names is deleted after
the last limine.conf write, unless the new limine.conf, a record that stays or the rollback marker names it.

**Turning `secure_boot` off.** The next sync renders the entries with the ESP root files again and deletes the copies
nothing else names. An enrolled binary would refuse that write ([section 6.4](#64-efi-binaries)), so the binaries come
first. `limine enroll-config --reset` does not suit a signed binary: it changes bytes that the signature covers, as
enrolling does, and sbctl 0.18 then refuses to sign the binary in place (`incorrect digest`), which leaves a binary the
firmware refuses. Instead, each enrolled binary is replaced with the Limine binary of its CPU type in `efi_dir`, which
has no hash enrolled, through a new file next to it and a rename, so that a power cut never leaves half a binary. As
root, with `EFI/limine/BOOTX64.EFI` as the example (**verified** in the test VM, `secure-boot-turn-off.sh`):

1. With Secure Boot staying on, put a copy there that sbctl signs:

   ```sh
   sbctl sign -o /boot/EFI/limine/BOOTX64.EFI.new /usr/share/limine/BOOTX64.EFI
   mv /boot/EFI/limine/BOOTX64.EFI.new /boot/EFI/limine/BOOTX64.EFI
   sync
   ```

   With Secure Boot off for good, turn it off in the firmware first, as the firmware refuses an unsigned binary. Then
   put a plain copy there, and take the binary out of sbctl's database, so that sbctl's own hooks, such as its pacman
   hook, do not sign it again:

   ```sh
   cp /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/BOOTX64.EFI.new
   mv /boot/EFI/limine/BOOTX64.EFI.new /boot/EFI/limine/BOOTX64.EFI
   sync
   sbctl remove-file /boot/EFI/limine/BOOTX64.EFI
   ```

   Do the same with each binary that is signed but not enrolled.
2. Set `secure_boot = no` in `/etc/limen.conf`, and run `limen sync`. With no hash enrolled, Limine treats Secure Boot
   as inactive (Limine's USAGE.md, "Secure Boot"), so the paths without a hash boot with Secure Boot on as well.

A binary that stays signed is not updated with the switch off: a limine update leaves it as it is, with the warning of
[section 6.4](#64-efi-binaries). Turning Secure Boot off later and putting a plain copy in its place, as above, ends
that. Turning the switch on again takes the README's setup, which puts a fresh copy of the packaged binary in place
before enrolling it, since enrolling the signed copy that step 1 leaves would break its signature, which sbctl does not
sign over (**verified** in the same scenario).

**Warning check:** while `/` is btrfs, the macro value must name the root subvolume by path, a `rootflags=` with a non-empty `subvol=` and no `subvolid=`. A `subvolid=` goes stale after a rollback just as the host-only initramfs's baked-in `subvolid=256` does (see [appendix 17.5](#175-manual-rollback-replace-method)), and only a `rootflags=` on the command line overrides it. The warning shows in `sync`, `kernel-hook` and `init`, on stderr only. It does not reach the log, `list` or the snapper plugin, and it is not given under `--root`.

## 8. Snapshot entries

### 8.1 When snapshot support is active

With `snapshots = auto` (the default), snapshot support is active when all of these hold:

- the root is the running system (`--root` resolves to `/`),
- `snapshots_dir` (default `/.snapshots`) exists; without snapper there is none, and on a btrfs root its path
  would still resolve to the root's file system,
- `snapshots_dir` is on btrfs according to `/proc/self/mountinfo`,
- `snapshots_dir` is the root of a btrfs subvolume (inode 256), which an unmounted `@snapshots` is not, its mount
  point is a plain directory,
- the subvolume path of `snapshots_dir` holds no whitespace, comma, double quote or control character,
- in normal mode, `/` is on the same btrfs filesystem (same `major:minor` in mountinfo).

limen reads `/proc/self/mountinfo` and `/proc/cmdline` only when `--root` resolves to `/`, so any other root
leaves support inactive.

Inactive is not off. `snapshots = off` disables support: the snapshots block, if present, is rendered empty
(the marker lines only), and the records and the store are kept. When support is inactive for another reason
(another `--root`, no `snapshots_dir`, `snapshots_dir` not on btrfs, not a subvolume, with a subvolume path a boot entry can't carry
or on another filesystem than `/`), the block is copied through unchanged and the records and the store are left
alone, so a kernel installed into a chroot (`xbps-install -r`) cannot wipe the running system's snapshot entries.
`capture` and `eliminate` refuse in both cases with `snapshot support is not active (<reason>), nothing was changed`,
where the reason is `snapshots = off`, `the root is not the running system`, `/.snapshots does not exist`,
`/.snapshots is not on btrfs`, `/.snapshots is not a btrfs subvolume`,
`the subvolume path of /.snapshots has whitespace, a comma, a quote or a control character, which a boot entry cannot carry`
or `/.snapshots is not on the same btrfs file system as /`.

Active support alone adds no entries: limine.conf must also have the snapshots pair
([section 6.2](#62-what-limen-reads-and-writes)).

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
snapshot invalid (warn, no entry), and so does a `num` that differs from the directory's name. Only a
directory named by a decimal number (without a sign or leading zeros, as snapper names them) that holds an
`info.xml` is a snapshot; anything else in `snapshots_dir` (`lost+found`, `4.tmp`, `04`, a number without
`info.xml`) is ignored.

Do not call the snapper CLI or D-Bus. The snapper man page says plugins must not use snapper, and reading the
files directly means no deadlocks, no asynchronous runs and no debouncing (the reasons upstream needs
`systemd-run`).

### 8.4 Capture and eliminate

`capture N…` (from the plugin on `create-snapshot-post`, or by hand) needs a normal boot
([section 8.8](#88-booted-into-a-snapshot)), active snapshot support and the snapshots pair in limine.conf;
without the pair it fails with `<limine.conf> has no snapshots block: add the lines '# BEGIN limen snapshots'
and '# END limen snapshots', nothing was changed`. The numbers are sorted and a repeated number counts once.
For each N:

1. Read `<snapshots_dir>/N/info.xml`. It must exist and be valid (`snapshot N does not exist in /.snapshots`,
   `/.snapshots/N/info.xml is not valid`). If N already has an entry, a record that planning keeps (its store files
   exist and N has its kernel's modules, [section 8.5](#85-space-guard-and-pruning)), N is left alone unless
   `--force` is given, because re-capturing an old snapshot with today's initramfs is a deliberate act: limen prints
   `snapshot N already has an entry (--force captures it again)`, captures the other numbers, and exits 0. If
   N's type is listed in `skip_types`, an interactive capture fails with
   `snapshot N is a <type> snapshot, which skip_types leaves out`; the plugin exits 0. `skip_types` applies
   only here: records of a type added to `skip_types` later stay until they are pruned or eliminated.
2. Pick the kernel: the newest version that has `<esp>/vmlinuz-<ver>`, `<esp>/initramfs-<ver>.img` **and**
   `<snapshots_dir>/N/snapshot/usr/lib/modules/<ver>/modules.builtin`. The modules check runs against the
   snapshot, not the live root, which also makes capturing an older existing snapshot by hand safe. Snapshot 2
   on the target system, for example, only has modules for 6.12.68_1 and must be refused
   (`snapshot 2 has no modules for a kernel on the ESP that has an initramfs`).
3. Hash both source files with BLAKE2b-512, reading only. If `store/<prefix>` already exists with the same
   size, nothing is written to the store. This is the common case (an hourly timeline snapshot with an
   unchanged kernel) and must stay cheap and quiet. When the root has systemd's volatile root and the initramfs
   is new to the store, limen first reads it for the overlay (the cases are below the list). Otherwise the executor
   copies the file to a temporary file in `store/` while hashing it again, syncs it, reads the copy back and hashes
   it, and renames it into place only when all three digests match. Then it syncs the store directory, and the file
   again as for limine.conf ([section 6.3](#63-writing)). The directory comes first, as for a restored kernel
   ([section 8.9](#89-restoring-kernels)): a temporary entry that outlived a power cut next to the published one
   would name the same clusters, which the next run frees when it deletes the leftover. A power cut between the two
   syncs can leave the store file empty, which the size check copies again. A mismatch (including a source that
   changed between the two reads, e.g. dracut still writing it) deletes the copy and fails. A file that several
   captures of one run need is copied once, and its bytes count for the first of them.
4. Plan the rest of `sync` with `records/N` added (render, prune, gc; [section 8.5](#85-space-guard-and-pruning)).
   A capture that pruning would drop in the same run fails instead (section 8.5).
5. Execute: store copies and `records/N` (written atomically) before limine.conf, deletions after it
   ([section 12.1](#121-safety-invariants), including the two-phase order when the run also deletes store
   files).

Any refusal other than "already has an entry" fails the whole run, and nothing is changed. On success limen
prints `captured snapshot N (kernel V, B new bytes)` per snapshot, then the lines of `sync`. With `--dry-run`
it prints what it would capture, copy and write and the new limine.conf; it still hashes the sources, but takes
no lock and changes nothing.

The plugin's capture differs ([section 9.2](#92-snapper-plugin)): at `create-snapshot-post N`, snapper has just
created N, so a record N that exists belongs to an older snapshot whose number snapper reused. The plugin captures
N as with `--force`, and when the capture is refused, it still removes that record before it fails.

The initramfs comes from the ESP, not from the snapshot, so it must contain the overlay module: limen ships a
dracut snippet that adds it (`dist/dracut/limen.conf`, see [section 9.4](#94-installation)), and a mkinitcpio
hook for the same.

On a root with systemd's volatile root, the entry boots with `systemd.volatile=overlay`, and an initramfs without
the unit `systemd-volatile-root.service` and the overlay module would hang it at boot. So step 3 streams a new
initramfs through its newc archives and looks for both, and the module may instead be built into the kernel, which
the snapshot's `modules.builtin` lists. The check runs for each capture whose initramfs is new to the store, in
`--dry-run` too, so two snapshots of one run that share a new initramfs read it twice. It never runs on a root
without systemd's volatile root. A capture is refused, with nothing changed, when the initramfs:

- lacks either: `<initramfs> has no overlay for snapshot entries (systemd-volatile-root and the overlay module),
  see limen's README`
- is compressed with xz, lz4, lzma, bzip2 or lzop, or with zstd and a window over 64 MiB, which limen cannot read:
  `<initramfs> uses <compression>, which limen cannot read`, with `<compression>` one of `xz`, `lz4`, `lzma`,
  `bzip2`, `lzop` and `zstd with a window over 64 MiB`
- is not an initramfs limen can read: `<initramfs> is not an initramfs limen can read`

A read error, on the image or on `modules.builtin`, fails the run like any other read error. A missing
`modules.builtin` means the module is not built in.

`eliminate N…` removes `records/N` and with it N's entry; store files that no remaining record uses are deleted,
unless the rollback marker lists them, and the snapshot itself is kept. It needs the same as `capture`. Every N
must have a record: otherwise it fails with `snapshot N has no entry, nothing was changed` and changes nothing.
On success it prints `removed the entry of snapshot N (the snapshot itself is kept)`, then the lines of `sync`.

### 8.5 Space guard and pruning

The ESP must always keep room to install the next kernel. Upstream's percentage limit
(`LIMIT_USAGE_PERCENT=85`) is wrong for small ESPs (on a 1 GiB ESP it leaves ~150 MiB for a 131 MiB kernel
pair plus dracut's temporary output), so limen reserves an absolute amount:

- `reserve = auto` (default): 2 × (largest `vmlinuz-*` + largest `initramfs-*.img` in the ESP root). Every
  such file counts, an initramfs without a vmlinuz too. This matches linux-base's `50-bootsize` warning
  threshold, so the warning stays quiet. With today's files that is ~262 MiB of 4 GiB.
- `reserve = <MiB>` sets it explicitly.

Planning, in this order:

1. Drop records whose snapshot no longer exists (no `info.xml`), reason "snapshot deleted".
2. Drop records whose snapshot has no modules for the record's kernel (no
   `<snapshots_dir>/N/snapshot/usr/lib/modules/<ver>/modules.builtin`), reason "no modules for its kernel".
   Snapshots are read-only, so such a record belongs to an older snapshot whose number snapper reused
   ([section 9.2](#92-snapper-plugin)), and its entry would boot the new snapshot with a kernel that has no
   modules there. The check looks only for the record's own kernel, one lookup per record.
3. Drop records whose store file is missing (deleted or renamed by hand), reason "store file missing", so
   limine.conf never names a missing file; `capture N` makes a new record. `verify` also finds damaged store
   files here and restores them where it can ([section 8.10](#810-verifying-the-store)).
4. If more than `max_entries` records remain (default 10, `0` = no limit), drop the oldest (lowest snapshot
   number) until the limit holds, reason "more than max_entries".
5. Free space after the plan = current free space (statfs `f_bavail × f_bsize`) − bytes of new store files +
   bytes of store files that become unreferenced. While that is below `reserve` and records remain, drop the
   oldest record, reason "below the space reserve".
6. `sync` (for example after a kernel install made the ESP fuller) prunes the same way.

With `secure_boot = yes`, the store copies of the installed kernels ([section 7](#7-kernel-entries)) come first. Their
new bytes count in step 5, and every snapshot entry is pruned before them. When they do not fit above the reserve
even with every record dropped, the run fails and changes nothing, and the previous copies keep booting:

```
limen: the store copies of the installed kernels need 42 MiB more free space on /boot than the reserve leaves, nothing was changed
```

Without an active snapshots block there is nothing to prune, and the copies need free space of the reserve plus their
bytes. The shortfall is rounded up. The snapper plugin fails the same way ([section 9.2](#92-snapper-plugin)).
`restore-kernels`, `rollback` and `rollback --undo` keep no reserve for them
([section 8.9](#89-restoring-kernels)).

A store file is referenced while a record, the rollback marker ([section 5.3](#53-state-on-the-esp)) or the kernels
block names its digest. The files the marker lists wait in the store for `rollback --undo`, so they are never deleted as
unreferenced, and step 5 never counts their bytes as freed. `rollback --finish` plans as if there were no marker,
which it deletes, so the store files that only the marker names go in the same run.

A record whose snapshot has an invalid `info.xml` stays, without an entry and with a warning, until the snapshot
is deleted or pruning drops it. A malformed record fails the run ([section 5.3](#53-state-on-the-esp)), and so does a
malformed rollback marker.

A capture whose own record steps 4 or 5 would drop fails and changes nothing, rather than adding an entry that
the same run removes again: `snapshot 1 is older than the newest 10`, or
`not enough space on /boot for snapshot 5: 2 MiB short of the reserve of 262 MiB`. The shortfall is rounded up,
so it never reads as 0 MiB. The snapshot exists but gets no entry.

Dropping a record never touches the snapshot itself; it only removes the boot entry. Every dropped record is
reported on stdout: `dropped the entry of snapshot N: <reason>` when its entry is removed from limine.conf, and
`removed the leftover record of snapshot N: <reason>` when the entry is already gone (a record left over from a
run whose deletion failed).

### 8.6 Snapshot command line

Limine macros are plain text substitution, so the snapshot command line is computed by limen and written out
literally. Start from the value of the `${CMDLINE}` macro and:

1. tokenize on whitespace as the kernel and dracut see it (ASCII whitespace and the Latin-1 no-break space 0xA0),
   keeping double-quoted parts together (`acpi_osi="Windows 2020"` is one token),
2. in the last `rootflags` parameter as dracut reads it, quoted or bare, remove every `subvol=` and `subvolid=`
   option and append `subvol=<snapshot N path>`, keeping the other options. A quoted value (`rootflags="…"`) or
   parameter (`"rootflags=…"`) is rewritten inside its quotes. Without a `rootflags` parameter, append
   `rootflags=subvol=<snapshot N path>`,
3. append the overlay parameters of the root's initramfs variant (`rd.overlay=1`, or
   `systemd.volatile=overlay systemd.mask=systemd-remount-fs.service` when the root has systemd's volatile root,
   see [section 5.5](#55-distribution-specific-parts)), then each token of `snapshot_cmdline_append` (default
   empty), skipping tokens that are already present. `snapshot_cmdline_append` may not set `rootflags`: dracut
   reads the last one, which would replace the snapshot's.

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

The `systemd` variant does the same through `systemd-volatile-root.service`, which needs the overlay module and that
binary in the initramfs (mkinitcpio's `systemd` hook plus limen's `limen-overlay` hook). The `systemd.mask` parameter
keeps `systemd-remount-fs.service` from remounting the overlay root read-write.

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

When no record renders an entry (none exist, or only records whose `info.xml` is invalid), the block holds only
its marker lines: a limine directory needs at least one sub-entry.

The hash suffix is BLAKE2b-512 in lowercase hex, the same output as `b2sum`. CONFIG.md ("Paths") documents the
suffix. Limine accepts limen's digests and the long path lines: the VM test `test/vm/void/scenarios/snapshot-boot.sh`
boots a snapshot entry (see [section 14](#14-milestones)). Limine also checks the digest: a store file changed
after the capture stops the boot with a panic about the hash mismatch, which
`test/vm/void/scenarios/store-corruption.sh` checks in the test VM.

### 8.8 Booted into a snapshot

limen is in **snapshot mode** when the `subvol=` in the last `rootflags` parameter of `/proc/cmdline` (leading `/`
normalized) matches `<snapshot subvolume prefix>/<N>/snapshot`. As a second signal, `/` is an `overlay` mount
in mountinfo and `/proc/cmdline` carries the first overlay parameter of either initramfs variant (`rd.overlay=1` or
`systemd.volatile=overlay`, [section 8.6](#86-snapshot-command-line)); then N is unknown. An overlay root without
them is a normal boot, so a system that runs from an overlay root for another reason keeps its kernel entries.

In snapshot mode, the ESP and limine.conf belong to the live system, and `/` is a temporary copy of an old
one. So `sync`, `capture`, `eliminate` and `init` refuse with `booted into snapshot N, the ESP was not changed`
(or `booted into a snapshot, …` when N is unknown) and exit 1. `init` refuses because the running command line
carries the snapshot's `rootflags` and overlay parameters, which it would copy into `${CMDLINE}`. The entry
points exit 0, so a package install inside the snapshot boot doesn't fail: `kernel-hook` prints the message
as a warning, the snapper plugin only logs it (snapper shows no plugin output). The refusal comes as soon as the
ESP and limine.conf are found, before anything else is read and before the check for root, so neither an I/O
error nor a run without root makes an entry point fail; its log line is written when the lock can be taken.
`list`, `restore-kernels` and `rollback` work, and `list` shows which snapshot is booted. `rollback --finish`
refuses like `sync`. A normal boot whose root subvolume a rollback has replaced is treated the same way until the
reboot ([section 8.11](#811-rolling-back)).

With the nested layout, `/.snapshots` lies inside the `/` mount, which is the overlay in a snapshot boot. Then
snapshot mode still holds through the overlay, but support reads as inactive and N may be unknown.

"The ESP was not changed" covers limen's own writes only. A kernel package installed, updated or reconfigured
in a snapshot boot still writes its files to the live ESP, and its initramfs generator rebuilds the initramfs
there from the snapshot boot's overlay root (on Void, `xbps-reconfigure -f linux6.18` does this). The README
therefore says not to install, update or reconfigure kernels while booted into a snapshot. If it happened, boot
the normal entry and reinstall or reconfigure the kernel package, which rebuilds its files and runs the kernel
hook again.

### 8.9 Restoring kernels

`restore-kernels N` is the recovery step for a rollback to snapshot N, where `/` will contain N's modules but
the ESP has newer kernels. It takes exactly one snapshot number, because a rollback is to one snapshot.

It runs in a snapshot boot, which is where it is normally run (see
[appendix 17.5](#175-manual-rollback-replace-method)), after a rollback's swap before the reboot (the booted root
is then the replaced one), and with `--root`, for example from a rescue system with the snapshots subvolume mounted
under the root. In a normal boot of the running system it refuses with `restore-kernels runs in a snapshot boot, to
roll back from this boot run 'limen rollback N', nothing was changed`, because it would overwrite the kernel that
the normal entry boots. It acts on N's files, not on the booted system.

Under the lock it reads limine.conf, `records/N`, the store listing, the rollback marker if there is one, N's
kernel versions with modules, the ESP root listing, the BLAKE2b-512 digests of the record kernel's two ESP files
where they exist, and the ESP's free space. On the layout named after packages it also reads N's `pkgbase` files and
the boot header versions of the ESP's `vmlinuz-*` files. The ESP files of the record's kernel are
`<esp>/vmlinuz-<ver>` and `<esp>/initramfs-<ver>.img`, or on that layout `<esp>/vmlinuz-<p>` and
`<esp>/initramfs-<p>.img` with `<p>` the first line of `<snapshots_dir>/N/snapshot/usr/lib/modules/<ver>/pkgbase`.
N's versions come from `<snapshots_dir>/N/snapshot/usr/lib/modules`, with `modules.builtin` as the marker, as
capture reads them. When that directory cannot be read, the run fails and names it. That is the case with the nested
layout in a snapshot boot, where `/.snapshots` lies inside the overlay, so the rollback needs the snapshots in their
own subvolume ([appendix 17.6](#176-snapper-setup-on-the-target-system)).

Then it checks, in this order, and the first check that fails ends the run with `…, nothing was changed`:

1. limine.conf parses, as for `sync`.
2. `${<cmdline_macro>}` names the root subvolume by path: the last `rootflags` of its value has a non-empty
   `subvol=` and no `subvolid=`. Without `subvol=`, the restored initramfs mounts the subvolume whose id it has
   built in, which after the swap is the old root. A `subvolid=` goes stale in the same way, and btrfs refuses
   a mount whose `subvol=` and `subvolid=` disagree. The message says which fix applies,
   `add rootflags=subvol=/@` or `use rootflags=subvol=/@ instead of subvolid=`, with the root subvolume's path
   in a normal boot on btrfs and `<root subvolume>` otherwise. The check needs no mount table, so it is the same
   on any file system and with `--root`.
3. `records/N` exists (`snapshot N has no stored kernel, <esp>/limen/records/N does not exist`), and its kernel
   is a plain file name, so that its files stay in the ESP root.
4. N has modules for the record's kernel. Otherwise the record belongs to an older snapshot whose number snapper
   reused ([section 8.5](#85-space-guard-and-pruning)). On the layout named after packages, N's modules for that
   kernel also name a package (`snapshot N names no package for its stored kernel <ver> in
   <snapshots_dir>/N/snapshot/usr/lib/modules/<ver>/pkgbase`).
5. Both store files of the record exist.
6. For each of the two ESP files: an absent file is copied, a file whose digest equals the record's is left as it
   is, and a different file fails the run
   (`<esp>/initramfs-<ver>.img differs from snapshot N's, re-run with --force to replace it`) unless `--force`
   is given, which copies over it. When the snapshot's kernel version is still on the ESP, its initramfs has
   often been rebuilt since, which is the `--force` case.
7. The bytes to copy fit in the ESP's free space. The reserve does not apply
   ([invariant 5](#121-safety-invariants)): getting the system back matters more than room for the next kernel,
   and in a snapshot boot limen could not free space anyway. An overwrite with `--force` still needs room for the
   new file, because the old one is only replaced by the final rename. With `secure_boot = yes`, the bytes include
   the new store copies of the kernels block.

The kernels block is rendered from the ESP root as it will be after the copies, with a copied vmlinuz taking the
record's kernel as its header version, and from N's versions and packages instead of the live root's, so the default
entry boots a kernel that the rolled-back root has modules for: the newest kernel on the ESP that N has modules for,
normally N's own. The others that N has modules for stay in the other kernels directory, the rest are skipped with a
warning. A candidate for a Limine binary that cannot be read gets the warning of [section 6.4](#64-efi-binaries), and
the run goes on. The snapshots block, everything outside the blocks, the EFI binary, the records and the store stay as
they are, and nothing is deleted, unless `secure_boot = yes`.

**With `secure_boot = yes`.** The kernels block boots store copies, as sync's does ([section 7](#7-kernel-entries)). A
restored file's copy is the record's store file, which is there already. Each other file the block renders is hashed
from the ESP root and copied into the store when its digest has no copy there yet. Those copies count in check 7, so the
reserve does not apply to them either. After the limine.conf write, a copy that the kernels block named and no longer
names is deleted, unless the new limine.conf, a record or the rollback marker names it, the marker that a rollback
writes in the same run as well. The Limine binaries are enrolled for the new text, and signed where they are signed
([section 6.4](#64-efi-binaries)). They are prepared before the first copy, with limine.conf's new text and its
backup ([section 6.3](#63-writing)), so a failure there, signing included, stops the run with nothing changed. A
failure after an enrolled binary landed and before limine.conf did says that Limine stops at the next boot and ends
with `run limen restore-kernels N again before rebooting`, which enrolls it for the text on the ESP. The restored files
match the record by then, so that run needs no `--force`. sync would not do, as it refuses in a snapshot boot.

Each copy is staged in `<esp>/limen/store/` and verified like a store copy
([section 8.4](#84-capture-and-eliminate)): it is written under a temporary name while it is hashed, synced, read
back and hashed again, and renamed into the ESP root only when both digests equal the record's, after which the
store directory, the file again and then the ESP root are synced. The store directory comes first: on FAT the
rename writes both directory entries, and a temporary entry that outlived a power cut next to the published one
would name the same clusters, which the next run frees when it deletes the leftover. The file is synced again
because the rename leaves its start cluster and size in its inode, which a directory sync does not write
([section 6.3](#63-writing)). A store file that no longer matches its digest fails the copy, and nothing appears
under the final name. Staging in the store keeps a copy cut short by a power loss out of the ESP root: the store
listing treats its temporary file as a leftover, which the next run that renders the snapshots block deletes
([invariant 10](#121-safety-invariants)). limine.conf is written after the copies, and only when its text changes.

With `--force` over an existing file, FAT reuses that file's directory entry for the rename. So between the store
directory sync and the file sync, a power cut leaves the entry naming the clusters the old file freed, and fsck.fat
empties it. The window lasts milliseconds, and no order closes it ([section 6.3](#63-writing)). Deleting the old
file first would trade it for a window in which limine.conf names a missing file.

A rollback that fails once its marker is in place leaves `restore-kernels --force N` to finish it
([section 8.11](#811-rolling-back)), and the files the marker lists must survive that for `rollback --undo`. So a file
that a copy overwrites, and whose digest the rollback marker lists, is kept first, as the rollback keeps it: renamed
into the store under its digest, after which the ESP root, the file and the store directory are synced. When the
store holds that digest already, the file stays, and the copy's rename replaces it. Each kept file moves once its
copy is staged and right before the copy is renamed into its place, which keeps the name absent for the shortest
time. `restore-kernels` keeps no other file and writes no marker. A malformed marker fails the run, and nothing is
changed.

On success it prints `kept <files> in the store for rollback --undo` when it kept any, then
`restored <files> from snapshot N` and `<files> already match snapshot N`, as they apply, then the lines of `sync`.
The log line counts the restored files and, when there are any, the kept ones: `restored 12 (2 files), kept 1 file`.
A run that has nothing to copy and finds the kernels block matching reports that and exits 0. A failed copy, or a
failed keep (`could not keep /boot/vmlinuz-6.18.60_1 in the store: <reason>`), names the file and the files restored
before it, and leaves limine.conf unchanged. With `--dry-run` it prints what it would restore and the new
limine.conf, takes no lock and needs no root.

### 8.10 Verifying the store

FAT keeps no checksums, so a store file can go bad without anything noticing. A worn flash cell can flip a bit,
`fsck.fat` after a power cut can truncate a file or leave it with clusters that belong to another file, and
another system on a shared ESP can write where it shouldn't. `sync` trusts a store file once it exists and never
reads it again ([section 8.5](#85-space-guard-and-pruning)), so the damage would only show when the snapshot's entry
is booted and Limine's hash check refuses it, which is usually when the snapshot is needed most. `verify` finds the
damage earlier, and `verify --repair` fixes what it can.

**What it checks:**

- Every store file that a record in `<esp>/limen/records/` names. Its BLAKE2b-512 digest must equal the record's. A
  file with any other content, including an empty one, or one that cannot be read (an I/O error) is damaged, and a
  file that doesn't exist is missing. A file that several records share is reported once, with all their snapshot
  numbers. Store files that no record names are not read, because the next `sync` deletes them. A malformed record
  fails the run, as everywhere ([section 5.3](#53-state-on-the-esp)).
- With `secure_boot = yes`, every store copy that the kernels block of limine.conf names
  ([section 7](#7-kernel-entries)). Its digest must equal the hash on its line. The line calls it a copy of an
  installed kernel, and a copy that records share also names their snapshots:
  `(initramfs of an installed kernel and snapshot 4, kernel 6.18.67_1)`. A kernels block that limen cannot find, as
  `sync` would refuse it, names no copies.
- Every `vmlinuz-<ver>` and `initramfs-<ver>.img` in the ESP root that the kernel layout recognizes by its name,
  whether or not a root has its modules, must not be empty. Fallback images (`initramfs-<x>-fallback.img`) are not
  kernel files and are left alone. Live kernel entries carry no hash
  ([section 7](#7-kernel-entries)), so there is nothing to compare their content against.
- In a normal boot with `update_efi = yes`, every Limine binary that `sync` would update must equal the packaged
  binary of its CPU type ([section 6.4](#64-efi-binaries)). The line names the binary's ESP path and the packaged
  file, for example `limen: /boot/EFI/BOOT/BOOTX64.EFI differs from /usr/share/limine/BOOTX64.EFI, the next sync
  replaces it`. A difference is more often a limine package update that no `sync` has followed yet than damage, so
  the message says that the next `sync` replaces the file. The summary counts every Limine binary that has a packaged
  binary of its type. A candidate that cannot be read, or a directory that cannot be listed, gets the warning of
  section 6.4, in every boot and also with `update_efi = no`, and counts no problem, because limen cannot tell whether
  it is Limine and `--repair` could not fix it.
  A configured `efi_dir` that does not exist, or an `efi_dir` that holds no Limine binary, gets the warning of `sync`,
  ending in `were not checked`, and the EFI binaries are not checked. In a snapshot boot this check is left out,
  because `efi_dir` is then the snapshot's. The comparison is `sync`'s. With `secure_boot = no`, a signed or enrolled
  binary that `sync` would leave as it is gets the warning of section 6.4 on stderr instead and counts no problem, and
  one that equals the packaged binary once its hash and its signature are left out gets no line. With
  `secure_boot = yes`, a binary that differs only in its hash or its signature gets no line here either.
- Every enrolled Limine binary whose Limine reads limen's limine.conf ([section 6.4](#64-efi-binaries)) must hold the
  hash of limine.conf, the BLAKE2b-512 digest of the file as it is on the ESP. Otherwise Limine stops at the next
  boot. The line says how it gets fixed:

  ```
  limen: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled that does not match it, Limine stops at the next boot, the next sync enrolls it again
  limen: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled that does not match it, Limine stops at the next boot, set secure_boot = yes in /etc/limen.conf or enroll it again with limine enroll-config
  ```

  The first is for `secure_boot = yes`, the second for `no`. This check runs in a snapshot boot too and with
  `update_efi = no`, as it does not depend on `efi_dir`. A hash in a slot wider than this Limine's is not compared,
  because limen cannot tell how it was written. A binary both compared with its package and checked here counts once
  in the summary.
- With `secure_boot = yes` and an enrolled and signed binary whose Limine reads limen's limine.conf, every path in
  limine.conf outside limen's blocks that Limine loads gets a warning on stderr when it carries no hash, because
  Limine under Secure Boot refuses it and stops:

  ```
  limen: warning: /boot/EFI/limine/limine.conf line 12 has a module_path without a hash, which Limine refuses under Secure Boot
  ```

  The paths are those of Limine 12.11.3's CONFIG.md. In an entry with `protocol: linux` or `limine`, they are `path`,
  `kernel_path`, `module_path` and `dtb_path`. With `multiboot`, `multiboot1` or `multiboot2`, they are `path`,
  `kernel_path` and `module_path`. Before the first entry, the global `global_dtb`. CONFIG.md exempts what the `efi`
  protocol chainloads, whose signature the firmware checks, so an entry with `efi` or its aliases `uefi` and
  `efi_chainload` gets no warning, and neither do `efi_boot_entry` and `bios`, which load no file of the ESP by path.
  It also exempts wallpapers and fonts, which Limine skips without a hash, so `wallpaper` and `term_font` get none.
  The entry's first `protocol` line counts wherever it stands, and option names ignore case, as in Limine. A value
  that contains `#` has a hash. The warnings count no problem, as the entries are the user's to fix, and
  `verify --repair` leaves them out.

**The report** comes from the reading step alone, not from a plan. For each record, the reading step hashes its
store files, and for a record with a damaged or missing one, the ESP files its kernel would be restored from,
`<esp>/vmlinuz-<ver>` and `<esp>/initramfs-<ver>.img` where they exist. A damaged or missing store file is reported with the ESP file that has
its digest, or with none. Because nothing is planned, the report also works where `sync` cannot plan: in a snapshot
boot, whose root may have modules for no kernel on the ESP, under `--root`, and with a limine.conf that `sync` would
refuse, whose problems are `sync`'s to report. What `--repair` does with the findings follows the sync plan, which
can also drop a record for the reasons `sync` drops it (a deleted snapshot, `max_entries`, the reserve) instead of
restoring its file. `verify --repair --dry-run` shows exactly what it would do.

**It reads the device, not the page cache.** Linux serves a read from the page cache when it holds the file's pages,
and a capture leaves its store files there: it writes them and reads them back. On a machine with memory to spare
they can stay cached for days, and a flipped bit on the device would not show until they are evicted. So before
hashing any file on the ESP, `verify` drops that file's cached pages (`posix_fadvise` with `POSIX_FADV_DONTNEED`,
[section 4.1](#41-standard-library-pointers-verified-against-the-0171-source)), and the hash reads what the device
holds, which is what Limine reads at boot. This covers the store files, the ESP files that could restore them, the
EFI binary candidates, and limine.conf for the enrolled check. A failed drop fails the run naming the file, because a
hash of cached pages would vouch for a device it never read. An EFI candidate is the exception, as a file that cannot
be read ([section 6.4](#64-efi-binaries)). The copy's own read-back during a capture or a restore still may come
from the cache ([section 8.4](#84-capture-and-eliminate)). `verify` is the check that goes to the device.

**The repair is part of planning.** The reading step passes the digests to the planner, and step 3 of planning
([section 8.5](#85-space-guard-and-pruning)) looks for damaged store files as well as missing ones. When the ESP file
has the record's digest, the plan restores the store file from it with a store copy
([section 8.4](#84-capture-and-eliminate)), and the record stays. Otherwise the record is dropped with the reason
"store file damaged" (or "store file missing", as in `sync`), and gc deletes the damaged file once no record names
it. Plain `sync` does not hash, so it keeps trusting store files that exist and drops records whose files are
missing without trying to restore them.

The ESP file that can restore a store file is the live kernel with the record's version. On `versioned` its names
follow from the version. On `pkgbase` they do not, so `verify` takes the `vmlinuz-<package>` whose header holds that
version, with its `initramfs-<package>.img`. A record whose version no file on the ESP carries has no source, and
its entry is dropped. A store copy that the kernels block names can be restored from the vmlinuz or initramfs of any
kernel in the ESP root that has its digest.

With `secure_boot = yes`, the plan copies a damaged store copy of an installed kernel again, as `sync` copies a missing
one, and the store copy's rename puts it over the damaged file. It is not deleted first as below, because the kernels
block, which boots the default entry, would name a missing file until the copy lands. Records that share the copy keep
their entries, as their file is then intact again. The reserve check ([section 8.5](#85-space-guard-and-pruning)) counts
the copy as new store bytes and frees nothing for the damaged file, so free space stays above the reserve while both
exist. The copy lands on an existing file, as a copy of `restore-kernels --force` does
([section 8.9](#89-restoring-kernels)). A power cut before its rename leaves the damaged file under its name and the
copy as a temporary file in the store ([invariant 10](#121-safety-invariants)). One between the store directory sync and
the file sync can leave the name on the clusters the damaged file freed, which fsck.fat empties. Either way the kernel's
entry is no worse off than before the repair, which found its file damaged already, and the next `verify --repair`
copies it again. A copy that no ESP file can restore is no longer what the kernel's files hold, so the run renders the
kernels block with the files' current digests and copies those. A record that shares the damaged copy drops as above,
and the copy is deleted once nothing names it.

A restore of a record's store file runs in the two phases of [section 12.1](#121-safety-invariants). The first phase
writes limine.conf without the entries whose files are restored, along with the other drops, and deletes the damaged
files, while their records stay. The second copies the files and writes limine.conf with those entries again. The copy
then never lands on an existing file, so the store copy's sync order holds (section 8.4), the deletion is on the device
before the copy can reuse its clusters (section 12.1), and free space never dips below the reserve while a damaged file
and its replacement both exist. The restored file counts as new store bytes in the reserve check of step 5, and the
damaged file as freed. If the second phase fails, the records stay without their store files and the message says to run
`verify --repair` again, which restores them from the same ESP files. A `sync` in between would drop them as "store file
missing".

The planner already orders copies, limine.conf and deletions so that limine.conf never names a missing file and the
reserve holds. A separate repair pass that fixed the store and then ran `sync` would be simpler, but its writes would
bypass that order: deleting a damaged file before limine.conf stops naming it breaks invariant 3, and a restore
would skip the reserve.

**Without `--repair`,** `verify` only reads. It takes no lock, needs only read access to the ESP, and runs in any
boot and with `--root`. Like every command that takes no lock, it can race a `sync` running at the same time and
report a file as missing that the sync just deleted together with its record. Running it again settles that. It
prints one line per problem and a summary on stdout, and exits 1 when it found a problem and 0 otherwise:

```
$ doas limen verify
limen: /boot/limen/store/3f2a91c04b7e8d10a2f3e4b5c6d7e8f9 is damaged (initramfs of snapshot 4, kernel 6.18.67_1), /boot/initramfs-6.18.67_1.img can restore it
limen: /boot/limen/store/9c0144e2a7b3c8d9e0f1a2b3c4d5e6f7 is damaged (vmlinuz of snapshots 2 and 3, kernel 6.12.68_1), no file on the ESP can restore it
limen: /boot/initramfs-6.18.66_1.img is empty, regenerate it
limen: checked 4 store files (262 MiB), 2 kernels and 1 EFI binary: 3 problems, re-run with --repair
```

The summary suggests `--repair` only for problems it can fix there. A store problem gets the suggestion in a normal boot
with snapshot support active and a snapshots block in limine.conf, an EFI difference in any normal boot. A store copy
of an installed kernel and an enrolled hash that does not match get it in a normal boot with `secure_boot = yes`. The
summary counts the distinct store files that records or the kernels block name. With no problems, it ends in
`no problems`. Without root, a file it cannot read for lack of permission fails the run naming that file, as for any
other read failure, except an EFI candidate, which gets the warning of [section 6.4](#64-efi-binaries).

**With `--repair`,** `verify` is a mutating command like `sync`. It needs root, takes the lock, reads everything again
under it, and refuses in a snapshot boot ([section 8.8](#88-booted-into-a-snapshot)). It executes the plan described
above, which also does everything `sync` does: the EFI binary, the kernels block, pruning and gc. With
`secure_boot = yes` that includes enrolling every binary again whose hash does not match. It prints
`restored <store file> from <esp file>` for each restored file, then the lines of `sync`, whose dropped entries give
the reason `store file damaged`, then the problems it cannot fix. Those are an empty live file, an enrolled hash that
does not match with `secure_boot = no`, and damaged or missing store files of records when `sync` does not render the
snapshots block ([section 8.1](#81-when-snapshot-support-is-active)), because then the plan does not act on records,
and a line before the store problems says why. It exits 1 when such a problem is left, and 0 otherwise, also when it
dropped entries, as `sync` does: every entry left in limine.conf then boots from intact files, and the dropped ones
are on stdout and in the log line, which names what it restored and dropped ([section 9.3](#93-logging)). With
`--dry-run` it hashes and prints what it would restore and drop and the new limine.conf, takes no lock, needs only read
access, and exits as the run would.

`verify --dry-run` without `--repair` is the same as `verify`. `--repair` with any other command is a usage error,
`'--repair' only applies to verify`.

### 8.11 Rolling back

`rollback` makes snapshot N the system again. In one locked run it replaces the root subvolume with a writable copy
of N, keeps the old root next to it as `<root>.old`, and does on the ESP what `restore-kernels N` does
([section 8.9](#89-restoring-kernels)). This is the replace method of
[appendix 17.5](#175-manual-rollback-replace-method), automated. After the reboot into the rolled-back system,
`rollback --finish` deletes the old root and the kernel files the rolled-back root has no modules for. When the
rolled-back system does not work, `rollback --undo` puts the old root back instead.

**Which snapshot.** `limen rollback N` works in a normal boot and in a snapshot boot of any snapshot. `limen rollback`
without a number rolls back to the booted snapshot, so it needs a snapshot boot whose N is known
([section 8.8](#88-booted-into-a-snapshot)). In a normal boot it fails with
`not booted into a snapshot, name one: limen rollback <N>`, and in a snapshot boot whose N is unknown with
`booted into a snapshot whose number limen cannot tell, name it: limen rollback <N>`. Both exit 2. More than one
number, `--force`, a number together with `--finish` or `--undo`, and `--finish` together with `--undo` are usage
errors.

**Names.** The root subvolume is the path P in the `subvol=` of the last `rootflags` in `${<cmdline_macro>}`, which
check 2 of `restore-kernels` already requires, for example `/@`. Every kernel entry boots P, so P is what the rollback
replaces. The old root gets P's name with `.old` appended, in the same directory: `/@.old`. N's snapshot
subvolume is `<snapshots subvolume>/N/snapshot` ([section 8.2](#82-snapshot-subvolume-paths)). All three paths are
relative to the top level of the btrfs file system that holds `snapshots_dir`.

**Checks**, under the lock and before anything changes, in this order. The first check that fails ends the run with
`…, nothing was changed`:

1. Snapshot support is active ([section 8.1](#81-when-snapshot-support-is-active)), with its reason otherwise. This
   also refuses a `--root` that does not resolve to `/`.
2. Checks 1 to 5 and 7 of `restore-kernels N`. Check 6 does not fail: a kernel file that differs from N's is
   replaced, as with `--force`. Rolling back is the deliberate act, and the dry run shows which files get replaced.
3. The snapshots subvolume lies outside P. With the nested layout, `/.snapshots` is inside the root subvolume, and
   the swap would move every snapshot into `<P>.old` with the old root:
   `rollback needs the snapshots in a subvolume of their own, outside /@, see limen's README`.
4. In a normal boot, `/` is P: `the running root is /@root, but ${CMDLINE} boots /@`. The last `rootflags` of
   `/proc/cmdline` names P too, because only then does limen recognize the time until the reboot (the replaced-root
   state below). A boot from an entry edited in Limine's menu, or one that names the root by `subvolid=` only, fails:
   `this boot was not started with rootflags=subvol=/@, roll back from an unedited entry or a snapshot entry`. The
   replaced-root state ends the run before this check, with its own message.
5. On the top level, P is a subvolume, N's snapshot subvolume exists, and `<P>.old` does not:
   `/@.old exists from an earlier rollback, run 'limen rollback --finish' to delete it, or 'limen rollback --undo' to swap it back`.

Subvolumes nested in P, for example container storage, are not part of any snapshot. They stay in `<P>.old`. The
new root has an empty directory in place of each one that existed when N was taken, and nothing in place of one made
later ([appendix 17.8](#178-step-0-exchanging-the-root-subvolume-verified)). That is no reason to refuse. The run and the dry run name each one
in a warning: `/@/var/lib/machines is a subvolume, which snapshot 4 does not contain, it stays in /@.old`.
systemd makes `/var/lib/machines` and `/var/lib/portables` as such subvolumes at its first boot. They are empty
unless they hold `systemd-nspawn` containers or portable services, and the README has them replaced by plain
directories before the first rollback, which systemd leaves alone.

**The run**, after the checks:

1. Copy N's kernel files into the store under temporary names and verify them, as `restore-kernels` stages them,
   without renaming them into the ESP root yet.
2. Make a writable snapshot of N's snapshot subvolume as `<P>.old`.
3. Exchange the names `<P>` and `<P>.old` in one atomic rename, then sync the btrfs file system. `<P>` is now the
   copy of N, and `<P>.old` is the old root.
4. Keep the kernel files that N's files replace, the ones whose digest differs from N's. The rollback marker
   ([section 5.3](#53-state-on-the-esp)) that lists them is written through a temporary file in the store, which is
   synced, renamed to `<esp>/limen/rollback`, and synced again with both directories. Then each replaced file is
   renamed into the store under its digest, after which the ESP root, the file and the store directory are synced.
   A file whose digest the store holds already stays, and the rename in step 5 replaces it. A run that replaces no
   file writes no marker. It deletes a marker left over from an earlier rollback instead, if there is one, and
   syncs `<esp>/limen/`.
5. Rename the staged files into the ESP root and write limine.conf, as `restore-kernels` does. The kernels block is
   rendered against N's modules, and the snapshots block stays as it is.

Without step 4, the rollback would overwrite the old root's kernel files, often its initramfs of a kernel version
that both roots have, and `rollback --undo` could not boot the old root with them again. Renaming them instead of
copying them keeps the space a rollback needs at N's two files. A marker found at step 4 is left over from an
earlier rollback, for example one whose `<P>.old` was deleted by hand: check 5 refuses while `<P>.old` exists, so no
other rollback can still be undone. A run that keeps files replaces it, and a run that keeps none deletes it, so the
marker never lists files of another rollback for `--undo` to put back or for the store to keep. The marker of the
rollback in progress is deleted only by `rollback --undo` and `rollback --finish`.

The copy is made under the name `<P>.old` and then exchanged with P, so P names a subvolume at every moment, and
no power cut leaves the normal entry without a root to mount. A failure in steps 1 to 3 deletes what the run made,
the staged files and the copy, and nothing is changed. A failure to write or delete the marker, or in step 5 of a
run that keeps no file, before the new limine.conf is renamed into place exchanges the names back, syncs, deletes
the copy and the staged files not yet renamed, and names the kernel files it restored already, as `restore-kernels`
does. limine.conf is then unchanged. If putting the old root back fails, the message says where everything is:
`could not restore /boot/vmlinuz-6.18.60_1: <reason>, and could not put the old root back: <reason>, /@ is a copy of snapshot 4 and /@.old is the old root, boot snapshot 4's entry and run 'limen restore-kernels --force 4'`.

Once the marker is in place, the rollback stands. The marker is the one record of the files that move, so the run
does not take the exchange back with files already in the store. A later failure before the new limine.conf is in
place keeps the exchange, prints the lines of the swap and of the files it kept and restored, and fails with a
message that points to both ways on:
`snapshot 4 is the root now, but could not keep /boot/initramfs-6.18.60_1.img in the store: <reason>, /boot/EFI/limine/limine.conf is unchanged, boot snapshot 4's entry and run 'limen restore-kernels --force 4' to finish the rollback, or 'limen rollback --undo' to take it back`.
`restore-kernels` keeps the files that the marker lists before it overwrites them
([section 8.9](#89-restoring-kernels)), so finishing the rollback that way loses nothing that `--undo` needs.

Once the new limine.conf is in place, the rollback stands in any run: it renders the kernels for N's modules, which
the old root may not have, so a later failure, such as the sync after the rename, keeps the swap. limen then prints
the lines of a run that succeeded, whose closing lines still apply, and fails with
`snapshot 4 is the root now, but <what failed>`.

When the sync right after the exchange fails twice, limen cannot tell whether the file system kept the exchange, so
if putting the old root back fails too, the message says that `/@` may be either root after the reboot and points to
`limen rollback --undo` in snapshot N's entry, which renders the kernels for whichever root ends up as P.

**With `secure_boot = yes`.** `rollback`, `rollback --undo` and `rollback --finish` write limine.conf with the store
copies and enroll the Limine binaries for it, as `restore-kernels` does ([section 8.9](#89-restoring-kernels)). The
binaries are prepared with limine.conf's new text and its backup ([section 6.3](#63-writing)) before the first change,
the copy of N or the first file put back, so a failure there, signing included, stops the command with nothing
changed. A failure after an enrolled binary landed and before limine.conf did leaves a binary that stops Limine at the
next boot, so the message says so and names the command to run before rebooting, in place of the one to run from
snapshot N's entry:
`could not sync /boot/EFI/limine/limine_x64.efi after writing it: input/output error, restored /boot/vmlinuz-6.18.60_1 and /boot/initramfs-6.18.60_1.img already, /boot/EFI/limine/limine.conf is unchanged and /@ is the old root again, and a Limine binary is enrolled for the limine.conf that was not written, which stops Limine at the next boot, run 'limen rollback 4' again before rebooting`.
Where the rollback stands, or the old root could not be put back, that command is `limen restore-kernels --force N`.
Where the copy of N could not be deleted, it is `limen rollback --undo`, which makes the copy the root and so
finishes the rollback, as a rollback refuses while the copy exists and `--finish` runs in a normal boot only. An undo
names `limen rollback --undo` again, or twice when the names could not be exchanged back, and `--finish` names
itself.

A power cut between steps 3 and 5 leaves `<P>` as the copy of N while the normal entry still boots the newest
kernel, which N may have no modules for. N's snapshot entry still boots, and `limen restore-kernels --force N` in that
boot finishes the rollback. A cut after a replaced file moved into the store and before N's file is renamed into its
place leaves that name absent, so the normal entry has no kernel. N's snapshot entry still boots, and the same
command finishes the rollback, or `limen rollback --undo` there takes it back. On FAT, moving a file into the store
syncs the ESP root before the store, so a cut during the move can leave the file in neither directory, and `--undo`
then refuses with `cannot undo, the store copy of /boot/initramfs-6.18.60_1.img is missing`. A cut while the marker
is written leaves at most a temporary file in the store. A power cut before step 3 leaves at most an unused copy as
`<P>.old`, which `rollback --finish` deletes, and staged files in the store. The next run deletes temporary files in
the store ([invariant 10](#121-safety-invariants)).

**Asking first.** After the checks and before the run, `rollback` prints the lines of its dry run, the warnings
included, such as those of [section 6.4](#64-efi-binaries) for a Limine candidate that cannot be read, without the
new limine.conf, and asks `limen: roll back to snapshot 4? [y/N] ` on stderr. `--finish` asks
the same way, `finish the rollback?`, when it deletes something. `y` or `yes`, in any case, goes on with the run.
Anything else, or the end of input, fails with `not confirmed, nothing was changed`. The lines after a yes leave out
what the plan already showed: the warnings, the files that already match and the default kernel. When stdin is not a terminal, limen does not read it and
refuses with exit 2, `stdin is not a terminal, add --yes to roll back without asking, nothing was changed`
(`to finish` for `--finish`), unless `-y` or `--yes` is given, which goes on without asking. `--yes` applies to every
form of `rollback` and to no other command. The question waits under the lock, so a kernel hook that runs meanwhile
waits for the answer, up to the lock timeout. `--undo` and `--dry-run` never ask.

**The btrfs side** goes through the kernel's btrfs interface, and no program runs
([invariant 7](#121-safety-invariants)). limen mounts the top level (`subvolid=5`) of the file system as a detached
mount (`fsopen`, `fsconfig`, `fsmount`), which no other process sees and which goes away when limen closes it or
exits, crashes included. The source is the device of the `snapshots_dir` mount in mountinfo. The copy is
`BTRFS_IOC_SNAP_CREATE_V2` without the read-only flag, the exchange is `renameat2` with `RENAME_EXCHANGE`, the sync
is `syncfs`, and `--finish` deletes with `BTRFS_IOC_SNAP_DESTROY_V2`. Nested subvolumes are listed with
`BTRFS_IOC_GET_SUBVOL_ROOTREF` and named with `BTRFS_IOC_INO_LOOKUP_USER`, and the default subvolume's id is the
`default` entry of the root tree (`BTRFS_IOC_TREE_SEARCH`). As with `statfs`
([section 4.1](#41-standard-library-pointers-verified-against-the-0171-source)), each ioctl gets a local
`extern struct` matching the kernel's, all in one small file. The btrfs default subvolume, and every subvolume other
than P and `<P>.old`, stay as they are.

**Until the reboot.** After a rollback from a normal boot, the running system is still the old root, now named
`<P>.old`. A `sync` in that window would render the kernels block against the old root's modules again, and make
the default a kernel that the new root has no modules for. limen recognizes this from the boot itself: in a normal
boot whose `/proc/cmdline` names the root subvolume in its last `rootflags`, the `subvol=` option of the `/` mount in
mountinfo names a different one. btrfs computes that option from the subvolume's current name every time mountinfo
is read (`btrfs_show_options` in `fs/btrfs/super.c`), so after the exchange it reads `/@.old`. This is the
**replaced root** state. Every command that refuses in snapshot mode refuses in it too, and so do `rollback` and
`rollback --finish`, with `the running root is /@.old now, reboot first, the ESP was not changed`. The entry points
exit 0, as in snapshot mode. `list` shows `booted   normal (kernel V), the root was replaced, reboot first`, and
`verify`, `restore-kernels` and `rollback --undo` work. The state needs no marker file and ends with the reboot. It also covers a
rollback done by hand from a normal boot.

**Output:**

```
$ doas limen rollback 4
limen: would replace /@ with a writable copy of /@snapshots/4/snapshot and keep the old root as /@.old
limen: would restore /boot/vmlinuz-6.18.60_1 and /boot/initramfs-6.18.60_1.img from snapshot 4
limen: kernel 6.18.60_1 is the default, no other kernels
limen: warning: skipped /boot/vmlinuz-6.18.67_1: no modules for 6.18.67_1
limen: roll back to snapshot 4? [y/N] y
limen: snapshot 4 is the root now, the old root is /@.old
limen: restored /boot/vmlinuz-6.18.60_1 and /boot/initramfs-6.18.60_1.img from snapshot 4
limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old
limen: reboot into the Linux entry now, changes made before the reboot stay in /@.old
limen: once you have checked the rolled-back system, run 'limen rollback --finish' to delete /@.old, or 'limen rollback --undo' to put it back
```

The host-only initramfs may keep the old root's subvolume id until it is rebuilt, which the `rootflags=subvol=` of
`${<cmdline_macro>}` overrides, so no rebuild is needed.

A run that keeps files says so after the swap line, `limen: kept /boot/initramfs-6.18.60_1.img in the store for
rollback --undo`, and its dry run and question before the restore lines, with `would keep`.

The log line names N, the restored files and the old root, and counts the kept files, as in `rolled back to 4, the
old root is /@.old, restored initramfs-6.18.60_1.img, kept 1 file`. With `--dry-run` it prints what it would copy,
swap, keep, restore and replace, the warnings, and the new limine.conf, and changes nothing. It takes no lock, but
it needs root: the checks look at the top level of the btrfs file system, which only root can mount.

**`rollback --finish`** ends a rollback once the rolled-back system works. It needs root, the lock, a normal boot that
is not in the replaced-root state, and active snapshot support, and it finds P and the top level as `rollback` does.
`/` must be P, with the first message of `rollback`'s check 4, so that a boot of `<P>.old` by hand, to recover a
file from the old root, never deletes the root it runs from.
It plans:

- deleting `<P>.old` if it exists. A `<P>.old` that is not a subvolume fails the run. So does one that holds
  nested subvolumes, which the kernel would refuse to delete, and the message names them:
  `/@.old/var/lib/machines is a subvolume, move it into /@ or delete it, nothing was changed`. btrfs also refuses to
  delete the file system's default subvolume, which is the old root's id when the default was set to the root
  subvolume: `/@.old is the default subvolume of the file system, make /@ the default first with 'btrfs subvolume set-default /', nothing was changed`.
  These checks come before any change, so `--finish` never fails halfway on them.
- deleting the vmlinuz and initramfs files in the ESP root of each version that the running root has no modules
  for, as the kernel layout recognizes them. These are the kernels `sync` skips with a warning. No package of the
  rolled-back root owns them, so nothing else would remove them, and the space they hold would push out snapshot
  entries.
- everything `sync` does. The deleted kernel files count as freed bytes in step 5 of planning
  ([section 8.5](#85-space-guard-and-pruning)), and `reserve = auto` is computed without them.
- deleting the rollback marker ([section 5.3](#53-state-on-the-esp)), if there is one. Once the rollback is
  finished, nothing puts the files it lists back, so the garbage collection of the same run deletes the store files
  that no record uses.

limine.conf is written first, and its kernels block names none of those files. Then the kernel files and whatever
`sync` deletes go, then the marker, and `<P>.old` goes last. Output is `deleted /boot/vmlinuz-6.18.67_1 and /boot/initramfs-6.18.67_1.img (no modules for 6.18.67_1)`,
then `deleted the old root /@.old`, then the lines of `sync`. Before it deletes anything, it asks
`finish the rollback? [y/N]`, as described under **Asking first.** With nothing to delete, it neither asks nor needs
`--yes`, says `nothing to finish` before the lines of `sync`, and exits 0. If deleting `<P>.old` fails, limen prints what it
deleted and the lines of `sync`, then fails with
`could not delete the old root /@.old: <reason>, run 'limen rollback --finish' again to delete it`. `--dry-run`
behaves as for `rollback`. `list` run as root in a normal boot shows a rollback line while `<P>.old` exists
([section 10](#10-command-line-interface)).

**`rollback --undo`** is the way back when the rolled-back system does not work. It puts the kernel files that the
rollback replaced back from the store, exchanges `<P>` and `<P>.old` again, and renders the kernels block for the
modules of the root that ends up as P. Until `--finish` has run, the old root's other kernel files are still in the
ESP root, so the old root boots its own kernels again. `<P>.old` then holds the copy of N, which `--finish` deletes
after the reboot, together with the kernel files that the old root has no modules for. A rollback to another
snapshot is possible again after that.

It needs root and the lock, and runs in a snapshot boot, in the rolled-back system, and in the replaced-root state,
where it is how to take back a rollback before the reboot. It checks, before any change:

1. Checks 1 and 3 of `rollback`, and checks 1 and 2 of `restore-kernels`: active snapshot support, the snapshots
   outside P, a limine.conf that parses, and P named by path in `${<cmdline_macro>}`.
2. In a normal boot, `/` is P and the last `rootflags` of `/proc/cmdline` names P, as in check 4 of `rollback`, or,
   in the replaced-root state, `/` is `<P>.old`.
3. On the top level, P and `<P>.old` are both subvolumes: `no rollback to undo, /@.old does not exist`.
4. The rollback marker, if there is one, parses ([section 5.3](#53-state-on-the-esp)). Each file it lists whose
   name in the ESP root holds another digest, or nothing, has a copy in the store under the listed digest, which
   limen hashes: `cannot undo, the store copy of /boot/initramfs-6.18.60_1.img is missing` (or `is damaged`). The
   ESP has room for the largest of these copies:
   `not enough space on /boot to put back /boot/initramfs-6.18.60_1.img: 1 MiB short`. A file whose name holds the
   listed digest already is back, and needs nothing from the store. With `secure_boot = yes`, the store copies of
   the kernels block that the undo renders need room too, together with the files put back and without the
   reserve, as in check 7 of `restore-kernels`: `not enough space on /boot to undo the rollback: 1 MiB short`.
5. A kernel in the ESP root, as it is once those files are back, has modules in `<P>.old`, read through the
   top-level mount: `no kernel in /boot has modules in /@.old`.

Then it copies each of those files from the store back to its name in the ESP root, as `restore-kernels` copies: a
temporary file in the store, verified, then renamed over the name, with its syncs. Then it exchanges the names,
syncs the btrfs file system, writes limine.conf with the kernels block rendered for the new P's modules, and deletes
the marker last, syncing `<esp>/limen/`. Like `restore-kernels`, it leaves the snapshots block, the EFI binary, the
records and the store alone, so the store copies stay until a later run's garbage collection finds them unused.
`secure_boot = yes` makes the same exceptions as for `restore-kernels`, see above. A
failure while copying stops the run before the exchange: the roots are as they were, and the message names the files
put back already and ends with `run 'limen rollback --undo' again`. That run completes the undo, because the files
already back are skipped, and until then the ESP can hold files of both roots. A failure after the copies and before
the new limine.conf is renamed into place exchanges the names back. A later failure keeps the exchange, prints the
lines of a run that succeeded and fails with `/@ and /@.old are exchanged, but <what failed>`. Without a marker,
after a rollback by an older limen or by hand, there is nothing to put back. A file such a rollback replaced, often
the initramfs of a kernel version that both roots have modules for, then stays snapshot N's copy, which boots.

```
$ doas limen rollback --undo
limen: /@ is the root that was /@.old, and /@.old is the root it replaced
limen: kernel 6.18.67_1 is the default, other: 6.18.60_1
limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old
limen: reboot into the Linux entry, then run 'limen rollback --finish' to delete /@.old
```

A run that puts files back says so after its first line, `limen: put back /boot/initramfs-6.18.60_1.img from the
store`, and its dry run with `would put back`. The log line counts them, as in
`exchanged /@ and /@.old, put back 1 file`.

In the replaced-root state, the old root is the running one, so the exchange ends that state, and the closing line
leaves out the reboot, as in `limen: run 'limen rollback --finish' to delete /@.old`. The files go back before the
exchange and the marker goes last, so a run that stops before the exchange, run again, finds the files back already
and ends where it would have ended. A power cut between the exchange and the new limine.conf leaves P and the kernel
entries out of step. Each `--undo` swaps and then renders for the root that ends up as P, so two more runs from a
snapshot boot end where the interrupted one would have: the first exchanges back and deletes the marker, and the
second exchanges again without one. `--dry-run` behaves as for `rollback`.

The README's [Rolling back to a snapshot](../README.md#rolling-back-to-a-snapshot) describes `limen rollback` and
`--finish`, with their requirements and caveats. The commands of the manual procedure leave the README, and
appendix 17.5 keeps them as the verified reference. One caveat: limen lives in the root subvolume, so after the
reboot the limen that runs, the kernel hook and the snapper plugin included, is the one snapshot N had. When N is
older than `rollback`, update limen in the rolled-back system before running `--finish`.

## 9. Integration: kernel hook and snapper plugin

With `secure_boot = yes`, the kernel hooks and the snapper plugin run sbctl through limen whenever they rewrite a
signed Limine binary ([section 6.4](#64-efi-binaries)). Without `PATH`, as under snapperd, sbctl is found in the usual
directories. A signing failure is a real failure, exit 1 for the plugin, and changes nothing.

With `secure_boot = yes`, an initramfs rebuilt outside these hooks reaches the kernels block at limen's next run, a
kernel hook, a snapshot or a `limen sync`. Until then the kernel's entry boots the store copy from before the rebuild
([section 7](#7-kernel-entries)). On Void, a package with the `initramfs-regenerate` trigger, such as `nvidia-dkms`,
rebuilds every initramfs through dracut's kernel hook alone, and xbps has no hook that runs after a transaction. On
Arch, mkinitcpio's own pacman hook rebuilds on firmware, systemd, cryptsetup, dkms and `modprobe.d` changes, where
limen's does not fire. With snap-pac, the snapshot after the transaction comes after mkinitcpio's hook, so the snapper
plugin names the rebuilt initramfs before the transaction ends. limen adds no hooks for these rebuilds.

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
an image build chroot), in snapshot mode and in the replaced-root state ([section 8.11](#811-rolling-back)). `ROOTDIR` is `.` and the working directory is the target root, so
`--root .` resolves to `/` on a normal update and snapshot support stays active.

xbps does not act on the hook's exit code: `xbps-install` exits 0 when `60-limen` exits 1, and the package stays
installed (**verified** in the test VM, with the refusal of an enrolled binary). A failure such as sbctl missing with
`secure_boot = yes`, or the refusal of an enrolled binary with it off ([section 6.4](#64-efi-binaries)), then shows
only in xbps's output and limen's log ([section 9.3](#93-logging)). The run changed nothing, so limine.conf keeps the
text the binaries are enrolled for and the previous entries still boot. The new kernel gets its entry from the first
`limen sync` after the cause is fixed.

When the hook cannot read the snapshot data (a malformed record, an unreadable store), it copies the snapshots
block through unchanged and still updates the kernel entries, so a kernel change reaches the menu. The snapshot data
alone does not make the hook fail; its exit code is whatever the kernel part decides.
It prints `limen: warning: could not read <path>: <reason>, snapshot entries were left as they are` and appends
`, snapshot entries left as they are (could not read <path>: <reason>)` to its log line. `sync`, `capture`,
`eliminate` and the snapper plugin still fail on the same problem.

`kernel-hook` accepts and ignores any arguments: xbps passes the package name and version, other
distributions' hook mechanisms pass other things, and limen rebuilds from state either way. Only the
script in `dist/void/` and the hook in `dist/arch/` are distribution-specific; another distribution gets its own
directory next to them.

On Arch the hook is `dist/arch/hooks/95-limen.hook`, a pacman hook:

```ini
[Trigger]
Type = Path
Operation = Install
Operation = Upgrade
Operation = Remove
Target = usr/lib/modules/*/vmlinuz
Target = usr/share/limine/BOOT*.EFI

[Action]
Description = Updating limen's boot entries...
When = PostTransaction
Exec = /bin/sh -c 'for limen in /usr/local/bin/limen /usr/bin/limen; do [ -x "$limen" ] && exec "$limen" kernel-hook; done; exit 0'
```

The second target makes a limine upgrade run `sync`, which updates the Limine binaries on the ESP ([section 6.4](#64-efi-binaries)).

pacman runs `Exec` without a shell, so the loop is wrapped in `/bin/sh -c`. It runs hooks inside the target root,
so no `--root` is passed. The `95-` prefix orders it after the `90-` install hooks of mkinitcpio and dracut, which
put `vmlinuz-<pkgbase>` and `initramfs-<pkgbase>.img` on the ESP. Both generators' remove hooks are `60-`
PreTransaction hooks, so by the time limen runs the files of a removed kernel are gone.

**The kernel guard.** A kernel package change in a snapshot boot, or after `rollback` but before the reboot that
finishes it, would make the generators' hooks copy or delete the ESP kernel files that the normal entry boots, and the
normal boot would be left without matching modules. `dist/arch/hooks/00-limen-guard.hook` runs `limen kernel-guard`
as a PreTransaction hook with `AbortOnFail`, so pacman aborts before anything changes when the guard refuses:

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
Exec = /bin/sh -c 'for limen in /usr/local/bin/limen /usr/bin/limen; do if [ -x "$limen" ]; then "$limen" kernel-guard; [ $? -ne 1 ]; exit; fi; done; exit 0'
AbortOnFail
```

`AbortOnFail` aborts the transaction on any non-zero status, so the hook fails only when `kernel-guard` exits 1, its
refusal. Any other status lets the transaction through: a crash, or an older limen that does not know the command,
must not block kernel updates in a normal boot.

`kernel-guard` accepts and ignores any arguments, takes no lock, needs no root and writes no log. It exits 1 with
`limen: kernel packages cannot change in a snapshot boot, they would replace the kernel the normal entry boots, boot that entry first`
in a snapshot boot, volatile root included, and with
`limen: kernel packages cannot change before the reboot that finishes the rollback, reboot first` while the root
is replaced. Every other state exits 0 without output: a normal boot, a root that is not the running system, no
mountinfo, and a config or state that cannot be read. It only refuses what it positively recognizes, so a broken
limen never blocks package changes on a normal boot.

The `00-` prefix runs it before snap-pac's `05-` pre snapshot and the generators' `60-` remove hooks, so nothing is
snapshotted or deleted before the refusal. The trigger matches `usr/lib/modules/*/vmlinuz`, which only a kernel
package ships. An upgrade that only rebuilds the initramfs, such as one of a driver or firmware package, does not
touch that path and passes.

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

How snapper calls it is **verified** in the test VM
([appendix 17.7](#177-step-0-how-snapper-calls-plugins-verified)). snapper runs plugins as root: through D-Bus,
snapperd runs them, also when an unprivileged user asked; with `--no-dbus`, the snapper client does. Every
create, modify and delete calls each plugin three times per snapshot, `<op>-snapshot-pre`, `<op>-snapshot` and
`<op>-snapshot-post`, with exactly `<action> <subvolume> <fstype> <number>`: one number per call, also for a
range delete or a cleanup. The snapshot's type and description are not in the arguments; limen reads
`info.xml`. Under snapperd the environment has no `PATH` and the working directory is dbus's, which is why the
script runs limen by absolute path.

limen acts only on the three `-post` actions, and only when `subvolume` equals `snapper_subvolume` (default `/`),
`fstype` is `btrfs` and the number is one decimal snapshot number:

| Action | limen does |
|---|---|
| `create-snapshot-post / btrfs N` | `capture N`, replacing a record N that already exists; for a type in `skip_types`, or when the capture is refused, remove record N if there is one and capture nothing |
| `delete-snapshot-post / btrfs N` | drop N's record, if there is one, then `sync` |
| `modify-snapshot-post / btrfs N` | `sync` (the description may have changed) |
| anything else, including every `-pre` and middle action | nothing, exit 0 |

At `create-snapshot-post`, `info.xml` holds the description and the snapshot subvolume is already read-only.
Any record N is stale then: snapper numbers a new snapshot after the highest existing one, so deleting the
newest snapshot frees its number for the next, and a record of the deleted one survives when its
`delete-snapshot-post` failed or the plugin was not installed yet. Its entry would boot the new snapshot with the
old one's kernel, so a refused capture (no room above the reserve, for the snapshot or for the store copies of the
installed kernels, no modules for a kernel on the ESP) still removes it in the same run and then exits 1, for example
with `not enough space on /boot for snapshot 5: 2 MiB short of the reserve of 262 MiB, removed the old entry of
snapshot 5`. Where the store copies find no room, the removal leaves the kernels block as it is. At
`delete-snapshot-post` the snapshot is already gone, so N's record goes even if an empty `/.snapshots/N` is left. A
missing record is no error.

Exit codes:

- **0 with no output** when the call does not apply:
  - another action, subvolume or fstype
  - not exactly one snapshot number
  - not running as root
  - no ESP, or no limine.conf unless `limine_conf` names one
  - a limine.conf without the snapshots pair, checked before anything else in limine.conf, so that installing the
    plugin before `limen init` never fails snapper
  - snapshot support off or inactive
  - snapshot mode or the replaced-root state ([section 8.11](#811-rolling-back))
  - a type in `skip_types`
  - a limine.conf write an enrolled Limine binary would not match ([section 6.4](#64-efi-binaries))

  Where the call got as far as the lock, the reason is in limen's log ([section 9.3](#93-logging)).
- **1** on a real failure: a capture refused by the reserve or `max_entries`, store copies of the installed kernels
  that find no room above the reserve ([section 8.5](#85-space-guard-and-pruning)), no kernel on the ESP with modules
  in the snapshot, an invalid `info.xml`, a malformed record, a broken limine.conf that has the snapshots pair,
  an I/O error. snapper then prints `Server-side plugin '/usr/lib/snapper/plugins/50-limen' failed.` and exits
  1, but still creates or deletes the snapshot. A snapshot left without an entry gets one with
  `limen capture N`; a record left behind by a failed delete is dropped by the next `sync` or plugin call.

snapper never shows a plugin's output; it only writes it to `/var/log/snapper.log`. So the reason for a failure
is in limen's log ([section 9.3](#93-logging)), except for failures before the lock, which write no log line: a broken
`/etc/limen.conf` (exit 2), an ESP that cannot be opened, the lock timeout. Their message is only in
`/var/log/snapper.log`.

Capture copies ~130 MiB when the kernel changed and nothing otherwise. snapper waits for the plugin with no
timeout, so this runs synchronously inside snapper; there is no need to background it. snapperd serializes
its D-Bus calls, but a `--no-dbus` client runs plugins alongside it, so the plugin takes limen's lock like every
mutating command ([section 12.3](#123-locking)).

### 9.3 Logging

Hook and plugin output is easy to miss: xbps prints it, but snapper never shows it to its caller and only writes
it to `/var/log/snapper.log`. Every mutating run that takes the lock appends one line to `/var/log/limen.log`
(timestamp, command, outcome, e.g. "captured 4 (kernel 6.18.67_1, 0 new bytes)", "dropped 1, 2",
"limine.conf unchanged"), also a plugin call that does not apply once it has the lock, with the reason (e.g.
"snapshot 6 is a post snapshot, which skip_types leaves out, nothing was changed"). Warnings and errors also go
to stderr. `/var/log` is its own subvolume here, so the log also survives a snapshot boot.

With `log = syslog` the line goes to `/dev/log` instead, as `<PRI>limen[PID]: <command>: <outcome>`. The facility
is user, and the severity is info for a run that exits 0 and err for any other. There is no timestamp, because the
receiver stamps each line itself and an RFC 3164 timestamp would have to be in local time. The socket is the
running system's `/dev/log`, also under `--root`, because the logger that matters runs on this system. When
nothing receives the line, because the socket is missing, stale or full, limen writes the line to the file instead
and warns, once. If the file cannot be written either, that one warning names both failures. It never waits on the
receiver.

### 9.4 Installation

`dist/` holds every non-binary file, grouped by distribution or tool:

```
dist/void/kernel.d/post-install/60-limen       → /etc/kernel.d/post-install/60-limen
dist/void/kernel.d/post-remove/60-limen -> ../post-install/60-limen
dist/arch/hooks/00-limen-guard.hook            → /etc/pacman.d/hooks/00-limen-guard.hook
dist/arch/hooks/95-limen.hook                  → /etc/pacman.d/hooks/95-limen.hook
dist/snapper/plugins/50-limen                  → /usr/lib/snapper/plugins/50-limen
dist/dracut/limen.conf                         → /etc/dracut.conf.d/limen.conf
dist/arch/initcpio/install/limen-overlay       → /etc/initcpio/install/limen-overlay
dist/arch/mkinitcpio.conf.d/limen.conf         → /etc/mkinitcpio.conf.d/limen.conf
dist/limen.conf                                → /etc/limen.conf (all keys commented out, with defaults)
```

All of them ship in the repository and in the release archive (under `share/limen/`). The snapper plugin and
the dracut snippet and the two mkinitcpio files are only needed for snapshot entries.

`dist/dracut/limen.conf` is `add_dracutmodules+=" overlayfs "`. dracut's `overlayfs` module returns
255 from `check()`, so it is only included when requested, and it does nothing unless `rd.overlay` is on the
command line. With `rd.overlay=1` it puts the overlay over an ordinary block-device root, which is what a
snapshot entry boots ([section 8.6](#86-snapshot-command-line)). The snippet takes effect when the initramfs is
next generated, and a capture copies the initramfs that is on the ESP at that moment.

With mkinitcpio, `dist/arch/mkinitcpio.conf.d/limen.conf` appends the `limen-overlay` hook to `HOOKS`. The hook adds
the `overlay` module, `systemd-volatile-root.service` and its binary, and fails the build when `HOOKS` lacks
`systemd`, since the unit only runs in a systemd initramfs. Run `mkinitcpio -P` afterwards.

snapper's package on Void does not create `/usr/lib/snapper/plugins/`, so installing the plugin may need a
`mkdir -p` first ([appendix 17.7](#177-step-0-how-snapper-calls-plugins-verified)).

limen's build does not install into `/etc` or `/usr/lib`. On the target machine the user's chezmoi `system/`
tree deploys these files; it already holds an equivalent `etc/dracut.conf.d/overlayfs.conf`. An xbps-src
template is [Later](#15-later).

limen does not migrate from other tools: it expects a limine.conf the user maintains by hand and adds its
marker lines and macro to.

## 10. Command line interface

A sketch to start from; refine names and output while implementing, but keep the shape.

```
limen [options] <command> [arguments]

Commands:
  sync                 Rebuild limine.conf from the current state: update the EFI binaries, render the
                       kernels and snapshots blocks, drop records of deleted snapshots, prune to
                       max_entries and the space reserve, delete unreferenced store files.
  list                 Show kernels, snapshots with and without entries, store size, ESP free space
                       and reserve, and whether a snapshot is booted. --all also shows every entry
                       of limine.conf in Limine's menu order.
  init                 Add the kernels block and the command line macro to limine.conf, and the
                       snapshots block when snapshot support is active.
                       --cmdline <value> sets the macro's value (default: the running kernel's
                       command line).
  capture <N>...       Store the kernel and initramfs for snapper snapshot N and add its entry.
                       --force captures a snapshot again that already has an entry.
  eliminate <N>...     Remove the entry and record of snapshot N; the snapshot itself is kept.
  restore-kernels <N>  Copy snapshot N's kernel and initramfs back to the ESP root and make the
                       kernel entries match N's modules, for a rollback. --force replaces a
                       different file with the same name.
  verify               Re-hash the store files of the snapshot entries and check the kernel files
                       and the EFI binaries. --repair restores damaged store files from matching ESP
                       files, drops the entries it cannot repair and does what sync does.
  rollback [<N>]       Make a writable copy of snapshot N the root subvolume, keep the old root as
                       <root>.old and restore N's kernels (without N: the booted snapshot).
                       --finish, after the reboot, deletes the old root and the kernel files
                       the rolled-back root has no modules for. --undo puts the old root back.
                       --yes answers its question without asking.
  scan                 Print a Limine entry for each firmware boot entry of another system, to
                       paste into limine.conf. --protocol efi|efi_boot_entry writes every entry
                       in that form (default: efi_boot_entry for Windows, efi for the rest).

Integration entry points (called by the files in dist/, not meant to be typed):
  kernel-hook [<argument>...]   arguments are accepted and ignored
  kernel-guard [<argument>...]  arguments are accepted and ignored, exits 1 in a snapshot boot or before a
                                rollback's reboot
  snapper-plugin <action> <subvolume> <fstype> <number>

Options:
  -n, --dry-run        Print the planned file actions and the new limine.conf; change nothing.
  -c, --config <file>  Config file (default /etc/limen.conf; a missing default file means defaults).
  -r, --root <dir>     Operate on the system mounted at <dir> (default /). Snapshot support is
                       inactive unless <dir> resolves to /.
  -v, --verbose        Explain decisions (skipped kernels, pruned records, reserve computation).
  -h, --help
  -V, --version
```

`--version` also draws limen's icon with a short shimmer on stderr, ahead of the version line on stdout, when stdout
and stderr are both terminals, stderr's terminal is at least 16 columns wide and 9 rows tall (a size that cannot be
read counts as too small), `NO_COLOR` is unset or empty and `TERM` is set and not `dumb`. In every other case the
output is exactly `limen <version>` on stdout and nothing on stderr.

`limen` with no arguments at all prints the help on stdout and exits 0, as `--help` does. Options without a command
are a usage error.

Exit codes: 0 success or nothing to do (`capture` of snapshots that all have an entry already); 1 error (the
message says what was and wasn't changed); 2 usage or configuration error. `kernel-hook` and `snapper-plugin`
map "does not apply" cases to 0 as described in section 9. `verify` also exits 1 when it finds a problem, and
`verify --repair` when a problem is left that it cannot fix ([section 8.10](#810-verifying-the-store)). `rollback`
without a number exits 2 when no snapshot with a known number is booted, and `rollback` and a `--finish` that deletes
something exit 2 when stdin is not a terminal and `--yes` is not given ([section 8.11](#811-rolling-back)). `scan`
exits 0 also when it has nothing to print, and 1 when it cannot read the EFI variables
([section 6.5](#65-entries-for-other-systems)).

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

The first line is `booted   normal (kernel V)` or `booted   snapshot N (kernel V)`, with V from
`/proc/sys/kernel/osrelease` (`booted   snapshot (kernel V)` when N is unknown, and
`booted   normal (kernel V), the root was replaced, reboot first` in the replaced-root state of
[section 8.11](#811-rolling-back)). `list --root` leaves it out: the running system's boot says nothing about the
target. Run as root, on the running system, in a normal boot, with active snapshot support and a conf whose macro
names P by path, `list` mounts the btrfs top level and prints
`rollback <P>.old is left from a rollback, 'limen rollback --finish' deletes it, 'limen rollback --undo' swaps it back`
after the config line while `<P>.old` exists. When the top level cannot be mounted or read, the line reads
`rollback unknown: <reason>` and the run still succeeds. Otherwise there is no rollback line. The esp line names the
store's size and file count when the store has files. The snapshots section is there only when snapshot support is
active and limine.conf has the snapshots pair, and it shows what `sync` would render, taken from the same plan: each
entry's kernel, or `no entry` with the reason limen knows (`invalid info.xml`, `skip_types`,
`no modules for any kernel on the ESP`, or the reason `sync` would drop the record, such as `store file missing`). A
snapshot that was never captured shows a bare `no entry`. Dates are local time, or UTC with a `UTC` suffix when
`/etc/localtime` cannot be read. `list` takes no lock and needs no root.

Without root, `list` may be unable to read the snapshot data (a snapshot directory or `info.xml` that only root
can read, or limine.conf itself, in which case it does not know whether the snapshots pair exists). The `could not
read` line appears whenever `list` without root cannot read what it needs to show the snapshots, and names the file
it could not read. It then prints the rest, and the snapshots section is one line, `  could not read <path>: <reason>,
re-run as root to see the snapshot entries`, with the esp line's store size left out when the store cannot
be listed either. Only a permission error without root is handled this way: as root, or for any other read
failure, `list` fails naming the file as before.

`list --all` adds a `menu` section after the snapshots section, with every entry of limine.conf in Limine's menu
order:

```
menu
  1  Void Linux             linux            limen kernels     default
  2  Void Linux snapshots   2 sub-entries    limen snapshots
  3  Windows                efi
  4  Windows Boot Manager   efi_boot_entry
```

- The rows are in file order and only the top level is listed. A directory shows its number of sub-entries where the
  protocol would be, counting only those Limine shows, so it matches the jump in the numbers after an expanded
  directory. An entry without a protocol shows `no protocol`.
- The numbers are the ones Limine counts, so a `+` directory (expanded at startup) takes its visible sub-entries into
  the count and the next row jumps by that many. A numeric `default_entry` counts the same way.
- On UEFI, Limine hides an entry whose `protocol` is `bios` or `bios_chainload`, or whose `if_fw_type` is not `UEFI`.
  Such a row has no number and the note `hidden on UEFI`. A directory is never hidden.
- A row whose entry line lies between the markers of limen's kernels or snapshots block carries the tag `limen
  kernels` or `limen snapshots`. A block with no top-level entry line in it gets a row of its own at its place, with no
  number and the note `empty`, and a block holding only a `//` sub-entry still gets one. When a marker line appears
  twice, an END comes before its BEGIN, or the blocks overlap, no row is tagged and no block row is shown, since `sync`
  reports the problem.
- When neither `default_entry` nor `remember_last_entry` is set, row 1 gets the note `default`, or `default,
  directory` when it is a directory, since Limine selects a directory at startup but never boots it on its own. The
  header is `menu` plus the options that are set, for example `menu, remember_last_entry: yes, default_entry: 3`.
- A limine.conf that cannot be read without root makes the section one line, `  could not read <path>: <reason>,
  re-run as root to see the menu`, and the rest prints. As root, or for any other read failure, `list` fails naming
  the file. With no limine.conf, the config line says so and there is no menu section. A limine.conf with no entry
  lines and no limen block gives the line `  no entries`.

The menu shows the file as it is, while the kernels and snapshots sections show what `sync` would write, so the two
differ until the next `sync`. Not resolved: the values of `default_entry` beyond a number, `LimineLastBootedEntry`,
`LoaderEntryDefault`, `LoaderEntryOneShot`, `if_arch` and `if_loader_arch`. With `remember_last_entry`, Limine expands
the directories on the path to the remembered entry, so on that boot its numbers can differ from those `list --all`
shows.

Example `sync` output:

```
$ doas limen sync
limen: kernel 6.18.67_1 is the default, no other kernels
limen: dropped the entry of snapshot 3: snapshot deleted
limen: 1 snapshot entry, dropped 1 (snapshot deleted), removed 2 unreferenced store files (131 MiB)
limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old
```

Example `capture` and `eliminate` output:

```
$ doas limen capture 5
limen: captured snapshot 5 (kernel 6.18.67_1, 0 new bytes)
limen: kernel 6.18.67_1 is the default, no other kernels
limen: 2 snapshot entries
limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old
$ doas limen eliminate 2
limen: removed the entry of snapshot 2 (the snapshot itself is kept)
limen: kernel 6.18.67_1 is the default, no other kernels
limen: 1 snapshot entry, removed 2 unreferenced store files (131 MiB)
limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old
```

Mutating commands require root, except with `--dry-run`, which only needs read access. `rollback --dry-run` needs
root too, because its checks mount the top level of the btrfs file system ([section 8.11](#811-rolling-back)).

## 11. Configuration file

`/etc/limen.conf`, optional; every key has a default. Format: `key = value` per line, `#` starts a comment
line, surrounding whitespace is trimmed, an unknown key is an error (exit 2), so typos don't go unnoticed.

```
# esp = /boot
# limine_conf =                       # relative to esp; default: search (section 6.1)
# title =                             # default: PRETTY_NAME from /etc/os-release
# cmdline_macro = CMDLINE
# update_efi = yes                    # update the Limine binaries on the ESP from efi_dir
# efi_dir = /usr/share/limine         # for example a custom Limine build's bin directory
# secure_boot = no                    # keep enrolled and signed Limine binaries enrolled and signed (section 6.4)
# log = file                          # file (/var/log/limen.log) | syslog (/dev/log)
# snapshots = auto                    # auto | off
# snapshots_dir = /.snapshots
# snapper_subvolume = /               # the snapper plugin acts only on this config's subvolume
# skip_types =                        # snapper types capture leaves out: any of single, pre, post
# max_entries = 10                    # 0 = no limit
# reserve = auto                      # auto | MiB
# snapshot_cmdline_append =           # extra parameters for snapshot entries, after the overlay ones, no rootflags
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
4. With `secure_boot = no`, live kernel paths never get a hash suffix. Store paths always do.
5. limen never lets ESP free space drop below the reserve through its own writes, except through
   `restore-kernels` and `rollback`, which need only the free space for their copies, not the reserve. The next
   `sync` prunes back above it.
6. In snapshot mode, nothing on the ESP changes except through `restore-kernels` and `rollback`.
7. limen never runs snapper, btrfs or any other external program. `rollback` changes subvolumes through the
   kernel's btrfs interface instead ([section 8.11](#811-rolling-back)). The one exception is sbctl, run only with
   `secure_boot = yes`, only to sign a Limine binary limen rewrites whose copy on the ESP is signed, and never with
   `-s` ([section 6.4](#64-efi-binaries)).
8. A second run with no state change in between plans no actions.
9. limen only writes under `<esp>/limen/`, the two marker blocks of limine.conf (and, for `init`, the
   `${<cmdline_macro>}=` line and the kernels and snapshots marker lines), `limine.conf.old`, the Limine binaries
   under `EFI/` and next to limine.conf, `<esp>/vmlinuz-*` and `<esp>/initramfs-*.img` (written by `restore-kernels`
   and `rollback`, which also move the files they replace into the store, put back by `rollback --undo`, deleted by
   `rollback --finish`), `/var/log/limen.log` (with `log = syslog` it sends the line to `/dev/log` instead, and
   writes the file only when that fails), the lock file and, with `secure_boot = yes`, the temporary signing
   directory `/run/limen-sign`, removed after each signing. On btrfs it only creates `<root>.old` and exchanges it
   with the root subvolume (`rollback`, and `rollback --undo` exchanges them back), and deletes `<root>.old`
   (`rollback --finish`). It never writes EFI variables.
10. Leftover temporary files in `<esp>/limen/` from an interrupted run are deleted by the next mutating run
    (under the lock) that renders the snapshots block from the records. With `snapshots = off`, with inactive
    support or without the snapshots pair, limen leaves `<esp>/limen/` alone, leftovers included.
11. The root subvolume that `${<cmdline_macro>}` names exists at every moment of a rollback or its undo: the copy is
    made under `<root>.old`, and the two names are exchanged in one atomic rename.

Invariant 3 holds for the blocks limen renders. A snapshots block that is copied through while snapshot support
is inactive ([section 8.1](#81-when-snapshot-support-is-active)) is the user's, like everything outside the
blocks. In a block limen renders, a record whose store file is missing is dropped instead of rendered
([section 8.5](#85-space-guard-and-pruning)).

Invariants 3 and 5 pull in opposite directions when a run copies new store files and also deletes others, for
example a capture that prunes an older entry for space: copying first would let free space dip below the
reserve by the deleted bytes on the way. Such a run has two phases. First limine.conf is written without the
dropped entries and without the new ones, and the records and files it no longer names are deleted, including a
record that a capture replaces; then the new store files are copied, the records written, and limine.conf written
with the new entries. limine.conf never names a
missing file in between, free space never drops below the reserve, and `limine.conf.old` keeps the text from
before the run. If the second phase fails, limine.conf stays without the new entries and the message says so.

Between the phases, the directories the first phase deleted from (`store/` and `records/`) are synced. A deletion is
otherwise left unsynced, because one lost in a power cut is planned again by the next run. Here the second phase's
copies can be given the clusters the deletions freed, and on FAT a file's sync writes the allocation table but not
the directory entry of a deleted file. A power cut before the directory reached the device would leave the deleted
name pointing at clusters that now belong to the copy, and the next run would free them a second time: a file system
error, which remounts an ESP with `errors=remount-ro` read-only, or a corrupt copy.

### 12.2 Errors

Errors are plain sentences on stderr, prefixed with `limen:`, that name the file involved and state whether
anything changed, e.g. `limen: the '# END limen kernels' line is missing from /boot/EFI/limine/limine.conf,
nothing was changed`. Use Zig error unions internally and translate them to messages at the command
boundary. No stack traces in release builds for expected failures.

### 12.3 Locking

All mutating commands hold an exclusive lock on `/run/limen.lock` for their whole run (read state, plan,
execute). The kernel hook and the snapper plugin can fire at the same time (an hourly snapshot during a kernel
update), and while snapperd runs one plugin call at a time, a `snapper --no-dbus` client runs its plugins
alongside snapperd and other clients ([appendix 17.7](#177-step-0-how-snapper-calls-plugins-verified)). Wait up
to 60 seconds with `tryLock` polling, then fail. Read-only commands (`list`, `verify` without `--repair`, `scan`,
`--dry-run`) take no lock.

Known gap: xbps has no pre-transaction hook, so a snapshot taken while dracut is still writing a new
initramfs could capture a half-written file. Capture requires both files to exist, and hashing the source
twice only catches a file that changes between the two reads, not one that is already truncated. This is rare
enough to accept for now.

## 13. Testing

- **Unit tests** in each pure module (`test` blocks next to the code): version ordering, cmdline tokenizing
  and rewriting (quoted values, no `rootflags`, `rootflags` with `subvolid`, duplicate `rootflags`), mountinfo
  parsing (flat, nested, octal escapes, snapshot boot with overlay), info.xml extraction (entities, missing
  fields, `pre`/`post`), record round-trips and rejection of malformed records, config parsing, reserve and
  pruning arithmetic, firmware boot entry decoding and rendering (the reference machine's five `Boot####` variables
  from [appendix 17.9](#179-the-reference-machine) as fixtures, full hardware device paths, several File Path nodes,
  MBR partitions, malformed variables, odd descriptions).
- **Golden tests** in `testdata/`: an input limine.conf plus a state description produce an expected
  limine.conf. Cases: a stale kernels block next to hand-written entries; one and several kernels; no
  snapshots; several snapshots; pruning by `max_entries`; pruning by reserve; missing markers; duplicate
  markers; missing macro; empty macro; content outside the blocks containing things that look like markers or
  entries. Golden files make rendering changes visible in review.
- **Integration tests** against a temporary directory used as `--root`, with a fake ESP tree. They cover the
  executor (atomic writes, `.old` backup, store copies, gc, temporary file cleanup, idempotence) without root.
  Snapshot support is inactive under `--root`, so the golden cases test it by passing the running system's
  state (`/proc/self/mountinfo` and `/proc/cmdline`) in directly.
- **Fuzz tests** at the end of the pure modules (`test "fuzz: ..."`), on Zig's built-in fuzzer. Generated but
  realistic input goes to the readers of limine.conf, info.xml, mountinfo, os-release, the config file, records, the
  rollback marker, command lines, arguments, time zones, firmware boot entries and vmlinuz boot headers, and to the
  walk through an initramfs. Each fuzz test checks rules that hold for every input. The chief one: nothing outside
  limen's blocks changes. `zig build test` replays the saved inputs, `just fuzz run [limit]` fuzzes locally, and CI
  never fuzzes. The setup is described in test/fuzz/README.md and
  docs/superpowers/specs/2026-12-10-fuzzing-design.md.
- **Hash compatibility:** a test that hashes a fixture file and compares against the digest from `b2sum`
  (recorded in the test).
- **VM tests** in QEMU with UEFI (OVMF) and KVM. Each milestone's acceptance runs here, so experiments and reboots
  never happen on the target machine, which switches to limen only after the acceptance passes. limen maintains its
  own disk images, one per distribution or configuration variant. The first is Void, laid out like the target system
  (FAT ESP at `/boot`, flat btrfs subvolumes, limine), with a second kernel package in a local repository inside the
  image so kernel installs and removals work offline. The second is Arch, built from Arch's bootstrap tarball with
  its pacman in a chroot, with a FAT ESP at `/boot`, a btrfs root in `@`, mkinitcpio, limine, snapper and snap-pac.
  snapper's config `root` for `/` sits on an `@snapshots` subvolume mounted at `/.snapshots`, and snap-pac takes no
  snapshot until a scenario turns it on. It runs a `linux` from the Arch Linux Archive that is older than the
  mirror's, and its local repository holds the mirror's `linux` for an in-place upgrade, `linux-lts`, `dracut` and
  `tree` with their dependencies, all checked against the Arch Linux keyring. Images are built on the privileged CI
  runner (loop devices) only when their recipe changes; each test run boots one through a throwaway overlay and
  needs only QEMU. CI runs on a self-hosted Forgejo runner with nested virtualization. The harness is described in
  docs/superpowers/specs/2026-12-08-vm-test-harness-design.md. CachyOS was checked once on a local image built from
  CachyOS's installer defaults. Its recipe is in git history (`git log --diff-filter=D -- test/vm/cachyos`).
- **Secure Boot** in the test VMs. Both images boot OVMF's Secure Boot capable firmware, whose variables hold no keys,
  so Secure Boot stays off until a scenario makes keys with the image's sbctl and enrolls them. These scenarios set
  Secure Boot up as the README says, with `secure_boot = yes`, and reboot with it enforced:
  - `test/vm/void/scenarios/secure-boot.sh`: the kernel hook, an initramfs rebuilt by the `initramfs-regenerate`
    trigger, whose boot still loads the previous store copy, the `limen sync` that names the rebuilt one, a hand edit
    of limine.conf followed by `limen sync`, and a snapshot's entry. A second `limen sync` changes no file on the ESP,
    and a hand edit without a sync stops Limine on the checksum of limine.conf. The boots show that the hash limen
    enrolls is the one Limine computes.
  - `test/vm/void/scenarios/secure-boot-rollback.sh`: `limen rollback` in a boot of a snapshot's entry restores the
    snapshot's initramfs, which the VM boots, and boots again after `--finish`.
  - `test/vm/void/scenarios/secure-boot-no-sbctl.sh`: with sbctl moved away, a sync that has to sign fails, says that
    sbctl was not found and changes no file on the ESP. With sbctl back, the sync signs and the VM boots.
  - `test/vm/void/scenarios/secure-boot-turn-off.sh`: the steps of turning `secure_boot` off
    ([section 7](#7-kernel-entries)). With Secure Boot staying on, the VM boots the kernel entries' plain paths from a
    signed copy of the packaged Limine, which a limine update then leaves as it is, with the warning. The README's
    setup then turns the switch on again from that signed copy, and the VM boots with the binary enrolled and signed.
    With Secure Boot off, which `sbctl reset` stands in for, a plain copy boots, and limen updates it again.
  - `test/vm/arch/scenarios/secure-boot-pacman.sh`: with sbctl's pacman hook and snap-pac, reinstalling `limine`
    updates the binary, enrolls limine.conf and signs it. Reinstalling `mkinitcpio` rebuilds the initramfs through
    mkinitcpio's hook alone, and snap-pac's post snapshot has the kernels block name the rebuilt one before the
    transaction ends. Reinstalling `linux` runs sbctl's hook after limen's.

  `test/vm/void/scenarios/secure-boot-off.sh` sets no keys up: with an enrolled binary and `secure_boot` off, the
  kernel hook refuses the entry of a new kernel, which would break the enrolled hash, and the VM still boots.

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
- installing the second kernel package adds the other kernels directory, `xbps-remove` keeps its entry without the initramfs and `vkpurge rm` takes it away;
- the VM reboots into the default entry.

Then the target machine switches to limen.

**M2: snapshot entries.** Mountinfo and info.xml readers, store, records, `capture`, `eliminate`, the snapshots
block, pruning, the space guard, gc, snapshot mode, the snapper plugin, the initramfs seam with the `dracut`
variant, `dist/snapper/` and `dist/dracut/`, the rest of `list`. Before starting, install a throwaway plugin that only logs its
arguments, `id -u` and its parent process to a file, to learn how snapper 0.13.1 on Void calls plugins
(in the test VM; the findings are in [appendix 17.7](#177-step-0-how-snapper-calls-plugins-verified)).
Acceptance, in the test VM:

- `snapper -c root create -d test` adds an entry; booting it gives `/` as an overlay over
  `/@snapshots/N/snapshot`, which also proves that limine accepts limen's hash suffix and path lines
  (`test/vm/void/scenarios/snapshot-boot.sh` checks this);
- deleting the snapshot removes the entry, and the store files once nothing references them;
- with an artificially high `reserve`, a capture prunes the oldest record or fails with a clear message, and
  the ESP never drops below the reserve;
- in a snapshot boot, `limen sync` refuses and `limen list` shows the booted snapshot;
- after a day with the snapper setup from appendix 17.6, the menu holds the expected entries, `post`
  snapshots have none, and `/var/log/limen.log` shows no errors.

**M2.5: fuzzing.** Zig's built-in fuzzer, set up once (`zig build fuzz`, `just fuzz run`, saved inputs in
`test/fuzz/corpus/`). Fuzz tests for the readers and rewriters of M1 and M2: limine.conf block replacement, the
snapshot command line, records, the config file, arguments, os-release, info.xml, mountinfo and local time.
Acceptance: `just fuzz run 1M` finds no crash. From M3 on, new pure code comes with its fuzz test.

**M3: recovery.** `restore-kernels`, the `rootflags` warning (section 7), and the rollback procedure in the
README, tested end to end in the test VM with a scratch snapshot. Acceptance, in the test VM:

- after snapshot N, a kernel change that removes N's kernel from the ESP and its modules from `/`, a boot of N's
  entry and the swap of [appendix 17.5](#175-manual-rollback-replace-method), `limen restore-kernels N` restores
  N's kernel and initramfs and makes the newest kernel N has modules for the default, normally N's own
  (`test/vm/void/scenarios/manual-rollback.sh`);
- the next boot runs N's kernel on the new `@` with N's files, and `limen sync` changes nothing;
- after the initramfs is regenerated, the system boots again.

**M4: verify.** `verify` and `verify --repair` ([section 8.10](#810-verifying-the-store)): hashing the store files
and their ESP sources in the reading step, with the file's cached pages dropped first, damaged files in step 3 of
planning with the restore as a store copy, the report and its exit code, and the directory sync between the two
phases ([section 12.1](#121-safety-invariants)), which also changes the two-phase runs of `capture` that exist today
and gets a release note of its own. Golden cases for `verify --repair`, with store files whose content does not match
their record's digest, make restores and drops visible in review. No test can cut the power inside the window the
directory sync closes, so it is argued in a comment, not tested. Acceptance, in the test VM:

- after snapshot N is captured, one byte of N's initramfs store file is changed on the partition itself, beneath the
  file system, while the page cache still holds the file as captured: `limen verify` names the file and the ESP file
  that can restore it and exits 1, `limen verify --repair` restores it, the next
  `limen verify` exits 0, and N's entry boots, which shows that the restored file passes Limine's hash check;
- after a kernel change that removes N's kernel from the ESP, a truncated store file of N cannot be restored:
  `limen verify --repair` drops N's entry, deletes the file and exits 0, and the next `limen sync` changes nothing;
- an emptied live initramfs is reported, `limen verify --repair` leaves it alone and exits 1;
- in a snapshot boot, `limen verify` works and `limen verify --repair` refuses.

**M5: rollback.** `rollback`, `rollback --finish`, `rollback --undo` and the replaced-root state
([section 8.11](#811-rolling-back)):
the btrfs calls in `src/btrfs.zig`, the restore planning of `restore-kernels` with its copies split into staging and
publishing, the README section. M5 builds on M4: `verify --repair` is among the commands that refuse in the
replaced-root state. The btrfs calls need root and a btrfs file system, so the VM tests cover them. The
pure parts (the names, the checks, the files `--finish` deletes, the replaced-root detection from mountinfo and
`/proc/cmdline`) get unit tests and fuzz tests (M2.5), and golden cases cover `--finish`'s plan.

Before any code, a rollback by hand in the test VM, from a normal boot and from a snapshot boot of N, confirmed what
section 8.11 relies on: btrfs exchanges two subvolumes in one `renameat2`, and the `/` line of `/proc/self/mountinfo`
names the new path at once, so the replaced-root state needs no marker file
([appendix 17.8](#178-step-0-exchanging-the-root-subvolume-verified)).

Acceptance, in the test VM:

- from a normal boot, after snapshot N and a kernel change that removes N's kernel from the ESP and its modules from
  `/`: `limen rollback --dry-run N` shows the plan and changes nothing. `limen rollback N` replaces `/@` and keeps
  `/@.old`. Until the reboot, `limen sync` refuses and the kernel hook exits 0 with the warning. After the
  reboot, the system runs N's root with N's kernel, and `limen sync` changes nothing;
- from a snapshot boot of N, `limen rollback` without a number does the same;
- `limen rollback --finish` refuses before the reboot. After it, `--finish` deletes `/@.old` and the kernel files
  that have no modules, and the next `limen sync` skips no kernel;
- after a rollback and the reboot, `limen rollback --undo` in a snapshot boot puts the old root back. The next boot
  runs the old root with its own kernel, and `--finish` deletes the copy of N;
- right after a rollback, before the reboot, `limen rollback --undo` puts the old root back, and `limen sync` works
  again without a reboot;
- with `/@.old` present, `limen rollback N` refuses and changes nothing;
- a failure injected after the exchange puts `/@` back, deletes the copy and leaves limine.conf unchanged;
- with the nested layout, `limen rollback N` refuses.

**M6: scan.** `scan` and `--protocol` ([section 6.5](#65-entries-for-other-systems)): the `EFI_LOAD_OPTION` decoder,
the choice of protocol and the rendering in `src/scan.zig`, with unit tests on the target machine's five variables
(section 3) and a fuzz test, whose rules are that a variable either decodes or is skipped, and that every printed
entry is one top-level Limine entry. The reading of efivarfs, sysfs and mountinfo and the case walk go in
`src/scan_command.zig`. Nothing in `scan` is specific to a distribution.

Acceptance, in the test VM, with a partition that stands in for Windows' ESP: a small FAT partition after the root
partition of the image's disk, which the test fills with a copy of Limine as `/EFI/Microsoft/Boot/bootmgfw.efi`, next
to a `limine.conf` whose only entry boots the VM's kernel from the ESP with an extra parameter that marks the boot.
Limine reads the config next to its binary first (CONFIG.md, "Location of the config file"). The test adds a firmware
entry "Windows Boot Manager" for it with `efibootmgr`, with the path in capitals as Windows writes it, behind the
VM's own entry in `BootOrder`. A partition of the image's one disk needs no change to the harness, and it tests the
same as a second disk would: a `guid()` path to a partition other than the ESP, mounted or not. `BootCurrent` tells
the two protocols apart after the boot: the stand-in's entry when the firmware started it, the VM's own entry when
Limine loaded it directly.

- `limen scan` prints that entry with `efi_boot_entry` and leaves out the entry the VM booted through. Pasted into
  limine.conf as the default entry, it restarts through the firmware into the stand-in, and the VM comes up with the
  marker on its command line;
- with the stand-in's partition not mounted, `limen scan --protocol efi` prints the path in capitals and warns. With
  it mounted, it prints `/EFI/Microsoft/Boot/bootmgfw.efi` as on disk, and that entry boots the stand-in directly;
- a second firmware entry with the same description is printed too, with its own comment and the same `entry:` line,
  an inactive one is not, and `limen scan -v` names each skipped entry with its reason. `efibootmgr --create` puts a
  new entry first in `BootOrder`, where Limine's lookup by description would find it before the stand-in, so these
  entries come after the boot checks above, or go behind the stand-in in `BootOrder`;
- in a snapshot boot, `limen scan` prints the same entries.

Then, on the target machine, `limen scan` prints the Windows entry, and Windows boots from it in Limine's menu.

**M7: kernel entries on Arch.** The `pkgbase` kernel layout ([section 7](#7-kernel-entries)): kernels named after
their package, `vmlinuz-<pkgbase>` and `initramfs-<pkgbase>.img` on the ESP, the default kernel as `/Arch Linux`
and the others under `/Arch Linux (other kernels)`. The pacman hook `dist/arch/hooks/95-limen.hook`
([section 9.1](#91-kernel-hook)) and the Arch test image (section 13). The snapshot features stay with part two,
so `rollback` and `restore-kernels` refuse on this layout. Acceptance, in the Arch test VM, with the scenarios
`first-use`, `kernel-install-remove`, `kernel-upgrade`, `dracut` and `kernel-hook`:

- after `limen init`, `limen sync` and the hook installed, limine.conf has the kernels block with `/Arch Linux`, and
  the VM reboots into its entry with the command line of the boot before;
- installing `linux-lts` from the image's local repository adds the other kernels directory with `//linux-lts`, a
  reboot into that sub-entry boots `linux-lts`, and removing it takes the directory away and leaves no
  `vmlinuz-linux-lts` on the ESP;
- upgrading `linux` changes the version in the top entry's comment, keeps `vmlinuz-linux` and
  `initramfs-linux.img`, and the reboot boots the new version;
- with dracut in place of mkinitcpio and `linux` installed again, limine.conf does not change and the reboot boots
  with dracut's initramfs;
- with limine.conf moved away, a kernel transaction ends without the hook reporting a failure and limen writes nothing
  to the ESP. With the limen binary moved away, a kernel transaction ends without the hook reporting a failure and
  limine.conf does not change.

**M8: snapshot entries on Arch.** The snapshot features on the `pkgbase` layout. A root with systemd's volatile root
boots its snapshot entries with `systemd.volatile=overlay` and `systemd.mask=systemd-remount-fs.service`
([section 8.6](#86-snapshot-command-line)), through mkinitcpio with limen's `limen-overlay` hook or through dracut.
`capture` refuses an initramfs without the overlay. `rollback`, `restore-kernels` and `verify --repair` work on
kernels named after their package, a rollback keeps the kernel files it replaces in a rollback marker, and the pacman
hook `dist/arch/hooks/00-limen-guard.hook` runs `limen kernel-guard` ([section 9.1](#91-kernel-hook)). Acceptance, in
the Arch test VM, with the scenarios `snapshot-boot`, `snapshot-boot-dracut`, `snapshot-without-overlay`, `snap-pac`,
`kernel-guard`, `rollback`, `rollback-other-kernels`, `restore-kernels` and `verify-repair`, and on the Void image
the refusal of `restore-kernels` in a normal boot:

- a snapshot of the image's `linux` boots through its entry with a read-only snapshot root under an overlay, with
  mkinitcpio and with dracut in its place;
- with an initramfs without the overlay, `capture` and the snapper plugin refuse and change nothing, while snapper
  creates the snapshot all the same;
- snap-pac's pre and post snapshots of an upgrade of `linux` both get entries, each with the kernel it was taken
  with;
- in a snapshot boot, installing a kernel package fails in the guard and changes nothing, a transaction without a
  kernel package goes through, and the guard lets a kernel package change when it cannot read limen's config;
- `rollback` makes the snapshot the root, restores its kernel, keeps the kernels it has no modules for out of
  limine.conf, and `--finish` deletes their files and the old root. With systemd's two subvolumes replaced by
  directories as the README says, the rollback warns about no nested subvolume, the boot after it makes none, and
  `--finish` needs nothing moved. `restore-kernels` refuses in a normal boot and without `--force` replaces nothing,
  and `verify --repair` restores a damaged store kernel from the ESP.

**M9: CachyOS.** The README's CachyOS setup, with the Limine binaries found anywhere under `<esp>/EFI/` and next to
limine.conf, each paired with the CPU type of the binary it replaces, `snapshots_dir` required to be a btrfs
subvolume for snapshot support, and the README's commands for moving nested snapshots, which `rollback` points at
when it refuses them. Acceptance:

- in the Arch VM, `limine-binaries` and `rollback-nested-snapshots` pass, and every other Arch and Void scenario
  still passes;
- once, on the local CachyOS image, `readme-setup` and `readme-rollback` passed;
- `zig build test` and `just lint` are clean.

**M10: Secure Boot.** The switch `secure_boot` ([section 11](#11-configuration-file)), off by default. The state of each
Limine binary read from the ESP, and with the switch off the two refusals that keep limen from breaking an enrolled
or signed binary ([section 6.4](#64-efi-binaries)). With it on, each binary enrolled and signed again in step with
limine.conf ([section 6.3](#63-writing)), the kernel entries on hashed store copies ([section 7](#7-kernel-entries))
with their place in the space guard ([section 8.5](#85-space-guard-and-pruning)), `restore-kernels` and the rollback
commands keeping the hashes current ([section 8.9](#89-restoring-kernels), [section 8.11](#811-rolling-back)), the
new checks of `verify` ([section 8.10](#810-verifying-the-store)), and the README's Secure Boot section. The test VMs
boot OVMF's Secure Boot capable firmware, and both images have sbctl (section 13). Acceptance:

- in the Void VM, `secure-boot`, `secure-boot-rollback`, `secure-boot-no-sbctl`, `secure-boot-off` and
  `secure-boot-turn-off` pass, in the Arch VM `secure-boot-pacman` passes, and every other scenario still passes.
- `zig build test` and `just lint` are clean.

Then, once, on the target machine, which goes back to Secure Boot off afterwards:

1. Have Windows' BitLocker recovery key at hand, as the firmware's keys change. BitLocker may ask for it again at the
   undo in step 7, as turning Secure Boot off changes what it measures.
2. Put the firmware into setup mode.
3. Follow the README's Secure Boot section up to its reboot, which makes and enrolls keys with sbctl, Microsoft's
   certificates included. Its steps 1 to 3 take one boot, as some firmware turns Secure Boot on once a platform key is
   enrolled, and would then refuse the Limine that is not signed yet.
4. Run `limen verify` before that reboot. It warns about each path without a hash outside limen's blocks, such as one
   in a hand-written entry, which Limine refuses under Secure Boot. Add the hashes, then reboot with Secure Boot on.
5. Windows boots from its entry in Limine's menu.
6. Run `limen sync`, take a snapshot and boot its entry, then reboot into the normal entry.
7. Undo it with the steps of turning `secure_boot` off ([section 7](#7-kernel-entries)), for Secure Boot off for
   good. BitLocker may ask for its recovery key at the next boot:
   1. Turn Secure Boot off in the firmware.
   2. As root, put a plain copy of the packaged binary in place and take it out of sbctl's database:

      ```sh
      cp /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/BOOTX64.EFI.new
      mv /boot/EFI/limine/BOOTX64.EFI.new /boot/EFI/limine/BOOTX64.EFI
      sync
      sbctl remove-file /boot/EFI/limine/BOOTX64.EFI
      ```

   3. Set `secure_boot = no` in `/etc/limen.conf` and run `limen sync`.

   The machine boots, a second `limen sync` leaves limine.conf unchanged, and `limen verify` finds no problems.

## 15. Later

Ideas that fit the design; none is part of the MVP.

- Test VM images for other distributions and configuration variants (section 13 starts with Void and Arch).
- The AUR package, built from source and never as a `-bin` package.
- The fallback image (`initramfs-<pkgbase>-fallback.img`) on Arch.
- Unified kernel images and `kernel-install`.
- Excluding snapshots by description (types are covered by `skip_types`), for timeline snapshots, which are
  `single` like hand-made ones.
- Caching digests by path, size and mtime, so that an hourly capture with an unchanged kernel doesn't re-hash
  ~130 MiB from the ESP every time. With `secure_boot = yes` every run hashes the installed kernels
  ([section 7](#7-kernel-entries)). In the Void test VM, with 39 MiB of kernels and initramfs images, a `limen sync`
  with nothing to change took 85 to 87 ms after a reboot and 42 to 45 ms right after another one. At that rate,
  hashing ~130 MiB takes well under a second, so the cache waits for a machine where a sync takes noticeably longer.
- Creating or capturing a snapshot on every kernel install. There is no use case yet. Snapshots stay snapper's
  job, and limen only reacts to them.

## 16. Open questions

None at the moment.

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

`limen rollback` does this ([section 8.11](#811-rolling-back)). The manual procedure stays here as the verified
reference that `rollback` automates.

To make snapshot N the live root again, from a snapshot boot of N (the live `@` is not mounted then):

```sh
doas limen --dry-run restore-kernels N  # check first, nothing is moved yet
doas mount -o subvolid=5 /dev/nvme1n1p3 /mnt
doas mv /mnt/@ /mnt/@.old               # keep the old root until the rollback is confirmed
doas btrfs subvolume snapshot /mnt/@snapshots/N/snapshot /mnt/@
doas limen restore-kernels N
doas umount /mnt
doas reboot
```

The dry run comes first, so that a refusal of `restore-kernels` ([section 8.9](#89-restoring-kernels)) shows
while `@` is still in place. When N's kernel version is still on the ESP, its initramfs has usually been rebuilt
since, and the dry run already stops at the different file. Both runs then take `--force`, which replaces it with
N's copy.

The new `@` has a new subvolume id. That is fine as long as every boot entry passes `rootflags=subvol=/@`
(through `${CMDLINE}`), because the initramfs's baked `subvolid=256` is then overridden (appendix 17.3).

After the reboot, the kernels installed after N still have their files in the ESP root. No package of the new `@`
owns them, so nothing removes them: every `sync` and kernel hook warns
`skipped /boot/vmlinuz-<ver>: no modules for <ver>`, and the space they hold can make the next sync drop old
snapshot entries. Once the rollback works, delete `/boot/vmlinuz-<ver>` and `/boot/initramfs-<ver>.img` of each
skipped kernel. Then `doas xbps-reconfigure -f linux6.18` regenerates the initramfs with the new id, and
`/mnt/@.old` can be deleted with `btrfs subvolume delete` once everything works. This corresponds to
upstream's `RESTORE_METHOD=replace`. The README's section
[Rolling back to a snapshot](../README.md#rolling-back-to-a-snapshot) gives users this procedure, with
placeholders for the device and N.

### 17.6 Snapper setup on the target system

Snapper is installed and its cron job runs, but it hasn't really been configured (see
[appendix 17.9](#179-the-reference-machine)). This is the planned setup. limen does not depend on it, but it determines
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

### 17.7 Step 0: how snapper calls plugins (verified)

Done on 2026-12-09 in a throwaway VM from the Void test image (section 13) to learn the plugin interface
before writing limen's. A probe plugin, installed twice as `00-probe` and `99-probe`, logged its arguments,
its parent process, its user, its environment, its open file descriptors and the state of `/.snapshots/N`, and
could be told to sleep or to exit 1 in any phase.

**Versions.** `snapper --version`: snapper 0.13.1, libsnapper 8.0.0, flags
`btrfs,bcachefs,lvm,ext4,xattrs,rollback,btrfs-quota,no-selinux` (packages `snapper-0.13.1_3`,
`libsnapper-0.13.1_3`, `dbus-1.16.4_1`). snapperd is `/usr/sbin/snapperd` from the same package.

**Setup**, as root:

```sh
xbps-install -Sy snapper dbus
ln -s /etc/sv/dbus /var/service/dbus
mkdir -p /etc/snapper/configs /usr/lib/snapper/plugins
cp /usr/share/snapper/config-templates/default /etc/snapper/configs/root
sed -i 's/^SUBVOLUME=.*/SUBVOLUME="\/"/; s/^ALLOW_USERS=.*/ALLOW_USERS="tester"/' /etc/snapper/configs/root
sed -i 's/^SNAPPER_CONFIGS=.*/SNAPPER_CONFIGS="root"/' /etc/conf.d/snapper
```

- dbus-daemon starts snapperd on demand; the `snapperd` runit service is not needed. The test image does the
  same: it enables `dbus` and no `snapperd` service (`test/vm/README.md`).
- The config is copied from the template because `snapper create-config` refuses an existing `/.snapshots`.
  The template already has `FSTYPE="btrfs"`, `SYNC_ACL` stays `no`, and `snapper -c root list` works with the
  existing `@snapshots` subvolume mounted at `/.snapshots`.
- The package does not create `/usr/lib/snapper/plugins/`.
- The hourly timeline job is `/etc/cron.hourly/snapper`, which reads `SNAPPER_CONFIGS` from
  `/etc/conf.d/snapper`. For `cleanup number` to delete anything in a test: `NUMBER_MIN_AGE=0`,
  `NUMBER_LIMIT=2`, `NUMBER_LIMIT_IMPORTANT=2`.

**Who runs plugins.** Every call through D-Bus runs the plugins in snapperd as uid 0, gid 0: `snapper create`,
`delete`, `modify`, `cleanup` and the timeline job, whether root or the unprivileged `ALLOW_USERS` user asked
(the snapshot's `uid` is still the user's). With `snapper --no-dbus` the snapper client runs them itself, as
root.

**Actions and arguments.** Every create, modify and delete calls each plugin three times per snapshot:
`<op>-snapshot-pre`, `<op>-snapshot` and `<op>-snapshot-post`, for `<op>` in `create`, `modify` and `delete`.
The arguments are exactly `<action> <subvolume> <fstype> <number>`, for example
`create-snapshot-post / btrfs 2`: always one number. The snapshot's type, description and pre number are never
passed. Plugins run in name order, all of one phase before the next: 00 pre, 99 pre, 00 middle, 99 middle,
00 post, 99 post.

- `delete 1-2` and `delete 3 5`: one triple per snapshot, one snapshot after the other.
- `create --command 'true'`: the pre snapshot's whole triple runs before the command, then the post
  snapshot's.
- `create -t pre` and `create -t post --pre-number 8`: the ordinary create triple with the new number.
- `cleanup number`: the delete triple per deleted snapshot, oldest first. A cleanup, a range delete or a
  timeline snapshot has no action of its own.

**Exit status and output.** When a plugin exits 1 (tried in all three create phases and in
`delete-snapshot-post`), `snapper` prints
`Server-side plugin '/usr/lib/snapper/plugins/00-probe' failed.` (D-Bus) or `Client-side plugin '…' failed.`
(`--no-dbus`, with a `PluginsImpl.cc(run_scripts):78 return code: 1` log line on stderr) and exits 1. The
snapshot is still created or deleted, the remaining plugins of that phase still run, and a delete of several
numbers goes on with the rest (`delete 19 20 21` with a failing `delete-snapshot-post`: three messages, all
three deleted). A plugin's stdout and stderr never reach the snapper caller, through D-Bus or not, also when
it fails: snapper writes them to `/var/log/snapper.log` (`PluginsImpl.cc(run_scripts):72 stdout: …`,
`:75 stderr: …`, then the return code). At plugin start, fd 0 is `/dev/null` and fds 1 and 2 are pipes.

**Timing and state at each phase.** snapper waits for the plugin: a 5 s sleep in `create-snapshot-post` made
`snapper create` take 5.2 s, a 40 s sleep 40.2 s with exit 0 and the snapshot created. No timeout showed,
through D-Bus either.

- `create-snapshot-pre`: `/.snapshots/N` exists, without `info.xml` and without the `snapshot` subvolume.
- `create-snapshot` and `create-snapshot-post`: `info.xml` holds the description, and the `snapshot`
  subvolume exists and is already read-only.
- `delete-snapshot-pre`: everything is still there.
- `delete-snapshot` and `delete-snapshot-post`: `info.xml` and the subvolume are gone, and `/.snapshots/N`
  too, except once (a snapshot created with `--no-dbus` and deleted by a multi-number delete), which left an
  empty directory.
- `modify-snapshot-pre`: `info.xml` has the old description; `modify-snapshot` and `modify-snapshot-post`:
  the new one.

**Concurrency.** snapperd serializes D-Bus calls completely: of two simultaneous `snapper create`, the second
one's `pre` phase began after the first one's `post` phase ended. `--no-dbus` clients are not serialized,
neither with each other nor with snapperd: their plugin calls overlapped, and one of two simultaneous
`--no-dbus` creates failed with `IO error (open failed path://.snapshots/32 …)`.

**Environment.** Under snapperd the plugin's environment holds only `DBUS_STARTER_ADDRESS`,
`DBUS_STARTER_BUS_TYPE=system`, `LANGUAGE=C` and `LC_ALL=C`: no `PATH`, `HOME`, `USER` or `LANG`, so `sh`
falls back to its built-in `PATH`. The working directory is `/etc/sv/dbus`, inherited from dbus-daemon and
not to be relied on; the umask is 0027; there is no controlling terminal, and the session is dbus's. Under
`--no-dbus` the plugin gets the client's whole environment, working directory, umask (0022 from root's login)
and terminal. Both run in pid 1's mount namespace, with `/boot` and `/.snapshots` mounted, with the full
capability set and no seccomp filter.

**snapperd's cache.** snapperd keeps running after a call and caches the snapshot list. After `--no-dbus`
creates, deletes or cleanups, `snapper list` through D-Bus kept showing the old state, and
`snapper delete 4` through D-Bus said `Snapshot '4' not found`, until snapperd was killed (`pkill snapperd`;
dbus starts it again). One `cleanup number` through D-Bus deleted nothing until snapperd was restarted (the
cause was not isolated); the next one deleted the expected snapshots. Tests must not mix `--no-dbus` and D-Bus
calls without restarting snapperd.

What limen takes from this ([section 9.2](#92-snapper-plugin)): act on the three `-post` actions and exit 0
for the rest, read `info.xml` instead of expecting the type in the arguments, run synchronously, run limen
by absolute path, keep its own lock for `--no-dbus` callers, and write every reason to `/var/log/limen.log`,
because snapper shows the user nothing but "plugin failed".

### 17.8 Step 0: exchanging the root subvolume (verified)

Done on 2026-12-11 in the Void test VM (section 13), to confirm what `rollback` relies on
([section 8.11](#811-rolling-back)) before writing it. The setup was that of the `rollback` scenario: snapshot 1
taken while `/var/lib/machines` was already a subvolume nested in `/@`, then snapshot 1's kernel 6.18.67_1 removed
from the ESP and its modules from `/`, and the system booted into kernel 6.12.121_1. The top level was mounted with
`subvolid=5` at `/mnt`, and the copy made with `btrfs subvolume snapshot /mnt/@snapshots/1/snapshot /mnt/@.broken`.

**The exchange.** The image has coreutils 9.4, whose `mv` has no `--exchange`. A static program calling
`renameat2(AT_FDCWD, "/mnt/@", AT_FDCWD, "/mnt/@.broken", RENAME_EXCHANGE)` took its place. btrfs exchanged the two
subvolumes, in a normal boot and in a snapshot boot alike. Before, `btrfs subvolume list /mnt` showed the old root
as `ID 256 … path @` and the copy as `ID 262 … path @.broken`. After, 256 was `@.broken` and 262 was `@`, and each
held its own files.

**mountinfo.** In the normal boot, the `/` line changed with the exchange, without a remount:

```
29 1 0:27 /@ / rw,noatime - btrfs /dev/vda2 rw,compress=zstd:3,discard=async,space_cache=v2,subvolid=256,subvol=/@
29 1 0:27 /@.broken / rw,noatime - btrfs /dev/vda2 rw,compress=zstd:3,discard=async,space_cache=v2,subvolid=256,subvol=/@.broken
```

The root field (field 4) and `subvol=` both name the new path, and `subvolid=` stays. In the snapshot boot, `/` is
the overlay, and its line did not change.

**After the reboot.** `limen restore-kernels --force 1`, run after the exchange, restored snapshot 1's kernel files
and skipped 6.12.121_1, which has no modules in the new root. The first entry then booted 6.18.67_1 with snapshot
1's files, and `/` was `/@` with `subvolid=262`. The same steps from the snapshot boot of 1 ended the same way. Run
without the exchange, the same restore made the first entry boot a kernel that the old root has no modules for, and
the boot stopped in dracut's emergency shell, which is why the exchange comes before the new limine.conf.

**Default subvolume.** `btrfs subvolume get-default /mnt` showed `ID 5 (FS_TREE)` before the exchange, after it and
after the reboot.

**Nested subvolumes.** `/var/lib/machines` (id 260) stayed with the old root as `@.broken/var/lib/machines`. The
copy had an empty plain directory in its place, because snapshot 1 was taken while the nested subvolume existed. One
created after the snapshot leaves nothing in the copy. `btrfs subvolume delete /mnt/@.broken` failed with
`Directory not empty` while it held the nested subvolume, and worked once that one was deleted first.

The kernel calls were made by btrfs-progs 6.11 and the static program, not by limen, so the VM acceptance of M5 is
the first run of limen's own.

### 17.9 The reference machine

limen is developed on this machine, and keeps its kernel and snapshot entries. The facts below are **verified** on
it, read on 2026-12-07 and 2026-12-08, the firmware's boot entries on 2026-12-11. limen hardcodes none of them (UUIDs,
subvolume names, paths), but several explain a design choice, and the tests use some as fixtures.

- **OS:** Void Linux, glibc, x86_64, runit (no systemd), `xbps`. `/etc/os-release` has
  `PRETTY_NAME="Void Linux"`. Time zone `/etc/localtime` → `Asia/Tokyo`.
- **Kernels:** the package `linux6.18`. Some module directories have no kernel and hold only `build` and DKMS output
  in `kernel/`, which is why `modules.builtin`, not the directory, marks an installed kernel
  ([section 7](#7-kernel-entries)).
- **initramfs:** dracut 112, host-only. The initramfs is ~116 MiB, the vmlinuz ~15 MiB. dracut bakes the root mount
  into `etc/cmdline.d/20-root-dev.conf` inside the image:
  `root=UUID=… rootfstype=btrfs rootflags=rw,noatime,compress=zstd:3,ssd,discard=async,space_cache=v2,subvolid=256,subvol=/@,subvol=@`.
  That is why a snapshot entry carries a full `rootflags=` ([section 8.6](#86-snapshot-command-line)), and why
  `rollback` needs the root subvolume named by path ([section 8.11](#811-rolling-back)).
- **ESP:** `/dev/nvme1n1p1`, FAT32, 4 GiB, mounted at `/boot`, holds the kernels and initramfs directly. NVRAM
  `Boot0001` "Void Linux" → `\EFI\limine\BOOTX64.EFI`. There is no fallback loader in `\EFI\BOOT\`, so a broken
  `BOOTX64.EFI` makes the machine unbootable without a USB stick, which is why a Limine binary is replaced atomically
  ([section 6.4](#64-efi-binaries)).
- **Firmware boot entries**, read from efivarfs, whose `Boot*` files are mode 0644, and kept as the fixtures of
  `scan`'s tests in `testdata/efivars/`: `BootOrder` is 0001, 0000, 0002, 0003, 0004 and `BootCurrent` is 0001.
  Boot0000 "Windows Boot Manager" has a Hard Drive node for GPT partition 1, GUID
  `d0727da1-f3df-460e-9088-1b7c5703aa49` (`/dev/nvme0n1p1`, Windows' own ESP on the other disk, not mounted), then the
  file `\EFI\MICROSOFT\BOOT\BOOTMGFW.EFI`, then optional data. On the disk the file is
  `/EFI/Microsoft/Boot/bootmgfw.efi`, which is why `scan` checks a path's case
  ([section 6.5](#65-entries-for-other-systems)). Boot0001 "Void Linux" is Limine on partition
  `05c87760-04f2-416b-8425-ca9448338b20` (`/dev/nvme1n1p1`). Boot0002 to Boot0004 ("UEFI:CD/DVD Drive",
  "UEFI:Removable Device", "UEFI:Network Device") are BBS nodes without a file. All five are active.
  `/sys/class/block/<partition>/uevent` has a `PARTUUID=` line.
- **Limine:** the package `limine-12.11.3_1`. Config at `/boot/EFI/limine/limine.conf`, EFI binary copied there from
  `/usr/share/limine/BOOTX64.EFI`. Documentation is installed at `/usr/share/doc/limine/CONFIG.md` (config syntax,
  paths, hashes, macros) and `USAGE.md` (Secure Boot, `limine enroll-config`).
- **btrfs layout (flat):** `/dev/nvme1n1p3`, fs UUID `c3045f5e-0676-408b-a5f5-293f7803b1d8`, subvolumes `@` → `/`
  (subvolid 256), `@home` → `/home`, `@snapshots` → `/.snapshots`, `@varlog` → `/var/log`, all top-level. Snapper
  snapshot N lives at subvolume `/@snapshots/N/snapshot`, metadata at `/.snapshots/N/info.xml` (world-readable). The
  mount lines are in [section 8.2](#82-snapshot-subvolume-paths).
- **snapper:** `snapper-0.13.1_3`, one config `root` (`SNAPPER_CONFIGS="root"` in `/etc/conf.d/snapper`).
  `/etc/snapper/configs/root` is root-only, but `snapper -c root get-config` works as the user because
  `ALLOW_GROUPS=wheel`. The runit service `snapperd` is enabled, and `snooze-hourly` runs the package's
  `/etc/cron.hourly/snapper`, which creates a timeline snapshot when `TIMELINE_CREATE=yes` and runs the number,
  timeline and empty-pre-post cleanups. The setup limen's docs assume is in
  [appendix 17.6](#176-snapper-setup-on-the-target-system).
