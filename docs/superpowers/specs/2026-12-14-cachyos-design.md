# limen on CachyOS

## Intent

CachyOS offers Limine in its installer, with btrfs, snapper, snap-pac, limine-entry-tool and limine-snapper-sync, all
set up by default. Its users are the README's audience: people already on Limine who weigh limen against the limine-*
tools. A CachyOS user who finds limen and wants to try it should get what an Arch user gets: kernel entries, snapshot
entries and rollback, working on the first try.

CachyOS is Arch with its own repositories, so limen already fits most of it:

- The ESP is FAT32 at `/boot` (4 GiB) and holds the kernels.
- btrfs is the default, with flat subvolumes (`@`, `@home`, `@root`, `@srv`, `@cache`, `@tmp`, `@log`). The kernel
  command line has `rootflags=subvol=/@`.
- mkinitcpio uses the `systemd` hook.
- The kernels, `linux-cachyos` and `linux-cachyos-lts`, ship `/usr/lib/modules/<ver>/pkgbase`.

Three things don't fit yet:

1. Rollback refuses, because snapper's `/.snapshots` sits inside `@`.
2. limen updates only a `BOOT*.EFI` next to limine.conf. CachyOS has `/boot/limine.conf`, its Limine at
   `EFI/limine/limine_x64.efi` and a fallback copy at `EFI/BOOT/BOOTX64.EFI`. After a limine upgrade, both would stay
   old.
3. The README has no CachyOS setup.

The facts come from the CachyOS installer (`cachyos-calamares`, branch `cachyos`, commit of 2026-11-24, in the ISO
`cachyos-desktop-linux-261123`) and the CachyOS package sources. The notes are summarised in the appendix.

## Goals

- A README section, "Setting up on CachyOS", that takes a default CachyOS install with Limine on btrfs to limen's
  kernel entries, snapshot entries and rollback.
- limen updates every Limine EFI binary on the ESP, wherever it sits, with no setting.
- Rollback works on CachyOS after a one-time README step that moves `/.snapshots` into its own top-level subvolume.
- An unmounted `@snapshots` never costs the snapshot entries: limen treats snapshot support as inactive when
  `/.snapshots` is not a btrfs subvolume.
- The Arch test image covers what limen does differently for CachyOS. A throwaway CachyOS image checks the README's
  steps once.

## Non-goals

- Migration from limine-entry-tool or limine-snapper-sync. The README names the CachyOS packages that are not
  compatible with limen, and what limen needs, nothing more. It does not cover the files those tools leave behind:
  their kernel copies under `/boot/<machine-id>/`, their snapshot history, or their entries in limine.conf.
- Secure Boot and config enrollment. The README says nothing about them until limen supports enrollment, the last
  item on the roadmap. A CachyOS setup with an enrolled config checksum breaks at limen's first write to
  limine.conf, as it does today, whichever binaries limen updates.
- Rollback with `/.snapshots` nested in the root subvolume. limen's rollback keeps refusing it.
- A CachyOS image in CI or in the registry.
- Installing Limine, a fallback loader or a firmware boot entry. limen only updates Limine binaries that are already
  on the ESP.
- CachyOS's other choices: other kernels such as `linux-cachyos-bore` (they work like any `pkgbase` kernel), dracut,
  LUKS, ZFS, other file systems, the handheld edition and the CLI installer.

## Anti-goals

- A CachyOS user follows the README and the first reboot, the first snapshot entry or the first rollback fails.
- limen replaces an EFI binary that is not Limine, such as Windows' boot manager or shim.
- CachyOS-specific code in `src/`.

## Approaches

**Finding the Limine binaries.** The user picked A.

- **A. Recognise every Limine binary on the ESP.** limen looks at every `.efi` file under `EFI/` and next to
  limine.conf. It recognises Limine's by the marker `limine enroll-config` uses. It replaces each one with the
  binary in `efi_dir` for the same CPU type, read from the PE header. This works with no setting on CachyOS, Arch
  and Void. Each sync reads a few MB more on an ESP shared with Windows.
- B. Follow the firmware's boot entries, as `limen scan` reads them. This misses the fallback copy, and it needs EFI
  variables, which a chroot or the image build doesn't have.
- C. A setting that lists the binaries. Every CachyOS user would have to add it.

**Rollback with `/.snapshots` inside `@`.** The user picked A.

- **A. A README step** moves `/.snapshots` into a top-level `@snapshots` once. The rollback stays as it is, already
  proven. The step is of the same kind as the one for systemd's nested subvolumes.
