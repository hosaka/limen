# limen on Arch, part two: snapshot entries

## Why

Part one made limen's kernel entries work on Arch. Part two brings the rest of what limen does on Void: snapshot
entries that boot with a RAM overlay, and a way back after a bad upgrade with `rollback` and `restore-kernels`. The
audience is the same as in part one, people who use Limine on Arch and may find limen at the same time. Many of them
run snapper with snap-pac, which takes a snapshot before and after every pacman transaction.

Part one left two gaps (see `2026-12-13-arch-kernel-entries-design.md`, "Snapshot features until part two"):

- With mkinitcpio, Arch's default, snapshot entries boot without the overlay, into a read-only root where most
  services fail.
- `rollback` and `restore-kernels` refuse on the `pkgbase` layout, because Arch names its kernel files after the
  package and overwrites them in place on every upgrade.

## Who

- A plain Arch install: mkinitcpio with its `systemd` hook (the default since mkinitcpio 40), btrfs, snapper, often
  snap-pac.
- An Arch install with dracut.
- Void users, through one change they will notice: `restore-kernels` refuses in a normal boot (see below).

## Goals

- Snapshot entries boot with a RAM overlay on Arch, with mkinitcpio and with dracut, from the same parameter.
- A snapshot entry never hangs at boot because its initramfs lacks the overlay.
- `rollback`, `rollback --finish`, `rollback --undo` and `restore-kernels` work on the `pkgbase` layout.
- After a rollback, no kernel entry boots a kernel the root has no modules for.
- `verify --repair` can restore a store file from a live `vmlinuz-<pkgbase>` that matches it.
- On Arch, pacman cannot install, upgrade or remove a kernel package in a snapshot boot or before the reboot that
  finishes a rollback, when its hooks would change the kernel files the normal entry boots.
- The Arch VM image and scenarios prove all of this.

## Non-goals

- mkinitcpio without its `systemd` hook (the older busybox `base udev` setup). limen starts from Arch's packages as
  they are today. limen's mkinitcpio hook fails to build without the `systemd` hook.
- Storing every kernel package of a snapshot. A record keeps one kernel, the default one, as today.
- Checking the initramfs for the overlay on Void. A Void initramfs without dracut's overlay module ignores
  `rd.overlay=1` and boots read-only, which is harmless, so Void capture stays as it is.
- Unified kernel images, `kernel-install`, the fallback initramfs, an ESP at `/efi`, older Arch installs, Arch
  derivatives that rename the kernel files, migration from other tools. As in part one.
- A setting to pin the default kernel package. The final review of part one raised it, but there is no use case yet.

## Anti-goals

- A snapshot entry that does not boot at all.
- A rollback after which the normal entry, or an other-kernels entry, boots a kernel without its modules.
- A guard that blocks a kernel update in a normal boot, or any package that is not a kernel.
- A distribution name in the binary.

## Constraints

- Zig 0.17.1, std only, including decompression (std has zstd and gzip, see "The overlay check" below).
- Pure planning code with readers in `src/state.zig` (SPEC §5.4, §5.5). New pure code gets unit and fuzz tests
  (SPEC §13).
- No `Void|VOID|xbps|\bArch\b|pacman` under `src/`. Tool output says "as root", never sudo.
- Snapper stays optional. Kernel-only use keeps working.
- No migration help. Conventional Commits, signed commits, changie release notes in Markdown.

## What the spikes showed

Run on 2026-12-13 in the Arch test VM (image `188f81897dc0`, linux 7.3.7, systemd 262, mkinitcpio 42.2, dracut 112),
booting a read-only btrfs snapshot (`btrfs subvolume snapshot -r`) through a hand-written Limine entry with
`rootflags=subvol=/@spike`:

1. **mkinitcpio.** A user install hook that adds `systemd-volatile-root.service`,
   `/usr/lib/systemd/systemd-volatile-root` and the `overlay` module, enabled by a drop-in
   `/etc/mkinitcpio.conf.d/limen-overlay.conf` holding `HOOKS+=(limen-overlay)`. mkinitcpio picked up the drop-in
   and ran the hook last. With `systemd.volatile=overlay` on the command line, `/` was an overlay
   (`lowerdir=/sysroot`, upper and work in `/run/systemd/overlay-sysroot/`), and writes to `/` worked. systemd's
   fstab generator, which mkinitcpio's `systemd` hook already includes, reads the parameter and starts the service.
