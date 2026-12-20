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
    <a href="LICENSE"><img alt="license: GPL-3.0-or-later" src="https://img.shields.io/badge/license-GPL--3.0--or--later-84cc16?style=flat"></a>
    <a href="https://ziglang.org"><img alt="zig 0.17" src="https://img.shields.io/badge/Zig-0.17-F7A41D?style=flat&logo=zig&logoColor=white"></a>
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

## Features

- **Kernel entries** that follow the installed kernels, the newest at the top of the menu and the others in a folder. limen only touches its own marker blocks in limine.conf.
- **Bootable snapper snapshots**, read-only with a RAM overlay, each booting its own kernel and initramfs from a deduplicated store on the ESP that Limine checks by hash.
- **Rollback** to a snapshot in one command, and back again with `--undo`.
- **Secure Boot**: limen enrolls every new limine.conf in Limine's binary and signs the binary again with sbctl.
- **Dual boot**: `limen scan` prints entries for the other systems in the firmware's boot menu.
- **`--dry-run`** for every change, in a single static binary with no runtime.
- **Tested**: every feature has scenarios in Void and Arch VMs that boot through Limine, and limen's readers are fuzzed.

## Requirements

- An x86_64 UEFI system that boots Limine.
- The EFI system partition (ESP) mounted at `/boot`, holding the kernels and limine.conf. Set `esp` in `/etc/limen.conf` for another mount point. The kernels must be in one of the [kernel file layouts](docs/configuration.md#kernel-file-layouts) limen knows, which Void and Arch use.
- For snapshot entries, `/` on btrfs, snapper, and an initramfs from dracut or mkinitcpio. Without them limen manages the kernel entries only.

## Install

Each [release](https://code.hosaka.cc/hosaka/limen/releases/latest) has an archive, `limen-<version>-x86_64-linux.tar.gz`, with a static binary that runs on any x86_64 Linux. Unpack it into `/usr/local`:

```sh
sudo tar -xzf limen-<version>-x86_64-linux.tar.gz -C /usr/local --strip-components=1
```

That gives `/usr/local/bin/limen`, the docs in `/usr/local/share/doc/limen/`, and in `/usr/local/share/limen/` the hooks, the snapper plugin and the initramfs files that the setup steps below copy into place.

To build from source instead, with Zig 0.17.1:

```sh
zig build -Doptimize=ReleaseSafe
sudo install -m 755 zig-out/bin/limen /usr/local/bin/limen
```

The build installs only the binary. The files the setup steps copy are in the repository's `dist/`, under the same paths as in `/usr/local/share/limen/`.

On Void Linux, limen is also a package, see [Void Linux](#void-linux). On Arch Linux and CachyOS it is in the AUR, see [Arch Linux](#arch-linux).

## Setup

Snapshot entries are optional, and so are the steps for them. `limen init` adds the snapshots block to limine.conf only when `/.snapshots` exists, so set up snapper before it if you want them. [btrfs and snapper](docs/btrfs-and-snapper.md) suggests a setup that suits limen.

### Void Linux

1. Install limen. The simplest way is the package from the hosaka.cc repository:

   ```sh
   echo "repository=https://hosaka.cc/void/current" | sudo tee /etc/xbps.d/42-hosaka.conf
   sudo xbps-install -S limen
   ```

   xbps asks to import the repository's key, whose fingerprint is `d4:fe:01:8b:18:0e:5c:ea:25:00:50:a5:b5:77:78:2c`. The package installs the kernel hooks, the snapper plugin, the dracut snippet and `/etc/limen.conf`.

   Or unpack the [release archive](#install) and install the kernel hooks, with `post-remove` as a symlink to `post-install`:

   ```sh
   sudo install -D -m 755 /usr/local/share/limen/void/kernel.d/post-install/60-limen /etc/kernel.d/post-install/60-limen
   sudo mkdir -p /etc/kernel.d/post-remove
   sudo ln -s ../post-install/60-limen /etc/kernel.d/post-remove/60-limen
   ```

   For snapshot entries, copy the dracut snippet and the snapper plugin too:

   ```sh
   sudo install -D -m 644 /usr/local/share/limen/dracut/limen.conf /etc/dracut.conf.d/limen.conf
   sudo install -D -m 755 /usr/local/share/limen/snapper/plugins/50-limen /usr/lib/snapper/plugins/50-limen
   ```

2. Add limen's blocks to limine.conf, look at the entries, then write them:

   ```sh
   sudo limen init
   limen sync --dry-run
   sudo limen sync
   ```

3. For snapshot entries, rebuild the initramfs so that it has dracut's overlay. Name your kernel package, for example `linux6.18`:

   ```sh
   sudo xbps-reconfigure -f linux6.18
   ```

4. For snapshot entries, check that `limen init` added the snapshots block, which it does only when `/.snapshots` existed. Otherwise add it by hand, as [Snapshots](docs/snapshots.md#what-an-entry-needs) shows.

### Arch Linux

1. Install limen from the AUR with an AUR helper, for example `paru -S limen`. For snapshot entries, also install `limen-mkinitcpio`, or `limen-dracut` if dracut builds the initramfs.

   `limen` installs the binary, the two pacman hooks, the snapper plugin and `/etc/limen.conf`. `limen-mkinitcpio` adds limen's overlay hook to mkinitcpio, and `limen-dracut` adds dracut's `overlayfs` module. Either one rebuilds the initramfs as it installs. The overlay needs mkinitcpio's `systemd` hook in `HOOKS`, see [Snapshots](docs/snapshots.md#what-an-entry-needs).

   Or unpack the [release archive](#install) and copy the two pacman hooks:

   ```sh
   sudo install -D -m 644 /usr/local/share/limen/arch/hooks/00-limen-guard.hook /etc/pacman.d/hooks/00-limen-guard.hook
   sudo install -D -m 644 /usr/local/share/limen/arch/hooks/95-limen.hook /etc/pacman.d/hooks/95-limen.hook
   ```

   For snapshot entries, copy the snapper plugin and limen's overlay hook for mkinitcpio, then rebuild the initramfs. The overlay needs mkinitcpio's `systemd` hook in `HOOKS`, see [Snapshots](docs/snapshots.md#what-an-entry-needs):

   ```sh
   sudo install -D -m 644 /usr/local/share/limen/arch/initcpio/install/limen-overlay /etc/initcpio/install/limen-overlay
   sudo install -D -m 644 /usr/local/share/limen/arch/mkinitcpio.conf.d/limen.conf /etc/mkinitcpio.conf.d/limen.conf
   sudo mkinitcpio -P
   sudo install -D -m 755 /usr/local/share/limen/snapper/plugins/50-limen /usr/lib/snapper/plugins/50-limen
   ```

   With dracut, copy `/usr/local/share/limen/dracut/limen.conf` to `/etc/dracut.conf.d/` instead of the two mkinitcpio files, and rebuild the initramfs.

2. Mount the ESP at `/boot`. Limine reads only FAT, so the kernels must be on it. A kernel installed before the ESP was at `/boot` needs installing again (`sudo pacman -S linux`), so that its hook writes `vmlinuz-linux` and `initramfs-linux.img` to the ESP.
3. Add limen's blocks to limine.conf, look at the entries, then write them:

   ```sh
   sudo limen init
   limen sync --dry-run
   sudo limen sync
   ```

4. For snapshot entries, check that `limen init` added the snapshots block, which it does only when `/.snapshots` existed. Otherwise add it by hand, as [Snapshots](docs/snapshots.md#what-an-entry-needs) shows.
5. Before the first rollback, replace the two subvolumes systemd makes in `/var/lib` with plain directories, as [Replacing systemd's nested subvolumes](docs/rollback.md#replacing-systemds-nested-subvolumes) shows.

Microcode comes from the initramfs (mkinitcpio's `microcode` hook, dracut's default), so limen adds no microcode lines.

limine-entry-tool and limine-snapper-sync are not compatible with limen and must not be used together, and the `limen` package conflicts with them.

### CachyOS

CachyOS is set up like Arch, with a few differences. Its installer sets up Limine with limine-mkinitcpio-hook, which includes limine-entry-tool, and with limine-snapper-sync. These are not compatible with limen and must not be used together. Before Arch's steps, disable limine-snapper-sync's service, delete the installer's mkinitcpio drop-in for their initramfs hook, and remove both packages:

```sh
sudo systemctl disable --now limine-snapper-sync.service
sudo rm /etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf
sudo pacman -R limine-snapper-sync limine-mkinitcpio-hook
```

The `limen` package conflicts with both, so pacman does not install it next to them.

Removing limine-mkinitcpio-hook unmasks mkinitcpio's own pacman hook, and installing both kernels again makes that hook write them to the ESP root:

```sh
sudo pacman -S linux-cachyos linux-cachyos-lts
```

In Arch's step 1, install `limen-mkinitcpio` along with `limen`, since CachyOS builds its initramfs with mkinitcpio.

Then move snapper's `/.snapshots`, which CachyOS nests in `@`, into a top-level `@snapshots`, as [Moving a nested /.snapshots](docs/rollback.md#moving-a-nested-snapshots) shows.

A Secure Boot setup from limine-entry-tool needs `secure_boot = yes` in `/etc/limen.conf` before Arch's step 3, see [Secure Boot](docs/secure-boot.md), and a `sudo limen sync` after the `sed` below, which enrolls the edited limine.conf.

The ESP is already at `/boot`, as Arch's step 2 needs. After Arch's step 3, delete the installer's `default_entry: 2` and `remember_last_entry: yes`, which `limen init` warns about, so that Limine boots limen's entry, the first in the menu:

```sh
sudo sed -i -e '/^default_entry:/d' -e '/^remember_last_entry:/d' /boot/limine.conf
```

### Other distributions

Have the package manager run `limen kernel-hook` after a kernel or its initramfs is installed or removed, and after limine is upgraded so the ESP gets the new EFI binaries. It does what `sync` does, but exits quietly on a system without an ESP or limine.conf. The kernels must be in one of the [kernel file layouts](docs/configuration.md#kernel-file-layouts), and the Void and Arch hooks in `/usr/local/share/limen/` show how to call it.

## Usage

Once set up, limen runs by itself: the kernel hook updates the menu whenever a kernel changes, and the snapper plugin whenever a snapshot does. The commands show the state or make a change on request.

| Command               | Purpose                                                                       |
| --------------------- | ----------------------------------------------------------------------------- |
| `sync`                | Update the Limine EFI binaries and rebuild limen's blocks in limine.conf.     |
| `list`                | Show the ESP, limine.conf, the kernels, the snapshots and the store.          |
| `init`                | Add limen's blocks and the command line macro to limine.conf.                 |
| `capture <N>...`      | Give snapper snapshot N an entry.                                             |
| `eliminate <N>...`    | Remove the entry of snapshot N. The snapshot itself is kept.                  |
| `restore-kernels <N>` | Put snapshot N's kernel back on the ESP, for a rollback done by hand.         |
| `verify`              | Check the files on the ESP that the entries boot.                             |
| `rollback [<N>]`      | Make snapshot N the system again.                                             |
| `scan`                | Print Limine entries for the other systems in the firmware's boot menu.       |

`limen list --all` shows the whole picture: the ESP and limen's store, the installed kernels, the snapshots and the kernel each entry boots, as well as every entry of Limine's menu, numbered the way Limine counts them:

```
$ limen list --all
booted   normal (kernel 6.18.68_1)
esp      /boot: 862 MiB free of 1022 MiB, reserve 79 MiB, store 78 MiB in 4 files
config   /boot/EFI/limine/limine.conf

kernels
  6.18.68_1    default
  6.12.121_1

snapshots
  41  2026-12-14 21:02  pre     xbps-install -Su       kernel 6.18.68_1
  38  2026-12-08 11:37  single  before nvidia update   kernel 6.12.121_1

menu
  1  Void Linux                   linux            limen kernels     default
  2  Void Linux (other kernels)   1 sub-entry      limen kernels
  3  Void Linux snapshots         2 sub-entries    limen snapshots
  4  Windows                      efi_boot_entry
```

`-n` or `--dry-run` shows any change without making it, and `limen --help` lists the other options.

### Snapshots

With the snapper plugin in place, every snapshot snapper creates gets an entry, and every snapshot it deletes loses one. The entries sit in a folder of their own in Limine's menu, newest first, and boot the snapshot read-only with its changes kept in RAM. `sudo limen capture <N>` and `sudo limen eliminate <N>` add or remove an entry by hand, and `sudo limen list` shows which snapshots have an entry and the kernel each one boots.

[Snapshots](docs/snapshots.md) covers what an entry needs, how many entries limen keeps, a sample of `limen list`, and checking the store with `limen verify`.

### Rolling back

When an update breaks the system but a snapshot entry from before it boots and works, make that snapshot the system again:

```sh
sudo limen rollback 12
```

limen swaps the root subvolume for a writable copy of snapshot 12, keeps the old root next to it (`@.old` for a root of `@`) and puts the snapshot's kernel back on the ESP. Reboot into the entry it names. Once the system works, `sudo limen rollback --finish` deletes the old root, and if it does not, `sudo limen rollback --undo` puts the old root back. A rollback needs the snapshots in a subvolume outside the root, see [Rolling back](docs/rollback.md).

### Dual boot

`limen scan` prints a Limine entry for each other system in the firmware's boot menu, such as Windows. It needs no root and writes nothing. Paste the entries you want into limine.conf, outside limen's blocks. [Dual boot](docs/dual-boot.md) has the details, BitLocker included.

### Secure Boot

With Secure Boot, Limine checks limine.conf against a hash enrolled in its signed binary, so every change to limine.conf needs a new enrollment and a new signature. With `secure_boot = yes` in `/etc/limen.conf`, limen does both with [sbctl](https://github.com/Foxboron/sbctl) at every change, and boots the kernels from hashed copies in its store. [Secure Boot](docs/secure-boot.md) shows the setup, from your own keys to the first signed Limine.

## Documentation

- [Configuration](docs/configuration.md): limine.conf, the kernel file layouts and every setting of `/etc/limen.conf`.
- [Snapshots](docs/snapshots.md): snapshot entries, the store and which snapshots keep an entry.
- [Rolling back](docs/rollback.md): `limen rollback` and what the system needs for it.
- [btrfs and snapper](docs/btrfs-and-snapper.md): a btrfs layout and a snapper setup that suit limen.
- [Secure Boot](docs/secure-boot.md): keeping the entries bootable with Secure Boot and sbctl.
- [Dual boot](docs/dual-boot.md): entries for other systems with `limen scan`.
- [Troubleshooting](docs/troubleshooting.md): undoing a change, the log, and what to do when something fails.
- [Development](docs/development.md): the tests, the fuzzer and the linters.
- [SPEC](docs/SPEC.md): the full reference, how limen works and why.

## Prior Art

limen builds on [limine-entry-tool](https://gitlab.com/Zesko/limine-entry-tool) and [limine-snapper-sync](https://gitlab.com/Zesko/limine-snapper-sync) tools by [Zesko](https://gitlab.com/Zesko), which brought kernel entries and bootable snapper snapshots to Limine. CachyOS ships them as its Limine integration. While limen stands on it's own, much of what it does was learned from them. Thank you!

- From limine-entry-tool: the kernel entries, BLAKE2 hashes on paths, the backup of limine.conf before a write, copying the EFI binary from the limine package, the scan of the firmware's boot entries, and enrolling limine.conf with signing by sbctl.
- From limine-snapper-sync: the snapshot entries, the deduplicated store of kernels and initramfs images on the ESP, the space limit, the actions of the snapper plugin, booting snapshots with an overlay, restoring kernels, and rolling back by replacing the root subvolume.

## AI Use

> | How | Why |
> | :--- | :--- |
> | ![AI:W](https://github.com/jdonszelmann/0rwx.com/blob/main/static/50x50/AI-W-50x50.png?raw=true) | [AI:W](http://0rwx.com) **Limen is written with LLM assistance using [superpowers](https://github.com/obra/superpowers). I read/modify the code when necessary and steer the agent.** |

## Mirrors
This repository is hosted on <img src="https://codeberg.org/delightful-commons/delightful-humane-design/raw/branch/main/logo/forgejo.svg" width="16"/>[Forgejo](https://code.hosaka.cc/hosaka/limen) which mirrors to the following git forges:
- [<img src="https://codeberg.org/delightful-commons/delightful-humane-design/raw/branch/main/logo/github.svg" width="16"/>](https://github.com/hosaka/limen) - https://github.com/hosaka/limen