- B. Teach rollback the nested layout, moving the snapshots subvolume from the old root into the new one during the
  swap. That changes the riskiest code path, which SPEC guards by refusing.

**`/.snapshots` left unmounted.** Raised by the design review. The user picked A.

Snapshots taken before the move have an `/etc/fstab` without the `@snapshots` line. On CachyOS that is the
installer's "Fresh CachyOS Installation" snapshot and the ones snap-pac takes while the limine-* packages are
removed. They only get entries when captured by hand. If someone rolls back to one, nothing mounts `/.snapshots`
after the reboot, and it is an empty directory. limen still counts support as active, so the next `sync` or kernel
hook finds no snapshots and drops every snapshot entry and its store files. The same happens when `@snapshots` fails
to mount, and when a limen run lands between the move's `mv` and its `mount`.

- **A. A safety net.** Snapshot support also needs `snapshots_dir` to be a btrfs subvolume, which an empty directory
  is not. Inactive support keeps the block, the records and the store. It costs one `stat` and covers every way of
  ending up unmounted.
- B. A README warning not to roll back to snapshots from before the move. Nothing protects the entries when it
  happens anyway.
- C. `rollback` reads snapshot N's `/etc/fstab` and refuses when nothing would mount `snapshots_dir`. It catches the
  case earlier, but needs an fstab reader and misses a mount that fails for another reason.

**Testing.** The user picked a local CachyOS image during the work, folding what it shows into the Arch image.

- **Arch scenarios plus a throwaway CachyOS image.** What limen does differently is set up in Arch scenarios: the
  ESP layout and the nested `/.snapshots`. A CachyOS image built like the Arch one checks the README once, with real
  CachyOS packages. The CachyOS recipe is committed on the branch and deleted before the merge, so it stays in git
  history.
- A separate CachyOS image, kept and run in CI. The differences from Arch are few, and the user saw no need.
- Install from the CachyOS ISO. Its installer is a GUI with no unattended mode.

## Design

### 1. Limine EFI binaries anywhere on the ESP

Replaces SPEC section 6.4.

**Candidates.** Every regular file whose name ends in `.efi`, ignoring ASCII case:

- in limine.conf's directory;
- anywhere under `<esp>/EFI/`, at any depth.

Files outside these places are left alone, limen's store included. A file larger than the read limit for EFI
binaries (16 MiB) is no candidate.

**Recognising Limine.** A file is a Limine binary when:

- it is a PE image: `MZ` at offset 0, and `PE\0\0` at the offset in the u32 at 0x3C, inside the file;
- it contains `++CONFIG_B2SUM_SIGNATURE++`, the marker `limine enroll-config` writes the config hash after. The
  marker stays in an enrolled binary.

Its CPU type is the COFF `Machine` field, the u16 right after `PE\0\0`.

**Packaged binaries.** The `.efi` files directly in `efi_dir` (default `/usr/share/limine`) that are Limine binaries,
keyed by CPU type. When two have the same CPU type, the first by name wins. This is my call, as Limine ships one per
type.

**Update.** Each installed Limine binary whose CPU type has a packaged binary is replaced when their bytes differ.
The replace is atomic as today: a temporary file in the binary's own directory, then a rename, synced as in section
6.3, and the binaries land before limine.conf. An installed Limine binary with no packaged binary of its type is
left alone, silently.

**Messages.** Each replaced binary is reported with its ESP path, as today:

```
limen: updated /boot/EFI/limine/limine_x64.efi from /usr/share/limine/BOOTX64.EFI
limen: updated /boot/EFI/BOOT/BOOTX64.EFI from /usr/share/limine/BOOTX64.EFI
```

On Void's layout, the output is unchanged: `limen: updated /boot/EFI/limine/BOOTX64.EFI from …`.

**verify.** Section 8.10's EFI check covers the same binaries. Its line names the binary's ESP path and the packaged
file it differs from, for example:

```
limen: /boot/EFI/BOOT/BOOTX64.EFI differs from /usr/share/limine/BOOTX64.EFI, the next sync replaces it
```

The summary counts every Limine binary found ("2 EFI binaries"). In a snapshot boot the check stays out, as today.

**Files that cannot be read.** Today a read error on a `BOOT*.EFI` next to limine.conf fails the run. Now the walk
reads Windows' and other vendors' files too, and a damaged one must not block every kernel hook. This is my call: a
candidate that cannot be read, or a directory under `EFI/` that cannot be listed, gets a warning in every command,
and the run goes on:

```
limen: warning: could not read /boot/EFI/Microsoft/Boot/bootmgfw.efi (<reason>), it was not checked for Limine
```