2. **The root remount.** systemd-remount-fs failed, because the snapshot's `/etc/fstab` asks to remount `/` with
   btrfs options and overlayfs refuses (`overlay: No changes allowed in reconfigure`). The system ended
   `degraded`. With `systemd.mask=systemd-remount-fs.service` added, it was `running` with no failed units.
3. **dracut on Arch.** With dracut, `dist/dracut/limen.conf` and mkinitcpio removed, the same two parameters gave the
   same overlay root and a `running` system. dracut's `10systemd` module already includes the volatile-root service
   and binary, and the `overlayfs` module that `limen.conf` adds brings the `overlay` kernel module. dracut's own
   overlay stayed idle, because `rd.overlay` was not given.
4. **No hook.** With the parameters but an initramfs built without limen's hook, the boot stopped in the initramfs
   after "Reached target Initrd Default Target", without mounting the root and without an emergency shell, for at
   least three minutes. The fstab generator makes the root file systems require the volatile-root service, and the
   missing unit stops the boot.

## Approaches

**How a snapshot entry gets its overlay on Arch** (the user picked A):

- **A. systemd's volatile root.** On a root that runs systemd, snapshot entries get
  `systemd.volatile=overlay systemd.mask=systemd-remount-fs.service`. Void keeps `rd.overlay=1`. limen ships a small
  mkinitcpio install hook that adds three files and no script. The parameter does not depend on the initramfs
  generator, so switching between mkinitcpio and dracut leaves older snapshot entries working.
- **B. One parameter per generator.** `rd.overlay=1` for dracut, and limen's own mkinitcpio runtime hook with a mount
  script, like limine-mkinitcpio-hook's `sd-btrfs-overlayfs`. More code to maintain, and every record would have to
  remember which generator built its initramfs.
- Ruled out: both parameters on every entry. With dracut on Arch, both overlays would be set up, one on the other.

**An initramfs without the overlay** (the user picked the first): capture refuses it on a systemd root, so no entry
can hang (spike 4). The alternative was to note it in the record and render that entry without the parameter, which
boots a degraded read-only system and grows the record format.

**The other kernel packages after a rollback** (the user picked the first): a record holds one kernel. Say snapshot 40
had `linux` 7.3.7 and `linux-lts` 6.18.60, and the ESP has 7.3.8 and 6.18.67 today. The rollback restores 7.3.7, but
`vmlinuz-linux-lts` stays 6.18.67 while the root has modules for 6.18.60 only. limen drops that entry until pacman
puts a matching kernel back. The alternatives were storing every kernel package per snapshot (more ESP space per
snapshot, dropped earlier) and refusing the rollback.

**`restore-kernels` in a normal boot** (the user picked the first, for Void and Arch): it refuses. On Arch it would
overwrite the kernel the normal entry boots. On Void it only adds files that no entry uses, since the running root
has no modules for them, so nothing is lost there. The alternatives were allowing it with `--force` or with a warning.

**Kernel packages in a snapshot boot or before a rollback's reboot** (the user picked the first): a pacman hook that
runs before the transaction and aborts it. The alternative was documenting the risk and its recovery. The case is
rare, but the failure is silent: pacman reports success, and the next normal boot has no loadable modules, often
no network to reinstall the kernel with.

## Design

### The overlay parameters

The initramfs seam (`src/initramfs.zig`, one variant today) gets a second variant. The variant follows the root limen
works on, not the generator:

- **systemd:** the root has `usr/lib/systemd/systemd-volatile-root`. Overlay parameters
  `systemd.volatile=overlay systemd.mask=systemd-remount-fs.service`.
- **dracut:** otherwise, as today. Overlay parameter `rd.overlay=1`.

The file test is distribution-neutral: it names the tool the overlay needs, which both generators copy into the
initramfs. (my call) The reader goes through `--root` like the others.

