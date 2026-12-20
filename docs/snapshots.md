# Snapshots

This page covers snapshot entries, which make snapper snapshots bootable, and how to keep them in order. Setup of each distribution is in the [README](../README.md#setup).

A snapshot entry boots a snapper snapshot of `/` read-only, with a RAM overlay on top. The system comes up as it was when the snapshot was taken, and every change to `/` is lost at the next reboot. Only the root is the snapshot. File systems that its `/etc/fstab` mounts, such as a separate `/home` subvolume, are the live ones, and changes there stay. limen keeps its own copy of the kernel and initramfs each entry boots, on the ESP, so the entry still works after a kernel update has removed them from `/boot`.

Snapshot entries are optional. Without them limen manages the kernel entries only and needs neither btrfs nor snapper.

## What an entry needs

- `/` on btrfs, with snapper's snapshots in `/.snapshots` on the same btrfs file system, made by a snapper config for `/`. Set `snapshots_dir` and `snapper_subvolume` for other paths, see [Configuration](configuration.md). limen reads the snapshots' subvolume paths from the mount table instead of assuming a layout.
- An initramfs with an overlay for the read-only root, compressed with zstd or gzip or not at all (mkinitcpio's and dracut's defaults). With mkinitcpio, `HOOKS` must have `systemd`. On Arch and CachyOS, the AUR package `limen-mkinitcpio` or `limen-dracut` provides it, and on Void the package ships the dracut snippet. Otherwise, with dracut, install `/usr/local/share/limen/dracut/limen.conf` as `/etc/dracut.conf.d/limen.conf`, which adds dracut's `overlayfs` module, and regenerate the initramfs. With mkinitcpio, install `/usr/local/share/limen/arch/initcpio/install/limen-overlay` and `/usr/local/share/limen/arch/mkinitcpio.conf.d/limen.conf` and run `mkinitcpio -P`. The setup steps of each distribution are in the README for [Void Linux](../README.md#void-linux), [Arch Linux](../README.md#arch-linux) and [CachyOS](../README.md#cachyos).

  An entry boots the initramfs that was on the ESP when its snapshot was captured, so a snapshot captured before this step boots without the overlay until it is captured again (`limen capture --force <N>`). On Arch such a capture was refused, and `limen capture <N>` adds the entry.
- The snapper plugin. The Void package and the `limen` AUR package install it. Otherwise install `/usr/local/share/limen/snapper/plugins/50-limen` as `/usr/lib/snapper/plugins/50-limen`, and create the directory first if snapper's package did not. snapper runs it as root for every snapshot it creates, changes or deletes. limen is tested with snapper 0.13.1.
- The snapshots block in limine.conf, two marker lines like the kernels block's:

  ```
  # BEGIN limen snapshots
  # END limen snapshots
  ```

  `limen init` adds them along with the kernels block when `/.snapshots` exists on the btrfs file system of `/`. In a limine.conf that already has the kernels block, add the two lines yourself, for example right below `# END limen kernels`. Without them, `sync` and the kernel hook leave snapshots alone, the plugin does nothing, and `limen capture` names the two lines.

## How entries are made

When snapper creates a snapshot, the plugin captures it. limen picks the newest kernel on the ESP that has an initramfs and whose modules are in the snapshot, copies the kernel and the initramfs into `<esp>/limen/store/`, and adds the entry.

The store holds one copy of each file, named after its BLAKE2b hash, however many entries use it, so snapshots taken between kernel updates add no files. The entry's paths carry the full hash, and Limine checks it before booting.

When snapper deletes a snapshot, the plugin removes its entry, and limen deletes the store files no entry uses any more. When a snapshot's description changes, so does its entry's title. `limen sync` never adds an entry, but it keeps the existing ones up to date and drops those of deleted snapshots.

With the limine.conf from [Configuration](configuration.md) and snapper's snapshots in an `@snapshots` subvolume, the block looks like this:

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

Entries are listed newest first, with the snapshot's number, local time and description. The command line is the macro's value with the snapshot's subvolume in `rootflags=` and with `rd.overlay=1`, which tells dracut to set up the overlay. On a root with systemd's volatile root it is `systemd.volatile=overlay systemd.mask=systemd-remount-fs.service` instead. `snapshot_cmdline_append` in `/etc/limen.conf` adds more parameters, but may not set `rootflags`, which limen sets itself.

## Which snapshots keep an entry

Three settings in `/etc/limen.conf` decide which snapshots keep an entry:

- `max_entries` (default 10, `0` for no limit): only the newest snapshots keep their entries, the oldest are dropped first.
- `reserve` (default `auto`): the free space limen leaves on the ESP, so that the next kernel install fits. `auto` is twice the size of the largest `vmlinuz-*` and the largest `initramfs-*.img` in the ESP root together, a number sets it in MiB. When free space would fall below it, limen drops the oldest entries to free their files in the store.
- `skip_types`: snapper snapshot types (`single`, `pre`, `post`) that get no entry. `skip_types = post`, for example, keeps only the `pre` snapshot of each pre/post pair, the state before a change. It applies when a snapshot is captured, entries that exist stay.

Dropping an entry never deletes the snapshot. A capture that these limits would drop right away fails instead and says why, for example `limen: not enough space on /boot for snapshot 12: 40 MiB short of the reserve of 262 MiB, nothing was changed`.

## Managing entries by hand

For snapshots taken before the plugin was installed, for example:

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

Snapshot 10's entry boots the kernel from before the update, which is no longer in `/boot`.

Without root, `list` may not be able to read the snapshots. It then still shows the kernels, and the snapshots section reads `could not read /.snapshots: permission denied, re-run as root to see the snapshot entries`. `sudo limen list` shows them, and also shows a rollback that `rollback --finish` has not ended yet.

## Booted into a snapshot

After booting a snapshot entry, the first line of `limen list` reads `booted   snapshot 10 (kernel 6.18.60_1)`. The ESP still belongs to the installed system then, so `sync`, `capture`, `eliminate`, `init` and `verify --repair` refuse to change it. The kernel hook and the plugin leave it alone, so that installing a package inside the snapshot does not fail.

Don't install, update or reconfigure kernels while booted into a snapshot, see [Troubleshooting](troubleshooting.md#kernels-were-changed-while-booted-into-a-snapshot).

## Checking the store

FAT keeps no checksums, so a store file can go bad unnoticed until its entry is booted. Run `sudo limen verify` by hand before a risky update or a rollback. It reads the files from the device, not from memory, changes nothing and exits 1 when it found a problem.

```
$ sudo limen verify
limen: /boot/limen/store/3f2a91c04b7e8d10a2f3e4b5c6d7e8f9 is damaged (initramfs of snapshot 4, kernel 6.18.67_1), /boot/initramfs-6.18.67_1.img can restore it
limen: checked 4 store files (262 MiB), 2 kernels and 1 EFI binary: 1 problem, re-run with --repair
```

`sudo limen verify --repair` restores a damaged store file from the kernel files in `/boot` when they still match, drops the entries it cannot repair and otherwise does what `sync` does. An empty kernel file is only reported. `--repair` exits 0 when every entry left in limine.conf boots from intact files, also after dropping entries, and 1 when a problem it cannot fix is left.

## Turning entries off

To stop using snapshot entries, remove the two marker lines of the snapshots block along with the entries between them, or set `snapshots = off` in `/etc/limen.conf`, which keeps the marker lines and empties the block. The plugin then only logs that it has nothing to do.

Either way, the records and the store in `<esp>/limen/` stay until you remove them. Run `sudo limen eliminate <N>` for each snapshot with an entry first, while the block is still in use, or delete `<esp>/limen` afterwards.