`verify` prints the same warning and counts no problem for it, because limen cannot tell whether the file is Limine
and `--repair` could not fix it. A failure to read the packaged binaries in `efi_dir` still fails the run, as today.

**Unchanged.** `update_efi = no` turns it all off, and an `efi_dir` that doesn't exist gives the same warning.
`--root` and the pacman hook's trigger on `usr/share/limine/BOOT*.EFI` stay as they are.

**What gets better along the way.** Today a `BOOTX64.EFI` next to limine.conf is replaced whatever it is, even shim.
Now only Limine is replaced.

**What it costs.** Each `sync`, kernel hook and snapper plugin run reads every `.efi` under `EFI/`. On an ESP shared
with Windows that is a few MB. Several Linux systems sharing one ESP, each with its own Limine, would all get this
system's Limine. One Limine per ESP is the usual case, and SPEC already lists several distributions sharing one
limine.conf as a non-goal.

**Code.** The recognition is a pure function in a small module, for example `src/efi_binary.zig`. It gives the CPU
type of a Limine binary, or null for anything else, and it gets unit tests and a fuzz test (`test "fuzz: ..."`):

- it never fails on any input;
- it returns a type only for input with `MZ`, a PE signature inside the input and the marker.

`state.readEfiBinaries` walks the candidates and pairs them by CPU type. `plan.EfiBinary.name` becomes the path
relative to the ESP. The executor writes relative to the ESP directory instead of limine.conf's directory.

### 2. README

**Setting up on CachyOS**, a new section after "Setting up on Arch". It says that CachyOS is set up like Arch, and
lists the differences. My proposal for them:

- **Before Arch's steps.**
  - limine-entry-tool, limine-mkinitcpio-hook and limine-snapper-sync are not compatible with limen and must not be
    used together, and CachyOS installs them with Limine. Stop and disable `limine-snapper-sync.service` and remove
    the three packages.
  - Delete the installer's drop-in `/etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf`. It adds
    limine-snapper-sync's `sd-btrfs-overlayfs` to `HOOKS`.
  - Move `/.snapshots` into a subvolume of its own, as described under "Rolling back to a snapshot". Doing it before
    the snapshot entries means no entry is ever made with the nested path.
- **In Arch's step 3.** The ESP is already at `/boot`. Install `linux-cachyos` and `linux-cachyos-lts` again, so
  that mkinitcpio's own hook writes `vmlinuz-linux-cachyos` and `initramfs-linux-cachyos.img` to the ESP root.
- **After Arch's step 4.** Delete `default_entry: 2` and `remember_last_entry: yes` from `/boot/limine.conf`, so that
  Limine boots limen's entry. `limen init` warns about both. This step is my call: every CachyOS install has both
  lines, and with them the first reboot boots the old entry.

Arch's step 6, systemd's two subvolumes, applies unchanged.

The local CachyOS image verifies the exact commands, package names and file names. If it shows something else is
needed, the README follows what it shows.

**Rolling back to a snapshot.** The "It needs" bullet about the snapshots' own subvolume gets the commands that move
a nested `/.snapshots`, as the systemd bullet has its own commands. This applies to any system with snapper's default
layout, Arch included. In outline:

- mount the btrfs top level;
- `mv` `@/.snapshots` to `@snapshots`;
- create the empty `/.snapshots` mount point;
- add an fstab line for `subvol=/@snapshots`, with the root's mount options;
- reload systemd and mount it.

The exact commands are the builder's, as long as the scenarios run them verbatim. They must not run while snapper is
taking a snapshot.

**Elsewhere.**

- "What it does": "refreshes the Limine EFI binary next to it" becomes "refreshes the Limine EFI binaries on the
  ESP".
- The kernel hook paragraph under "Files in dist/" says "binaries" as well.

### 3. The rollback refusal message

`rollback needs the snapshots in a subvolume of their own, outside /@ (appendix 17.6)` points at the SPEC appendix
on the author's own Void machine, which doesn't say how to move them. This is my call: it becomes
`rollback needs the snapshots in a subvolume of their own, outside /@, see limen's README`. A user of limen's README
then finds the move step. "see limen's README" already appears in the `capture` refusal. The Void scenario
`rollback-from-normal-boot` asserts the message and changes with it.

### 4. Snapshot support needs a subvolume

SPEC section 8.1 gets one more condition for active support: `snapshots_dir` is the root of a btrfs subvolume. That
is true when its inode number is 256, as btrfs-progs tests it. It holds for both layouts snapper uses:
- a mounted `@snapshots`;
- the nested `.snapshots` subvolume.