SPEC §8.6 step 3 appends the variant's parameters. Detecting a snapshot boot (SPEC §8.8, `src/snapshots.zig`)
accepts an overlay root whose `/proc/cmdline` has either variant's first parameter, `rd.overlay=1` or
`systemd.volatile=overlay`, the one that makes the overlay. So a snapshot boot is recognized whichever variant
rendered its entry, and an entry written by hand without the mask counts too. (my call)

The `rootflags` rules of §8.6 stay. The spikes booted the snapshot named by `rootflags=subvol=` under mkinitcpio,
which bakes no `rootflags` into its image. The scenarios assert that the booted root is the snapshot, as
`void_assert_snapshot_root` does.

### The overlay check at capture

On the systemd variant, capture (SPEC §8.4, and the snapper plugin's capture) checks the initramfs it is about to
store. It must contain:

- `usr/lib/systemd/system/systemd-volatile-root.service`, and
- the `overlay` module: `usr/lib/modules/<ver>/kernel/fs/overlayfs/overlay.ko` with any compression suffix, unless
  the snapshot's `usr/lib/modules/<ver>/modules.builtin` lists `kernel/fs/overlayfs/overlay.ko`.

Without both, the capture fails like its other refusals, before anything changes. Proposed message (my call):
`/boot/initramfs-linux.img has no overlay for snapshot entries (systemd-volatile-root and the overlay module), see limen's README, nothing was changed`.
An interactive capture exits 1. The plugin fails as on its other refusals: snapper keeps its snapshot, which gets
no entry.

The check runs only when the file is not in the store yet. A file already in the store passed it when it was
captured, and an unchanged kernel must stay cheap to capture (SPEC §8.4 step 3). `--dry-run` runs it too.

Reading the initramfs: an image is a sequence of cpio archives (newc format). mkinitcpio and dracut put an
uncompressed early archive with the microcode first, then the compressed main archive. The reader walks the
uncompressed archives to their `TRAILER!!!`, detects the compression of the next part by its magic number,
decompresses it as a stream and looks for the two names. zstd (mkinitcpio's default) and gzip are required. Other
compressions that std can read (xz) are welcome. An image the reader cannot read fails the capture with the reason,
for example `/boot/initramfs-linux.img uses lz4, which limen cannot read`. (my call) The walk is pure over a byte
stream, so it is fuzzed.

### The vmlinuz version on the `pkgbase` layout

On Arch the file name says the package, not the version. Part one guessed the version from the newest modules
directory whose `pkgbase` names the package. That guess fails after a rollback (the ESP keeps a newer
`vmlinuz-linux-lts` than the root's modules) and with leftover modules directories.

On the `pkgbase` layout, limen reads each `vmlinuz-<pkgbase>`'s version from its x86 boot header: the `HdrS` magic at
offset 0x202, and at 0x20E a 16-bit offset to the version string, counted from 0x200. The version is the string's
first word, as `uname -r` prints it (`7.3.8-arch1-1`). The builder verifies the offsets on Arch's real vmlinuz, for
example against `file`'s output.

Discovery on `pkgbase` then works per `vmlinuz-<pkgbase>`:

- Its version is the header's. It is a kernel when the root has modules for that version and that modules
  directory's `pkgbase` names the package. Otherwise it is skipped with the warning that exists today, with the
  header's version: `limen: warning: skipped /boot/vmlinuz-linux-lts: no modules for 6.18.67-1-lts`.
- A header that cannot be read skips the file: `limen: warning: skipped /boot/vmlinuz-linux: cannot read its kernel version`.
  (my call: Arch is x86_64, so this only happens to a damaged file.) Such a file is kept apart from the kernels
  skipped for missing modules, and `rollback --finish` never deletes it, so a header parser bug cannot cost a
  kernel. (my call)

The `versioned` layout keeps reading the version from the name. (my call)

The reader reads only the first bytes of each file. The parser is pure and fuzzed. The golden cases with `pkgbase`
trees need vmlinuz files with real headers, which the test support builds.

### `restore-kernels`

- **Where it runs, on both layouts.** In a snapshot boot (of N or of any other snapshot), in the replaced-root state
  between `rollback` and its reboot, and with `--root` naming another root (a rescue system). In a normal boot it
  refuses before reading anything else and changes nothing. A `--root` that resolves to `/` counts as the running
  system. Proposed message, exit 1 like the other boot refusals (my call):
  `restore-kernels runs in a snapshot boot, to roll back from this boot run 'limen rollback 4', nothing was changed`.
- **On `pkgbase`.** It writes N's stored files under the names of N's package: the package is the first line of
  N's `usr/lib/modules/<ver>/pkgbase` for the record's kernel `<ver>`. No record format change. A missing or empty
  `pkgbase` there fails the run, as a missing modules directory does today. Check 6 of SPEC §8.9 applies unchanged:
  the live `vmlinuz-linux` usually differs from N's, so a restore by hand needs `--force`, which is the deliberate
  overwrite it is.

### `rollback`, `--undo` and `--finish`

- **The run.** As SPEC §8.11, with the target names from N's package on `pkgbase`. Before N's staged files are
  renamed into place, every ESP kernel file the rollback replaces (a file with N's target name and a different
  digest) is kept: renamed into the store under its digest, or deleted when the store already holds that digest. A
  marker on the ESP, `<esp>/limen/rollback` (my call for the name), lists each replaced file's name and digest. The
  store's garbage collection treats the marker's digests as in use. The marker is written, synced, and in place
  before the first replaced file moves.
- **This is layout-neutral.** On Void the same mechanism keeps the initramfs of a version both roots share, which a
  rollback replaces today without a way back. (my call)
- **`--undo`.** Before any change it checks that every file the marker lists is in the store with the marker's
  digest (it hashes them) and that the ESP has room to copy the largest of them. Otherwise it refuses:
  `cannot undo, the store copy of /boot/initramfs-linux.img is missing, nothing was changed` (or `is damaged`).
  Then it puts each listed file back first, copying it from the store as `restore-kernels` copies (temporary file,
  verify, rename over the name). Then it exchanges the names, syncs, renders limine.conf, and deletes the marker
  last. A file that already has the marker's digest is skipped, so every step can be repeated. Without a marker (a
  rollback by an older limen, or by hand) it behaves as today. (my call)
- **`--finish`.** It deletes the marker along with the rest. Store files that no record uses go with the usual
  garbage collection. Deleting ESP kernel files the running root cannot boot uses the skipped kernels, as today, so
  on `pkgbase` it also deletes kernels whose header version has no modules (the `linux-lts` 6.18.67 of the example).
  Reinstalling the package (`pacman -S linux-lts`) brings it back.

**Failures and power cuts.** The marker is the one record of which files moved. It is in place before the first file
moves, and only `--undo` and `--finish` delete it, each as its last step. (my call for this whole part)

- **`rollback`.** A run that replaces no file writes no marker and keeps SPEC §8.11's behavior: failures unwind
  until the new limine.conf is in place. In a run that replaces files, failures before the marker is written unwind
  the same way. Once the marker is written, the rollback stands: a later failure keeps the exchange, prints what it
  did, and fails with a message that points to both ways on, `limen restore-kernels --force N` in snapshot N's entry
  to finish the rollback, or `limen rollback --undo` to take it back. A power cut between moving a replaced file and
  renaming N's file into its place leaves that name absent, so the normal entry has no kernel. N's snapshot entry
  still boots, and the same two commands apply. Renaming instead of copying keeps the space a rollback needs at
  N's two files.
- **`restore-kernels`.** When the marker exists and a file it would overwrite has a digest the marker lists, it
  keeps that file in the store first, as the rollback does. So finishing an interrupted rollback never loses what
  `--undo` needs.
- **`--undo`.** Files go back before the exchange and the marker goes last, so an interrupted `--undo` run again
  ends where it would have ended. A cut after the exchange still needs it run twice, as SPEC §8.11 says today: the
  first run exchanges back and deletes the marker, the second exchanges again without one.
- **The other packages.** No special code: after the rollback, discovery skips the other packages whose header
  version has no modules in N's root, and their entries are gone until pacman installs a matching kernel.

### The kernel guard on Arch

In a snapshot boot and in the replaced-root state, the ESP's `vmlinuz-<pkgbase>` and `initramfs-<pkgbase>.img`
belong to the root the normal entry boots, not to the running one. pacman's kernel hooks write them anyway.
Upgrading `linux` in a snapshot boot copies the new kernel to the ESP, while its modules go into the RAM overlay, so
the normal entry then boots a kernel the installed system has no modules for. After a rollback from a normal boot,
the same upgrade overwrites the kernel the rollback put back. Removing a kernel package deletes its files. limen's
own kernel hook already does nothing in both states (SPEC §9.1).

Upgrades that only rebuild the initramfs (`linux-firmware`, `systemd`, `mkinitcpio`) never copy a kernel.
mkinitcpio 42.2 builds the image for the version in `/boot/vmlinuz-<pkgbase>` and stops before writing when the
running root has no modules for it. When the root has them, the image comes out of date but boots. The guard leaves
these upgrades alone.

- **The hook.** `dist/arch/hooks/00-limen-guard.hook`, a `PreTransaction` pacman hook with `AbortOnFail`, on the
  trigger of `95-limen.hook` (`usr/lib/modules/*/vmlinuz`, Install, Upgrade, Remove). The `00-` prefix runs it
  before snap-pac's `05-` pre snapshot and the generators' `60-` remove hooks, so a refused transaction leaves no
  snapshot and no change. Its `Exec` finds limen as `95-limen.hook` does and exits 0 when limen is not installed.
  (my call for the name)
- **The check.** A new integration entry point, `limen kernel-guard`, not meant to be typed, listed in the help next
  to `kernel-hook`. (my call for the name) It exits 1 in snapshot mode and in the replaced-root state, found by the
  detections that exist (SPEC §8.8, §8.11), with a message that says why and what to do. For example
  `limen: kernel packages cannot change in a snapshot boot, they would replace the kernel the normal entry boots, boot it first`,
  and `... before the reboot that finishes the rollback, reboot first`. pacman then prints its own error and aborts
  before it extracts any package.
- **Only on a positive detection.** In every other case it exits 0 without output, also when limen is not set up,
  its config is unreadable, or a read fails. A broken limen setup must never block kernel updates, and
  `95-limen.hook` reports such problems after the transaction. It only reads `/proc/cmdline` and mountinfo, and it
  takes no lock. (my call)
- **Not on Void.** xbps runs its kernel hooks after the install, and a new version gets new file names, so nothing
  is overwritten there.

### `verify --repair`

On `pkgbase`, the live source for a record's kernel `<ver>` is the ESP's `vmlinuz-<pkgbase>` whose header version is
`<ver>`, with its `initramfs-<pkgbase>.img`. The digest comparison decides, as today.

### snap-pac

Nothing special. snap-pac's pre snapshot runs at the start of the transaction, before mkinitcpio's and dracut's
remove hooks, so limen's plugin captures the kernel that is still on the ESP. The post snapshot runs after
`95-limen.hook` (`zz-snap-pac-post.hook` sorts after it) and captures the new kernel. A scenario proves both.

### Files in `dist/`

- `dist/arch/initcpio/install/limen-overlay`: the install hook. `build()` adds the `overlay` module, the
  `systemd-volatile-root.service` unit and the `/usr/lib/systemd/systemd-volatile-root` binary, and fails with a clear
  message when the `systemd` hook is not in `HOOKS`. Installed to `/etc/initcpio/install/limen-overlay`.
- `dist/arch/mkinitcpio.conf.d/limen.conf`: `HOOKS+=(limen-overlay)`. Installed to `/etc/mkinitcpio.conf.d/`.
- `dist/arch/hooks/00-limen-guard.hook`: the kernel guard. Installed to `/etc/pacman.d/hooks/` next to
  `95-limen.hook`.
- `dist/dracut/limen.conf`: content unchanged. Its comment says that both `rd.overlay` and systemd's volatile root
  need what it adds.

### The Arch test image

The image changes, so the user builds it once more:

- `snapper` and `snap-pac` installed. snap-pac is installed but its hooks stay inactive until a scenario turns them
  on, so other scenarios' pacman transactions make no snapshots. (how is the builder's choice)
- A `@snapshots` subvolume mounted at `/.snapshots` and a snapper config `root`, after the Void image's setup.
  `rollback` needs the snapshots outside the root.
- The scenarios install limen's snapper plugin and the mkinitcpio hook themselves, as the Void scenarios install
  snapshot support, so kernel-only scenarios keep running without them.

### Scenarios

Arch, named by behavior:

- `snapshot-boot`: with the hook and drop-in, `mkinitcpio -P`, a snapper snapshot gets an entry, that entry boots,
  `/` is an overlay over snapshot N, the system is `running`, and `limen list` names the booted snapshot.
- `snapshot-without-overlay`: without the hook, `limen capture N` fails with the overlay message and the snapper
  plugin leaves N without an entry.
- `snapshot-boot-dracut`: the same boot with dracut and `dist/dracut/limen.conf`.
- `snap-pac`: with snap-pac on, upgrading `linux` from the local repository makes a pre snapshot whose record holds
  the old kernel and a post snapshot whose record holds the new one.
- `rollback`: after that upgrade, `rollback` to the pre snapshot. `vmlinuz-linux` has the old version, the marker
  exists, a reboot boots the old kernel. `--undo` puts the new kernel back and it boots. A second `rollback` and
  `--finish` delete the marker and the old root.
- `rollback-other-kernels`: with `linux-lts` installed after the snapshot, or upgraded since, the rollback drops
  its entry, and `--finish` deletes its files.
- `restore-kernels`: refused in a normal boot. In a snapshot boot of N it needs `--force` and then writes N's files.
- `verify-repair`: a damaged store file is restored from the live `vmlinuz-linux`.
- `kernel-guard`: in a snapshot boot, upgrading `linux` from the local repository fails with the guard's message,
  and pacman's database and the ESP's files are unchanged. The same after `rollback` from a normal boot, before
  the reboot. A package that is not a kernel still installs in the snapshot boot.

Every Arch scenario installs the guard along with `95-limen.hook`, so the kernel scenarios of part one prove it
stays quiet in a normal boot.

Void: `restore-kernels` refused in a normal boot. The golden cases `testdata/sync/restore-*` that run in a normal
boot move to a snapshot boot, and new cases cover the refusal on both layouts.

### Docs

The README carries setup and the main use, not every exception (the user). Refusals and edge cases go in the SPEC.

- **README, setup only:** the Arch section gains snapshot setup: copy the mkinitcpio hook and the drop-in, run
  `mkinitcpio -P` (or, with dracut, the existing dracut snippet), and the snapper plugin. The pacman hook step copies
  both hooks. The sentence "`rollback` and `restore-kernels` are not supported on Arch yet" and the mkinitcpio caveat
  go. The files table gets the new `dist/` files. The command table gets a `kernel-guard` row, "not meant to be
  typed", like `kernel-hook`, because the table follows `limen --help`. (my call) Nothing explains the guard, the
  `restore-kernels` refusal or the other-kernels drop.
- **SPEC:** §5.5 (the seam's second variant), §7 (the header version on `pkgbase`), §8.4 (the overlay check), §8.6
  (the parameters), §8.8 (detection), §8.9 (where restore runs, the package names), §8.10 (the live source), §8.11
  (the marker, `--undo`, `--finish`), §9.1 (the kernel guard), §9.4 (the new `dist/` files), §13 (the image), §14 (a
  milestone), §15 (the Arch snapshot item goes).
- **Release notes:** Added, snapshot entries with mkinitcpio, `rollback` and `restore-kernels` on Arch, and the
  guard hook `00-limen-guard.hook`. Changed, `restore-kernels` runs only in a snapshot boot, the replaced-root state
  or with `--root`. Fixed, `rollback --undo` puts back an initramfs the rollback replaced.

## Left to the builder

- The seam's names and interface, the reader for the volatile-root test, where the header and initramfs readers live.
- The marker's exact name and format (a text file like a record, with a version line, is the obvious choice).
- The cpio and decompression details, and the list of compressions beyond zstd and gzip.
- The final wording of the new messages, the guard's included, within the shapes above.
- What `limen list` shows for a snapshot whose capture the overlay check refused (no reason is fine).
- The image build steps for snapper and snap-pac, and the scenario helpers.
