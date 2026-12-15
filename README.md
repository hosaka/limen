<div align="center">
  <h1>Limen</h1>
  <img src="assets/limen-icon.svg" alt="The limen icon: three stacked L shapes in lime green" width="150">
</div>

[![AI:W WRITE](https://img.shields.io/badge/AI-WRITE-grey?style=flat&logoSize=auto&labelColor=13171f)](https://0rwx.com)

Limen keeps the [Limine](https://github.com/Limine-Bootloader/Limine) boot menu of a Linux system in sync with its kernels and makes btrfs snapshots taken by [snapper](https://github.com/openSUSE/snapper) bootable. It is a single, dependency-free Zig binary that replaces [limine-entry-tool](https://gitlab.com/Zesko/limine-entry-tool) and [limine-snapper-sync](https://gitlab.com/Zesko/limine-snapper-sync).

## What it does

`limen sync` rebuilds the kernels block of `limine.conf` from the installed kernels and refreshes the Limine EFI binaries on the ESP, from `/usr/share/limine` or the directory `efi_dir` names in `/etc/limen.conf`. The newest kernel becomes the top-level menu entry and the other kernels go into an "other kernels" directory, newest first. Everything outside the block is left untouched, and limine.conf is only rewritten when its content changes. limen reads the current state each time, so it never needs to be told what changed.

With snapper, limen can also give snapshots their own boot entries, which boot a snapshot read-only with its changes kept in RAM. See [Snapshot entries](#snapshot-entries). They are optional: without them limen manages the kernel entries only and needs neither btrfs nor snapper.

## Requirements

- A UEFI system that boots Limine, with the EFI system partition (ESP) mounted at `/boot`. Set `esp` in `/etc/limen.conf` for another mount point.
- The kernels on the ESP as `vmlinuz-<version>`, each with an optional `initramfs-<version>.img`, where `<version>` is the kernel's module directory in `/usr/lib/modules`, or, on Arch, as `vmlinuz-<pkgbase>` and `initramfs-<pkgbase>.img`, where `<pkgbase>` is named by `/usr/lib/modules/<version>/pkgbase`. A kernel gets an entry only while `/usr/lib/modules/<version>/modules.builtin` exists, so files left behind by a removed kernel are skipped.
- limine.conf on the ESP. limen looks for it in `EFI/limine/`, `EFI/BOOT/`, `limine/` and the root of the ESP, in that order, set `limine_conf` to name it.
- On btrfs, a `rootflags=subvol=` on the kernel command line that names the root subvolume by its own path, not through a symlink. Through a symlink, limen takes every boot for the time between a [rollback](#rolling-back-to-a-snapshot) and its reboot, in which `sync` refuses. limen could only see the symlink by mounting the top level of the file system on every run.
- Zig 0.17.1 to build.

Snapshot entries need btrfs, snapper and an initramfs from dracut, or from mkinitcpio with limen's hook, on top. See [Snapshot entries](#snapshot-entries).

## Building and installing

```sh
zig build -Doptimize=ReleaseSafe
sudo install -m 755 zig-out/bin/limen /usr/local/bin/limen
```

## Install from a release

Each release on the releases page has an archive, `limen-<version>-x86_64-linux.tar.gz`, with a static binary. Unpack it into `/usr/local` (`sudo tar -xzf limen-<version>-x86_64-linux.tar.gz -C /usr/local --strip-components=1`) to get `/usr/local/bin/limen`, then copy the files under `/usr/local/share/limen/` as described in [Files in dist/](#files-in-dist).

## Setting up on Arch

limen finds the kernels Arch's mkinitcpio and dracut put on the ESP, `vmlinuz-<pkgbase>` and `initramfs-<pkgbase>.img` (for example `vmlinuz-linux`). The newest kernel by version becomes the top-level entry and the other kernels go into an "other kernels" directory.

1. Install limen from the release archive as described above.
2. Copy the two hooks from `/usr/local/share/limen/arch/hooks/` to `/etc/pacman.d/hooks/`, for example `sudo install -D -m 644 /usr/local/share/limen/arch/hooks/95-limen.hook /etc/pacman.d/hooks/95-limen.hook` and the same for `00-limen-guard.hook`.
3. Mount the ESP at `/boot`. Limine reads only FAT, so the kernels must be on it. A kernel installed before the ESP was at `/boot` needs installing again (`sudo pacman -S linux`), so that its hook writes `vmlinuz-linux` and `initramfs-linux.img` to the ESP.
4. Follow [Setting up limine.conf](#setting-up-limineconf).
5. For [snapshot entries](#snapshot-entries), copy `/usr/local/share/limen/arch/initcpio/install/limen-overlay` to `/etc/initcpio/install/` and `/usr/local/share/limen/arch/mkinitcpio.conf.d/limen.conf` to `/etc/mkinitcpio.conf.d/`, then run `sudo mkinitcpio -P`. With dracut, install `dist/dracut/limen.conf` instead, as described in [Snapshot entries](#snapshot-entries). Then install the snapper plugin `dist/snapper/plugins/50-limen` as `/usr/lib/snapper/plugins/50-limen`.
6. Before the first [rollback](#rolling-back-to-a-snapshot), replace the two subvolumes systemd makes in `/var/lib` with plain directories, as described there.

Microcode comes from the initramfs (mkinitcpio's `microcode` hook, dracut's default), so limen adds no microcode lines.

limine-entry-tool and limine-snapper-sync are not compatible with limen and must not be used together.

## Setting up on CachyOS

CachyOS is set up like Arch, with a few differences. Its installer sets up Limine with limine-mkinitcpio-hook, which includes limine-entry-tool, and with limine-snapper-sync. These are not compatible with limen and must not be used together. Before Arch's steps, disable limine-snapper-sync's service, delete the installer's mkinitcpio drop-in for their initramfs hook, and remove both packages:

```sh
sudo systemctl disable --now limine-snapper-sync.service
sudo rm /etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf
sudo pacman -R limine-snapper-sync limine-mkinitcpio-hook
```

Removing limine-mkinitcpio-hook unmasks mkinitcpio's own pacman hook, and installing both kernels again makes that hook write them to the ESP root:

```sh
sudo pacman -S linux-cachyos linux-cachyos-lts
```

Then move snapper's `/.snapshots`, which CachyOS nests in `@`, into a top-level `@snapshots` with the commands under [Rolling back to a snapshot](#rolling-back-to-a-snapshot).

A Secure Boot setup from limine-entry-tool needs `secure_boot = yes` in `/etc/limen.conf` before Arch's step 4, see [Secure Boot](#secure-boot), and a `sudo limen sync` after the `sed` below, which enrolls the edited limine.conf.

The ESP is already at `/boot`, as Arch's step 3 needs. After Arch's step 4, delete the installer's `default_entry: 2` and `remember_last_entry: yes`, which `limen init` warns about, so that Limine boots limen's entry, the first in the menu:

```sh
sudo sed -i -e '/^default_entry:/d' -e '/^remember_last_entry:/d' /boot/limine.conf
```

## Files in dist/

The build does not install anything outside the binary. Deploy these files yourself:

| In the repository                                 | On the system                                  |
| ------------------------------------------------- | ---------------------------------------------- |
| `dist/void/kernel.d/post-install/60-limen`        | `/etc/kernel.d/post-install/60-limen`          |
| `dist/void/kernel.d/post-remove/60-limen`         | `/etc/kernel.d/post-remove/60-limen`           |
| `dist/arch/hooks/00-limen-guard.hook`             | `/etc/pacman.d/hooks/00-limen-guard.hook`      |
| `dist/arch/hooks/95-limen.hook`                   | `/etc/pacman.d/hooks/95-limen.hook`            |
| `dist/snapper/plugins/50-limen`                   | `/usr/lib/snapper/plugins/50-limen`            |
| `dist/dracut/limen.conf`                          | `/etc/dracut.conf.d/limen.conf`                |
| `dist/arch/initcpio/install/limen-overlay`        | `/etc/initcpio/install/limen-overlay`          |
| `dist/arch/mkinitcpio.conf.d/limen.conf`          | `/etc/mkinitcpio.conf.d/limen.conf`            |
| `dist/limen.conf`                                 | `/etc/limen.conf`                              |

`dist/void/` holds the kernel hook for Void Linux's xbps. It is a thin shim that runs `limen kernel-hook` from `/usr/local/bin`, or from `/usr/bin` when there is none there, and does nothing while limen is not installed. The `post-remove` entry is a symlink to the `post-install` script, so keep it a symlink when copying. On Void, kernel packages are preserved, so `xbps-remove` leaves a kernel's files in place and limen keeps its entry, without the deleted initramfs, until `vkpurge rm <version>` removes them. `dist/arch/hooks/95-limen.hook` is the pacman hook for Arch. After a kernel is installed, upgraded or removed, or limine is upgraded, it runs `limen kernel-hook` the same way, from `/usr/local/bin` or `/usr/bin`, and does nothing while limen is not installed. Its `95-` prefix makes it run after the `90-` hooks of mkinitcpio and dracut that put the kernel and initramfs on the ESP. `dist/snapper/plugins/50-limen` is a snapper plugin, a shim of the same kind that runs `limen snapper-plugin`: it gives a new snapshot its entry and removes the entry of a deleted one. `dist/arch/hooks/00-limen-guard.hook` runs `limen kernel-guard` before a kernel package changes. `dist/dracut/limen.conf` adds dracut's `overlayfs` module to the initramfs, which snapshot entries need. With mkinitcpio, `dist/arch/initcpio/install/limen-overlay` is the hook that adds the overlay to the initramfs and `dist/arch/mkinitcpio.conf.d/limen.conf` puts it in `HOOKS`. The snapper plugin and the dracut or mkinitcpio files are only needed for [snapshot entries](#snapshot-entries). `dist/limen.conf` lists every setting, commented out with its default. Limen runs without the file.

On distributions other than Void and Arch, have the package manager run `limen kernel-hook` after a kernel or its initramfs is installed or removed, and after limine is upgraded so the ESP gets the new EFI binaries. It does what `sync` does, but exits quietly when there is no ESP or no limine.conf (unless `limine_conf` names one), so a system that boots another way is left alone. It also keeps the kernel entries current, with a warning, when it cannot read the snapshot data.

## Commands

```
limen [options] <command>
```

| Command                        | Purpose                                                              |
| ------------------------------ | -------------------------------------------------------------------- |
| `sync`                         | Rebuild limine.conf: update the EFI binaries and render the kernels and snapshots blocks. |
| `list`                         | Show the ESP, limine.conf, the kernels, the snapshots and the store. |
| `init`                         | Add the kernels block, the command line macro and, where snapshot entries can work, the snapshots block to limine.conf. |
| `capture <N>...`               | Give snapper snapshot N an entry: store its kernel and initramfs on the ESP and add the entry. |
| `eliminate <N>...`             | Remove the entry of snapshot N. The snapshot itself is kept.         |
| `restore-kernels <N>`          | Copy snapshot N's kernel and initramfs back to the ESP root and make the kernel entries match N's modules, for a rollback done by hand, see [Rolling back to a snapshot](#rolling-back-to-a-snapshot). |
| `verify`                       | Re-read the store files of the snapshot entries from the ESP and check the kernel files and the EFI binaries, see [Checking the store](#checking-the-store). |
| `rollback [<N>]`               | Make snapshot N the root subvolume again, keep the old root as `<root>.old` and restore N's kernels, see [Rolling back to a snapshot](#rolling-back-to-a-snapshot). |
| `scan`                         | Print a Limine entry for each other system in the firmware's boot menu, to paste into limine.conf, see [Dual boot](#dual-boot). |
| `kernel-hook [<argument>...]`  | Entry point for kernel hook scripts, not meant to be typed.          |
| `kernel-guard [<argument>...]` | Entry point for the pacman guard hook, not meant to be typed.        |
| `snapper-plugin <action> <subvolume> <fstype> <number>` | Entry point for the snapper plugin, not meant to be typed. |

| Option                | Purpose                                                                 |
| --------------------- | ----------------------------------------------------------------------- |
| `-n`, `--dry-run`     | Print the planned file actions and the new limine.conf, change nothing. `rollback` needs root for it too. |
| `-c`, `--config FILE` | Config file (default `/etc/limen.conf`, a missing default file means defaults). |
| `-r`, `--root DIR`    | Operate on the system mounted at DIR (default `/`), its snapshot entries are left as they are. |
| `--cmdline VALUE`     | The value of the command line macro, only for `init`.                   |
| `--force`             | Capture a snapshot again that already has an entry (`capture`), or replace a different file with the same name (`restore-kernels`). |
| `--repair`            | Restore damaged store files from matching ESP files and drop the entries it cannot repair, only for `verify`. |
| `--finish`            | After a rollback and the reboot, delete the old root and the kernel files without modules, only for `rollback`. |
| `--undo`              | Put the old root back after a rollback, only for `rollback`. |
| `-y`, `--yes`         | Go on without the question of `rollback` and `--finish`, only for `rollback`. |
| `--protocol efi\|efi_boot_entry` | The form of every entry `scan` prints, only for `scan`.         |
| `-v`, `--verbose`     | Explain decisions.                                                      |
| `-h`, `--help`        | Show the help.                                                          |
| `-V`, `--version`     | Show the version (with limen's icon when run in a terminal).            |

Every mutating run is appended to `/var/log/limen.log`. With `log = syslog` in `/etc/limen.conf` the line goes to the system logger through `/dev/log` instead, and to the file when nothing receives it there.

Whenever limine.conf changes, limen first writes the previous version next to it as `limine.conf.old`. To undo a change, copy it back, for example `sudo cp /boot/EFI/limine/limine.conf.old /boot/EFI/limine/limine.conf` (use the directory your limine.conf lives in).

## Setting up limine.conf

limen owns the blocks of limine.conf between its marker lines, one for the kernels and, if you want snapshot entries, one for the snapshots, and copies the rest through byte for byte. To add the blocks to an existing limine.conf, run

```sh
sudo limen init
```

`init` adds these lines right before the first menu entry, or at the end of the file when there is none. Comment lines directly above the first entry stay with it, so the new lines go above them. When only the macro is missing, it goes above `# BEGIN limen kernels`:

- the command line macro, `${CMDLINE}=...`, set to the running kernel's command line (without the `BOOT_IMAGE=` and `initrd=` parameters other bootloaders add), or to the value given with `--cmdline`
- the two marker lines, `# BEGIN limen kernels` and `# END limen kernels`, which delimit the kernels block
- on the running system (not under `--root`), when `/.snapshots` exists on the btrfs file system of `/`, the two marker lines of the snapshots block, `# BEGIN limen snapshots` and `# END limen snapshots` (see [Snapshot entries](#snapshot-entries))

It puts one blank line between each part it adds and around them, without doubling a blank line already there. It adds only what is missing, keeps the previous file as `limine.conf.old`, and does nothing when the file already has the kernels block and the macro. Under `--root`, the running kernel's command line is not the target's, so pass `--cmdline`. Then run `limen sync --dry-run` to see the entries, and `sudo limen sync` to write them.

On btrfs, `${CMDLINE}` should carry `rootflags=subvol=<root subvolume>`, for example `rootflags=subvol=/@`. limen warns when it does not, or when it names the root with `subvolid=`, because a rollback replaces the root subvolume and an id or an initramfs default would then boot the old one, see [Rolling back to a snapshot](#rolling-back-to-a-snapshot).

Existing entries stay as they are. limen's entry comes first in the menu, so Limine boots it by default once the block is filled, unless limine.conf sets `default_entry` or `remember_last_entry`, `init` warns about both. Delete the old entries for this system once limen's boot.

To do it by hand instead, limine.conf needs:

- the line `# BEGIN limen kernels` and the line `# END limen kernels`, each exactly once, which delimit the block limen owns
- the line that defines the command line macro, `${CMDLINE}=...`, exactly once and with a value. The macro name can be changed with `cmdline_macro` in `/etc/limen.conf`

For example, with an entry for Windows that [`limen scan`](#dual-boot) printed:

```
timeout: 3

${CMDLINE}=root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rw loglevel=4

# BEGIN limen kernels
# END limen kernels

/Windows Boot Manager
    comment: firmware entry Boot0000
    protocol: efi_boot_entry
    entry: Windows Boot Manager
```

With two kernels installed, `limen sync` turns the block into:

```
# BEGIN limen kernels
/Void Linux
    comment: kernel 6.18.67_1
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: ${CMDLINE}
/Void Linux (other kernels)
//6.12.121_1
    protocol: linux
    path: boot():/vmlinuz-6.12.121_1
    module_path: boot():/initramfs-6.12.121_1.img
    cmdline: ${CMDLINE}
# END limen kernels
```

The entries are titled with `PRETTY_NAME` from `/etc/os-release`, set `title` in `/etc/limen.conf` to change
it.

`limen list --all` lists the menu in Limine's order, showing where limen's blocks sit and which entry boots by default:

```
menu
  1  Void Linux             linux            limen kernels     default
  2  Void Linux snapshots   2 sub-entries    limen snapshots
  3  Windows                efi
  4  Windows Boot Manager   efi_boot_entry
```

## Dual boot

To boot another system from Limine's menu, run

```sh
limen scan
```

It needs no root and writes nothing. It reads the firmware's boot entries and prints a Limine entry for each one that starts another system, in boot order. Paste the ones you want into limine.conf after the global options and outside limen's blocks, for example at the end of the file. Limine boots the first entry by default, so an entry pasted above limen's kernels block becomes the default. What you paste is yours, limen never touches it, and nothing keeps it in step with the firmware afterwards. `scan` leaves out the entry this boot came through (Limine itself), inactive entries, entries marked as applications rather than boot entries, and entries without a file path, such as the `UEFI:CD/DVD Drive` placeholders. `-v` lists what it skipped and why.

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

Windows gets `efi_boot_entry` and every other system gets `efi`. Loaded by Limine, Windows' boot manager starts after a program that the firmware measures into the TPM and Windows does not expect, so BitLocker can ask for its recovery key, and again after every Limine update. `efi_boot_entry` has the firmware start the boot manager itself, as it does without Limine, at the cost of one more firmware start. For other systems the direct load saves that restart. `--protocol efi` or `--protocol efi_boot_entry` prints the entries in that form whenever it can. An entry that `efi` cannot load still gets `efi_boot_entry`, with a warning under `--protocol efi`: one that is not on a GPT partition, since a `guid()` path cannot name it, or one whose path Limine cannot read, such as a path with a `#` or `${` in it.

Two things to know:

- `efi_boot_entry` needs Limine 11.0.0 or later, and Limine finds the entry by its name. Firmware entries with the same name therefore all boot the first one, whatever their comments say.
- Limine matches long file names by case on FAT, and the firmware's path is not always in the case on disk. For `efi` entries, mount the other system's ESP while scanning, so that `scan` can print the path as it is on disk. When the partition is not mounted, `scan` warns that it could not check the case.

## Snapshot entries

A snapshot entry boots a snapper snapshot of `/` read-only, with a RAM overlay on top: the system comes up as it was when the snapshot was taken, and every change to `/` is lost at the next reboot. Only the root is the snapshot. File systems that its `/etc/fstab` mounts, such as a separate `/home` subvolume, are the live ones, and changes there stay. limen keeps its own copy of the kernel and initramfs each entry boots, on the ESP, so the entry still works after a kernel update has removed them from `/boot`.

Snapshot entries are optional. They need:

- `/` on btrfs, with snapper's snapshots in `/.snapshots` on the same btrfs file system, made by a snapper config for `/`. Set `snapshots_dir` and `snapper_subvolume` for other paths. limen reads the snapshots' subvolume paths from the mount table instead of assuming a layout.
- An initramfs with an overlay for the read-only root, compressed with zstd or gzip or not at all (mkinitcpio's and dracut's defaults). With dracut, install `dist/dracut/limen.conf` as `/etc/dracut.conf.d/limen.conf`, which adds dracut's `overlayfs` module, and regenerate the initramfs. On Arch with mkinitcpio, install `dist/arch/initcpio/install/limen-overlay` and `dist/arch/mkinitcpio.conf.d/limen.conf` (the `systemd` hook must be in `HOOKS`) and run `mkinitcpio -P`. An entry boots the initramfs that was on the ESP when its snapshot was captured, so a snapshot captured before this step boots without the overlay until it is captured again (`limen capture --force <N>`). On Arch such a capture was refused, and `limen capture <N>` adds the entry.
- The snapper plugin: install `dist/snapper/plugins/50-limen` as `/usr/lib/snapper/plugins/50-limen`, and create the directory first if snapper's package did not. snapper runs it as root for every snapshot it creates, changes or deletes. limen is tested with snapper 0.13.1.
- The snapshots block in limine.conf, two marker lines like the kernels block's:

  ```
  # BEGIN limen snapshots
  # END limen snapshots
  ```

  `limen init` adds them along with the kernels block when `/.snapshots` exists on the btrfs file system of `/`. In a limine.conf that already has the kernels block, add the two lines yourself, for example right below `# END limen kernels`. Without them, `sync` and the kernel hook leave snapshots alone, the plugin does nothing, and `limen capture` names the two lines.

When snapper creates a snapshot, the plugin captures it: limen picks the newest kernel on the ESP that has an initramfs and whose modules are in the snapshot, copies the kernel and the initramfs into `<esp>/limen/store/`, and adds the entry. The store holds one copy of each file, named after its BLAKE2b hash, however many entries use it, so snapshots taken between kernel updates add no files. The entry's paths carry the full hash, and Limine checks it before booting. When snapper deletes a snapshot, the plugin removes its entry, and limen deletes the store files no entry uses any more. When a snapshot's description changes, so does its entry's title. `limen sync` never adds an entry, but it keeps the existing ones up to date and drops those of deleted snapshots.

With the limine.conf from above and snapper's snapshots in an `@snapshots` subvolume, the block looks like this:

```
# BEGIN limen snapshots
/Void Linux snapshots
    comment: read-only root with a RAM overlay, changes are lost at reboot
//12  2026-12-08 11:37  before driver update
    comment: snapper snapshot 12 (single), kernel 6.18.67_1
    protocol: linux
    path: boot():/limen/store/<32 hex digits>#<128 hex digits>
    module_path: boot():/limen/store/<32 hex digits>#<128 hex digits>
    cmdline: root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rw loglevel=4 rootflags=subvol=/@snapshots/12/snapshot rd.overlay=1
# END limen snapshots
```

Entries are listed newest first, with the snapshot's number, local time and description. The command line is the macro's value with the snapshot's subvolume in `rootflags=` and with `rd.overlay=1`, which tells dracut to set up the overlay (on a root with systemd's volatile root, `systemd.volatile=overlay systemd.mask=systemd-remount-fs.service` instead), `snapshot_cmdline_append` in `/etc/limen.conf` adds more parameters, but may not set `rootflags`, which limen sets itself.

Three settings in `/etc/limen.conf` decide which snapshots keep an entry:

- `max_entries` (default 10, `0` for no limit): only the newest snapshots keep their entries, the oldest are dropped first.
- `reserve` (default `auto`): the free space limen leaves on the ESP, so that the next kernel install fits. `auto` is twice the size of the largest `vmlinuz-*` and the largest `initramfs-*.img` in the ESP root together, a number sets it in MiB. When free space would fall below it, limen drops the oldest entries to free their files in the store.
- `skip_types`: snapper snapshot types (`single`, `pre`, `post`) that get no entry. `skip_types = post`, for example, keeps only the `pre` snapshot of each pre/post pair, the state before a change. It applies when a snapshot is captured, entries that exist stay.

Dropping an entry never deletes the snapshot. A capture that these limits would drop right away fails instead and says why, for example `limen: not enough space on /boot for snapshot 12: 40 MiB short of the reserve of 262 MiB, nothing was changed`.

To manage entries by hand, for example for snapshots taken before the plugin was installed:

```sh
sudo limen capture 12          # give snapshot 12 an entry
sudo limen capture --force 12  # capture it again with the kernel and initramfs on the ESP now
sudo limen eliminate 12        # remove its entry, the snapshot is kept
```

Both take several snapshot numbers, and `--dry-run` shows what they would do. `capture` refuses a snapshot that has no modules for any kernel on the ESP that has an initramfs, and one whose type `skip_types` leaves out.

`limen list` shows which snapshots have an entry and the kernel it boots, and why the others have none:

```
$ limen list
booted   normal (kernel 6.18.67_1)
esp      /boot: 3.61 GiB free of 4.00 GiB, reserve 262 MiB, store 261 MiB in 4 files
config   /boot/EFI/limine/limine.conf

kernels
  6.18.67_1   default

snapshots
  12  2026-12-08 11:37  single  before driver update   kernel 6.18.67_1
  11  2026-12-07 18:20  post    system update          no entry (skip_types)
  10  2026-12-07 18:12  pre     system update          kernel 6.18.60_1
   3  2026-11-02 09:15  single  fresh install          no entry (no modules for any kernel on the ESP)
```

Snapshot 10's entry boots the kernel from before the update, which is no longer in `/boot`. After booting a snapshot entry, the first line reads `booted   snapshot 10 (kernel 6.18.60_1)`. The ESP still belongs to the installed system then, so `sync`, `capture`, `eliminate`, `init` and `verify --repair` refuse to change it, and the kernel hook and the plugin leave it alone, so that installing a package inside the snapshot does not fail.

Don't install, update or reconfigure kernels while booted into a snapshot. limen's message that the ESP was not changed covers only limen's own writes: the kernel package still writes its files to the ESP, and the initramfs generator rebuilds the initramfs there from the snapshot. If it happened, boot the normal entry, then reinstall or reconfigure the kernel package.

Without root, `list` may not be able to read the snapshots. It then still shows the kernels, and the snapshots section reads `could not read /.snapshots: permission denied, re-run as root to see the snapshot entries`, `sudo limen list` shows them. `sudo limen list` also shows a rollback that `rollback --finish` has not ended yet.

When the plugin fails, for example because the ESP has no room for a snapshot's kernel and initramfs above the reserve, snapper prints `Server-side plugin '/usr/lib/snapper/plugins/50-limen' failed.` and exits 1, but it still creates or deletes the snapshot. snapper does not show the plugin's output: the reason is in limen's log (`/var/log/limen.log`, or the system log with `log = syslog`), or in `/var/log/snapper.log` when limen could not start at all, for example because `/etc/limen.conf` is invalid. After fixing the cause, `sudo limen capture <N>` adds a missing entry, and `sudo limen sync` drops the entry of a snapshot that is gone.

To stop using snapshot entries, remove the two marker lines of the snapshots block along with the entries between them, or set `snapshots = off` in `/etc/limen.conf`, which keeps the marker lines and empties the block. The plugin then only logs that it has nothing to do. Either way, the records and the store in `<esp>/limen/` stay until you remove them: run `sudo limen eliminate <N>` for each snapshot with an entry first, while the block is still in use, or delete `<esp>/limen` afterwards.

### Checking the store

FAT keeps no checksums, so a store file can go bad unnoticed until its entry is booted. Run `sudo limen verify` by hand before a risky update or a rollback. It reads the files from the device, not from memory, changes nothing and exits 1 when it found a problem.

```
$ sudo limen verify
limen: /boot/limen/store/3f2a91c04b7e8d10a2f3e4b5c6d7e8f9 is damaged (initramfs of snapshot 4, kernel 6.18.67_1), /boot/initramfs-6.18.67_1.img can restore it
limen: checked 4 store files (262 MiB), 2 kernels and 1 EFI binary: 1 problem, re-run with --repair
```

`sudo limen verify --repair` restores a damaged store file from the kernel files in `/boot` when they still match, drops the entries it cannot repair and otherwise does what `sync` does. An empty kernel file is only reported. `--repair` exits 0 when every entry left in limine.conf boots from intact files, also after dropping entries, and 1 when a problem it cannot fix is left.

## Rolling back to a snapshot

When the system is broken but a snapshot entry from before the breakage boots and works, `limen rollback` makes that snapshot the system again. In one run it replaces the root subvolume with a writable copy of snapshot N, keeps the old root next to it as `<root>.old` (`@.old` for a root of `@`) and restores N's kernel and initramfs to the ESP root, so that the normal entry boots a kernel the new root has modules for. It works from a normal boot and from a snapshot boot of any snapshot.

It needs:

- `${CMDLINE}` naming the root subvolume by its own path, for example `rootflags=subvol=/@`, not through a symlink. The copy of the snapshot is a new subvolume with a new id, and the snapshot's initramfs may have the old root's id built in, which only a path on the command line overrides. `rollback` refuses without it, and `sync` warns about it.
- The snapshots in a subvolume of their own outside the root, such as `@snapshots` mounted at `/.snapshots` next to `@`, as in the example under [Snapshot entries](#snapshot-entries). With snapper's default layout, `/.snapshots` is nested in the root subvolume, and the swap would move every snapshot into `@.old` with the old root.

  To move a nested `/.snapshots` into a top-level `@snapshots` once, run this while no package manager or snapper is running. It mounts the btrfs top level, moves the directory, and derives the new `/etc/fstab` line from the one for `/`, with `subvol=/@snapshots` and without the `subvolid=` of `@`. It assumes the root subvolume is `@`, and stops at the first command that fails:

  ```sh
  sudo mount -o subvolid=5 "UUID=$(findmnt -no UUID /)" /mnt &&
    sudo mv /mnt/@/.snapshots /mnt/@snapshots &&
    sudo mkdir /.snapshots &&
    awk '$2 == "/" { n = split($4, o, ","); opts = ""; for (i = 1; i <= n; i++) if (o[i] !~ /^subvol(id)?=/) opts = opts o[i] ","; print $1, "/.snapshots", $3, opts "subvol=/@snapshots 0 0" }' /etc/fstab | sudo tee -a /etc/fstab &&
    sudo systemctl daemon-reload &&
    sudo mount /.snapshots &&
    sudo umount /mnt
  ```

  If `mount /.snapshots` fails, remove the line just added at the end of `/etc/fstab` before you reboot, or the next boot stops in emergency mode.

- On a system with systemd, plain directories at `/var/lib/machines` and `/var/lib/portables`. At its first boot systemd makes both as subvolumes nested in the root. A snapshot does not contain them, so a rollback leaves them in `@.old`, and `--finish` refuses to delete `@.old` until they are moved. Unless you keep `systemd-nspawn` containers or portable services in them, both are empty. Replace them once, and systemd leaves the directories alone:

  ```sh
  sudo btrfs subvolume delete /var/lib/machines /var/lib/portables
  sudo mkdir -m 0700 /var/lib/machines /var/lib/portables
  ```

- Active snapshot support, the same as for snapshot entries.

From a normal boot, name the snapshot:

```sh
sudo limen rollback 12
```

In the boot of snapshot 12's entry, leave the number out and limen rolls back to the snapshot it booted:

```sh
sudo limen rollback
```

Before it changes anything, limen shows the plan and asks `[y/N]`. Answer `n` and nothing is changed. Scripts have no terminal to answer on, so they pass `--yes`. To see the new limine.conf as well, without being asked, add `--dry-run`:

```sh
sudo limen rollback --dry-run 12
```

Then reboot into the entry limen names. Once you have checked the rolled-back system, run

```sh
sudo limen rollback --finish
```

which deletes the old root and the kernel files the rolled-back root has no modules for. Without `--finish`, the old root and those kernel files stay.

If the rolled-back system does not work, `sudo limen rollback --undo` puts the old root back and renders the kernel entries for it. It runs in the rolled-back system, in a snapshot boot, or before the reboot. After an undo in the rolled-back system or a snapshot boot, reboot into the entry limen names. An undo before the reboot needs none, as the old root is still the running system. Then run `sudo limen rollback --finish`, which now deletes the copy of the snapshot, together with whatever was changed in the rolled-back system since the rollback.

Things to know:

- Until the reboot, `sync` and the kernel hook refuse, because the running system is still the old root. Kernel updates wait for the reboot.
- Changes made between the rollback and the reboot stay in `@.old`.
- Subvolumes nested in the root, such as container storage, are not part of a snapshot. They stay in `@.old`, and `rollback` warns about each one. `--finish` refuses until they are moved or deleted.
- `--finish` also refuses while the old root is the btrfs default subvolume. The message names the `btrfs subvolume set-default` command that fixes it.
- With `remember_last_entry` or `default_entry` in limine.conf, Limine may boot snapshot N's entry again after the reboot, which looks like a failed rollback. Pick the entry limen named on that reboot.
- The rollback needs room on the ESP only for N's two kernel files, the reserve does not apply to it. So a later `sync` may drop the oldest snapshot entries to get back above the reserve.
- limen lives in the root subvolume, so after the reboot the limen that runs is the one snapshot N had. When N is older than `rollback`, update limen before `--finish`.
- When the power fails between the swap and the new limine.conf, the normal entry may boot a kernel the new root has no modules for. Boot snapshot N's entry and run `sudo limen restore-kernels --force N`, which finishes the rollback.

A rollback done by hand is finished in snapshot N's entry with `limen restore-kernels <N>`, which does the kernel side of `rollback`.

## Secure Boot

With Secure Boot on, the firmware starts Limine only when its binary is signed with a key the firmware trusts. A hash of limine.conf enrolled in that binary then makes Limine check limine.conf against it, and every file it loads against the hash in its path. limen keeps such a setup booting when you set `secure_boot = yes` in `/etc/limen.conf`. At every change to limine.conf it enrolls the new hash in the binaries you enrolled and signs them again with [sbctl](https://github.com/Foxboron/sbctl), also when it updates them from the limine package. The kernel entries boot copies of the kernels and initramfs images in limen's store, with their hashes, as snapshot entries do. A binary you left plain stays plain. The switch is off by default, and limen then never runs sbctl.

To set it up, do steps 1 to 3 in one boot. Some firmware turns Secure Boot on as soon as step 1 enrolls your keys, and would then refuse a Limine that is not signed yet.

1. Make your own Secure Boot keys and enroll them in the firmware with sbctl, as [sbctl's README](https://github.com/Foxboron/sbctl) describes. Keep Microsoft's certificates (`sbctl enroll-keys -m`), which firmware such as a graphics card's option ROM may need. Windows with BitLocker may ask for its recovery key once the firmware's keys change, so have it at hand.
2. For each Limine binary that should boot with Secure Boot, put a fresh copy of the packaged binary in its place, enroll the hash of limine.conf in it, then sign it. Enrolling changes bytes that a signature covers, so it needs a binary that is not signed yet and comes before signing. The copy goes through a new file and a rename, so that a power cut never leaves half a boot loader. For Limine at `EFI/limine/BOOTX64.EFI` with limine.conf next to it:

   ```sh
   sudo cp /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/BOOTX64.EFI.new
   sudo mv /boot/EFI/limine/BOOTX64.EFI.new /boot/EFI/limine/BOOTX64.EFI
   sudo limine enroll-config /boot/EFI/limine/BOOTX64.EFI "$(sudo b2sum /boot/EFI/limine/limine.conf | cut -d ' ' -f 1)"
   sudo sbctl sign -s /boot/EFI/limine/BOOTX64.EFI
   ```

   With CachyOS's layout, copy the same `/usr/share/limine/BOOTX64.EFI` to `/boot/EFI/limine/limine_x64.efi`, and enroll the hash of `/boot/limine.conf` in it.
3. Set `secure_boot = yes` in `/etc/limen.conf` and run `sudo limen sync`. It moves the kernel entries to the store copies, enrolls the new limine.conf and signs the binaries again.
4. Reboot with Secure Boot turned on in the firmware.

From then on, every limen command, kernel hook and snapshot that changes limine.conf enrolls and signs the binaries again. Things to know:

- An initramfs rebuilt by a package without a kernel update, such as a graphics driver's, is booted from the next `limen sync` on, which a snapshot or a kernel update also runs. Until then the kernel's entry boots the initramfs from before the rebuild. With snap-pac and [snapshot entries](#snapshot-entries), the snapshot after each pacman transaction picks the rebuild up.
- After editing limine.conf by hand, run `sudo limen sync`, which enrolls the edited file. Without it, Limine stops at the next boot on the checksum of limine.conf.
- Under Secure Boot, Limine refuses to load a file whose path in limine.conf has no hash, except what entries with the `efi` protocol load, which the firmware checks. The entries `limen scan` prints need none, and `limen verify` warns about the paths outside limen's blocks that lack one.
- The kernel copies take as much room on the ESP as the kernels themselves, and they come before snapshot entries when limen keeps the [reserve](#snapshot-entries).
- sbctl keeps its keys in `/var/lib/sbctl`, which rolls back with the root. After a rollback to a snapshot from before the setup, limen refuses every change that needs signing, so keep a copy of the keys outside the root.

## Development

`zig build test` runs the unit and golden tests, and `just test` adds the self-test of the shell harness. `just fuzz run [limit]` fuzzes the readers of limen with Zig's built-in fuzzer, see `test/fuzz/README.md`. The acceptance tests boot a virtual machine under QEMU and run limen in it, they are described in `test/vm/README.md`. `just clean` removes Zig's cache, the images of other VM recipes, the directories of failed VM runs, and the fuzz cache (with the fuzzer's own corpus and coverage data) and run logs. It keeps the current VM image, the fuzz crash inputs and anything a running VM or fuzz run uses. Run it when nothing is building, since a build loses the cache under it.

The linters are pinned in `mise.toml`. Run `just init` once to install them and the git hook, which runs every check on commit, `just lint` runs the same checks on the whole tree. Zig is not managed by mise: use the one on your `PATH` or set `ZIG`.

# AI Use

> | How | Why |
> | :--- | :--- |
> | ![AI:W](https://github.com/jdonszelmann/0rwx.com/blob/main/static/50x50/AI-W-50x50.png?raw=true) | [AI:W](http://0rwx.com) **Limen is written with LLM assistance using [superpowers](https://github.com/obra/superpowers). I read/modify the code when necessary and steer the agent.** |

# Mirrors
This repository is hosted on <img src="https://codeberg.org/delightful-commons/delightful-humane-design/raw/branch/main/logo/forgejo.svg" width="16"/>[Forgejo](https://code.hosaka.cc/hosaka/limen) which mirrors to the following git forges:
- [<img src="https://codeberg.org/delightful-commons/delightful-humane-design/raw/branch/main/logo/github.svg" width="16"/>](https://github.com/hosaka/limen) - https://github.com/hosaka/limen