It fails for a plain or empty directory. That covers the mount point of an unmounted `@snapshots`, and the stub a
snapshot holds in place of a nested subvolume.

When the condition fails, support is inactive, with the reason `/.snapshots is not a btrfs subvolume`. As for every
inactive reason other than `snapshots = off`:
- the snapshots block is copied through unchanged;
- the records and the store are left alone;
- `capture` and `eliminate` refuse with `snapshot support is not active (/.snapshots is not a btrfs subvolume),
  nothing was changed`;
- so does every command that needs active support, `rollback --finish` included.

`sync` and the kernel hook say nothing about it, as for the other inactive reasons. That is my call. Kernel entries
keep working, and the user meets the reason at the next `capture`, `rollback`, or snapper error.

The check is placed after the check that `snapshots_dir` is on btrfs, and runs in normal and snapshot mode alike. In
a snapshot boot with the flat layout, `/.snapshots` is still the mounted subvolume. With the nested layout, support
is already inactive there.

### 5. SPEC

- **§1, non-goals.** "Installing or registering Limine" stays. Add that limen updates Limine binaries already on the
  ESP, the fallback loader included.
- **§6.4** is rewritten as in part 1 of this design.
- **§8.1** gets the condition and the reason of part 4.
- **§8.10.** The EFI check covers the same binaries.
- **§8.11.** Check 3 gets the new message.
- **§13.** CachyOS was checked once on a local image. Its recipe is in git history (`git log --diff-filter=D --
  test/vm/cachyos`).
- **§14** gets **M9: CachyOS**, with the acceptance below.

### 6. Tests

**Unit and fuzz tests** for the recognition, as in part 1. Integration tests against a fake ESP tree under `--root`:

- the CachyOS layout: limine.conf at the ESP root, Limine at `EFI/limine/limine_x64.efi` and `EFI/BOOT/BOOTX64.EFI`.
  Both are updated, and each gets its own message;
- a non-Limine PE file under `EFI/` stays untouched, and so does a `BOOTX64.EFI` next to limine.conf that is not
  Limine;
- Void's layout gives today's output;
- verify reports each differing binary by its path.

The fixtures are small synthetic PE files with and without the marker.

**Arch VM scenarios**, two new ones. Neither changes the image.

- `limine-binaries`:
  - Set up CachyOS's ESP layout in the scenario: limine.conf at the ESP root, and the image's Limine copied to
    `EFI/limine/limine_x64.efi` and `EFI/BOOT/BOOTX64.EFI`.
  - Add a non-Limine PE under `EFI/`. A copy of `vmlinuz-linux` will do, since it is an EFI stub.
  - Make both Limine copies old, by appending a byte as `limine-upgrade` does.
  - `arch_reinstall limine`. Both copies then equal `/usr/share/limine/BOOTX64.EFI`, the non-Limine file is
    unchanged, and the hook's output names both copies.
  - Reboot into limen's entry, which proves the layout boots.
- `rollback-nested-snapshots`:
  - Turn the image's flat `@snapshots` into a nested `/@/.snapshots`: unmount it, drop its fstab line, and move the
    subvolume under `@` from the top level.
  - `limen rollback --dry-run N` refuses with the new message.
  - Run the README's move commands verbatim. Keep them in a `lib.sh` helper, as `arch_replace_nested_subvolumes`
    does. Between the `mv` and the `mount`:
    - `limen sync` leaves the snapshots block and the store unchanged;
    - `limen capture` refuses with the reason `/.snapshots is not a btrfs subvolume`.
  - Replace systemd's subvolumes. snapper creates a new snapshot, which gets an entry.
  - Roll back to it and reboot. `--finish` deletes `@.old` with nothing to move.

**The throwaway CachyOS image**, `test/vm/cachyos/`:

- **The recipe.** It is built like the Arch image, from Arch's bootstrap tarball, with CachyOS's keyring, mirror list
  and generic `[cachyos]` repository added. Using only the generic repository is my call: the `-v3` and `-v4`
  repositories need a matching CPU.
- **What it copies from the installer**, at the pinned commit:
  - the partitions, subvolumes and mount options;
  - the packages: `linux-cachyos`, `linux-cachyos-lts`, `limine`, `limine-mkinitcpio-hook`,
    `limine-snapper-sync`, `cachyos-snapper-support`, `snapper`, `snap-pac` and `btrfs-assistant`;
  - the `HOOKS` line and the `10-limine-snapper-sync.conf` drop-in;
  - `/etc/default/limine` and the first limine.conf, then `limine-update`;
  - `limine-snapper-sync.service` enabled;
  - the "Fresh CachyOS Installation" snapshot;
  - a first boot, which makes systemd's subvolumes.

  The recipe names the installer commit it follows.
