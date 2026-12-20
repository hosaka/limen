# Configuration

This page covers `limine.conf`, the kernel file layouts limen expects, and every setting of `/etc/limen.conf`. Setup itself is in the [README](../README.md#setup).

## limine.conf

limen owns the blocks of limine.conf between its marker lines, one for the kernels and, if you want snapshot entries, one for the snapshots. It copies the rest through byte for byte. To add the blocks to an existing limine.conf, run

```sh
sudo limen init
```

`init` adds these lines right before the first menu entry, or at the end of the file when there is none. Comment lines directly above the first entry stay with it, so the new lines go above them. When only the macro is missing, it goes above `# BEGIN limen kernels`:

- the command line macro, `${CMDLINE}=...`, set to the running kernel's command line (without the `BOOT_IMAGE=` and `initrd=` parameters other bootloaders add), or to the value given with `--cmdline`
- the two marker lines, `# BEGIN limen kernels` and `# END limen kernels`, which delimit the kernels block
- on the running system (not under `--root`), when `/.snapshots` exists on the btrfs file system of `/`, the two marker lines of the snapshots block, `# BEGIN limen snapshots` and `# END limen snapshots` (see [Snapshots](snapshots.md))

It puts one blank line between each part it adds and around them, without doubling a blank line already there. It adds only what is missing, keeps the previous file as `limine.conf.old`, and does nothing when the file already has the kernels block and the macro. Under `--root`, the running kernel's command line is not the target's, so pass `--cmdline`. Then run `limen sync --dry-run` to see the entries, and `sudo limen sync` to write them.

On btrfs, `${CMDLINE}` should carry `rootflags=subvol=<root subvolume>`, for example `rootflags=subvol=/@`. limen warns when it does not, or when it names the root with `subvolid=`, because a rollback replaces the root subvolume and an id or an initramfs default would then boot the old one, see [Rolling back](rollback.md).

Existing entries stay as they are. limen's entry comes first in the menu, so Limine boots it by default once the block is filled, unless limine.conf sets `default_entry` or `remember_last_entry`. `init` warns about both. Delete the old entries for this system once limen's boots.

### By hand

limine.conf needs:

- the line `# BEGIN limen kernels` and the line `# END limen kernels`, each exactly once, which delimit the block limen owns
- the line that defines the command line macro, `${CMDLINE}=...`, exactly once and with a value. The macro name can be changed with `cmdline_macro` in `/etc/limen.conf`

For example, with an entry for Windows that [`limen scan`](dual-boot.md) printed:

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

`limen sync` reads the current state each time, so it never needs to be told what changed. It rewrites limine.conf only when its content changes, and refreshes the Limine EFI binaries on the ESP from `/usr/share/limine`, or from the directory `efi_dir` names.

The entries are titled with `PRETTY_NAME` from `/etc/os-release`. Set `title` in `/etc/limen.conf` to change it.

`limen list --all` lists the menu in Limine's order, showing where limen's blocks sit and which entry boots by default:

```
menu
  1  Void Linux             linux            limen kernels     default
  2  Void Linux snapshots   2 sub-entries    limen snapshots
  3  Windows                efi
  4  Windows Boot Manager   efi_boot_entry
```

## Kernel file layouts

limen reads the kernels from the ESP root. Each kernel is one of:

- `vmlinuz-<version>` with an optional `initramfs-<version>.img`, as on Void Linux, where `<version>` is the kernel's module directory in `/usr/lib/modules`
- `vmlinuz-<pkgbase>` with `initramfs-<pkgbase>.img`, as on Arch Linux, where `<pkgbase>` is named by `/usr/lib/modules/<version>/pkgbase`

A kernel gets an entry only while `/usr/lib/modules/<version>/modules.builtin` exists, so files left behind by a removed kernel are skipped.

## /etc/limen.conf

The file is optional, and a missing file means the defaults. Every key is optional. An unknown key is an error, so typos don't go unnoticed. The example `limen.conf` (`/usr/local/share/limen/limen.conf` from the release archive, `/etc/limen.conf` from the Void and AUR packages) lists every setting below, commented out with its default.

| Config | Default | Description | Docs |
| --- | --- | --- | --- |
| `esp` | `/boot` | The mount point of the EFI system partition. | [Kernel file layouts](#kernel-file-layouts) |
| `limine_conf` | empty | The path of limine.conf relative to `esp`. Empty means limen searches `EFI/limine/`, `EFI/BOOT/`, `limine/` and the root of the ESP, in that order. `limen kernel-hook` exits quietly on a system without an ESP or limine.conf, unless this names one. | [limine.conf](#limineconf) |
| `title` | empty | The title of the menu entries. Empty means `PRETTY_NAME` from `/etc/os-release`. | |
| `cmdline_macro` | `CMDLINE` | The name of the macro that holds the kernel command line in limine.conf. | [By hand](#by-hand) |
| `update_efi` | `yes` | Whether `sync` updates the Limine EFI binaries on the ESP from `efi_dir`. `no` leaves them alone. | |
| `efi_dir` | `/usr/share/limine` | The directory the Limine EFI binaries come from, for example a custom Limine build's `bin` directory. | |
| `secure_boot` | `no` | Keeps enrolled and signed Limine binaries enrolled and signed with sbctl, and boots the installed kernels from hashed copies in limen's store. | [Secure Boot](secure-boot.md) |
| `log` | `file` | Where limen writes its log line, `file` for `/var/log/limen.log` or `syslog` for `/dev/log`. | [Troubleshooting](troubleshooting.md) |
| `snapshots` | `auto` | `auto` or `off`. `off` leaves the snapshots block empty. | [Snapshots](snapshots.md#turning-entries-off) |
| `snapshots_dir` | `/.snapshots` | The directory that holds the snapper snapshots. | [Snapshots](snapshots.md#what-an-entry-needs) |
| `snapper_subvolume` | `/` | The snapper plugin acts only on this config's subvolume. | [Snapshots](snapshots.md#what-an-entry-needs) |
| `skip_types` | empty | The snapper types that are not captured, any of `single`, `pre`, `post`. | [Snapshots](snapshots.md#which-snapshots-keep-an-entry) |
| `max_entries` | `10` | The maximum number of snapshot entries. `0` means no limit. | [Snapshots](snapshots.md#which-snapshots-keep-an-entry) |
| `reserve` | `auto` | The free space on the ESP that limen leaves alone, `auto` or a number of MiB. `auto` is 2 x (largest `vmlinuz-*` + largest `initramfs-*.img`) in the ESP root. | [Snapshots](snapshots.md#which-snapshots-keep-an-entry) |
| `snapshot_cmdline_append` | empty | Extra kernel parameters for snapshot entries, after the overlay ones. They may not set `rootflags`, which limen sets itself. | [Snapshots](snapshots.md#how-entries-are-made) |