- **Its scenarios** follow the README's CachyOS section verbatim, as root, and then check:
  - mkinitcpio builds without errors or missing hooks;
  - `vmlinuz-linux-cachyos` and `initramfs-linux-cachyos.img` are at the ESP root;
  - `limen sync` writes the block, and the reboot boots limen's entry;
  - a `snapper create` snapshot gets an entry, and the entry boots read-only with the overlay;
  - a snap-pac transaction gets entries;
  - `pacman -S limine` updates both Limine binaries;
  - a rollback to a snapshot works, and `--finish` needs nothing moved.
- **Lifetime.** The user builds it (`just vm build cachyos`, which needs root and the network), and I run its
  scenarios. When they pass and the README matches them, the last commit on the branch deletes `test/vm/cachyos/`.
  CI's matrix names `void` and `arch`, so CI never sees the recipe.

**Acceptance of M9.** In the Arch VM:

- `limine-binaries` passes;
- `rollback-nested-snapshots` passes;
- every other Arch and Void scenario still passes.

Once, on the local CachyOS image, every check above passes. `zig build test` and `just lint` are clean.

### 7. Release note and lint

- **Release notes.** Two changie notes. The first, kind `Fixed`, says that snapshot support needs `/.snapshots` to be
  a btrfs subvolume, so an unmounted `@snapshots` no longer makes `sync` drop every snapshot entry. The second, kind
  `Changed`, says that `sync`, the kernel hook and `verify` handle every Limine EFI binary under `EFI/` and next to
  `limine.conf`, such as `EFI/limine/limine_x64.efi` and the fallback `EFI/BOOT/BOOTX64.EFI`, and only Limine
  binaries. A last sentence names the new message of the rollback refusal.
  The README section is docs and needs no note.
- **Lint.** The distribution-name check in `prek.toml` gets `CachyOS` added, so `src/` stays free of it. This is my
  call.

## Left to the builder

- The module and function names, and how the walk under `EFI/` is written.
- The exact README commands for the move and the CachyOS steps, as long as the scenarios run them verbatim.
- How the CachyOS recipe gets a firmware boot entry, or relies on the fallback loader, and how much of the Arch
  recipe it shares. It is deleted before the merge, so sharing through copying is fine.
- Splitting the CachyOS checks into one or more scenarios.

## Appendix: CachyOS facts this design relies on

All were read from the installer and package sources on 2026-12-14. Nothing was observed on an installed system,
and the local image is where they get checked.

- **The ESP.** `/boot`, FAT32, 4096 MiB, `defaults,umask=0077`. limine.conf is at `/boot/limine.conf`. Limine is at
  `/boot/EFI/limine/limine_x64.efi`, with a firmware entry "Limine". The fallback `/boot/EFI/BOOT/BOOTX64.EFI` is
  created when missing.
- **btrfs.** `/@`, `/@home`, `/@root`, `/@srv`, `/@cache`, `/@tmp`, `/@log`, with
  `noatime,compress=zstd` (`zstd:1` on NVMe). There is no `@snapshots`, so snapper's `/.snapshots` is nested in
  `@`. fstab has `subvol=/@`.
- **The command line.** `quiet nowatchdog [splash] rw rootflags=subvol=/@ root=UUID=…`, from
  `/etc/default/limine`.
- **mkinitcpio.** `HOOKS=(base systemd autodetect microcode modconf block keyboard sd-vconsole filesystems)`, plus
  `plymouth` when installed. A drop-in `/etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf` adds
  `HOOKS+=(sd-btrfs-overlayfs)`. limine-mkinitcpio-hook's `/etc/pacman.d/hooks/90-mkinitcpio-install.hook` masks
  Arch's, and writes kernels to `/boot/<machine-id>/<pkgbase>/`.
- **The first limine.conf.** `timeout: 5`, `default_entry: 2`, `remember_last_entry: yes`, a theme, and
  `/+CachyOS`. limine-entry-tool fills it.
- **snapper.** `cachyos-snapper-support` creates the config `root` from its template, with `NUMBER_LIMIT=2-50` and
  `TIMELINE_CREATE=no`, and enables `snapper-cleanup.timer`. It depends on snap-pac.
- **limine-snapper-sync.** `limine-snapper-sync.service` is enabled, along with a snapper plugin and
  `10-limine-snapper-lock.hook`.
- **Package versions.** limine 12.11.3, snapper 0.13.2, snap-pac 3.0.1, mkinitcpio 42.2.
