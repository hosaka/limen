# Limen

[![AI:W WRITE](https://img.shields.io/badge/AI-WRITE-grey?style=flat&logoSize=auto&labelColor=13171f)](https://0rwx.com)

Limen keeps the [Limine](https://github.com/Limine-Bootloader/Limine) boot menu of a Linux system in sync with its kernels and makes btrfs snapshots taken by [snapper](https://github.com/openSUSE/snapper) bootable. It is a single, dependency-free Zig binary that replaces [limine-entry-tool](https://gitlab.com/Zesko/limine-entry-tool) and [limine-snapper-sync](https://gitlab.com/Zesko/limine-snapper-sync).

Snapshot support is planned; the current version manages kernel entries only.

## What it does

`limen sync` rebuilds the kernels block of `limine.conf` from the installed kernels and refreshes the Limine EFI binary next to it. The newest kernel becomes the top-level menu entry and older kernels go into an "older kernels" directory, newest first. Everything outside the block is left untouched, and limine.conf is only rewritten when its content changes. limen reads the current state each time, so it never needs to be told what changed.

## Requirements

- A UEFI system that boots Limine, with the EFI system partition (ESP) mounted at `/boot`. Set `esp` in `/etc/limen.conf` for another mount point.
- The kernels on the ESP as `vmlinuz-<version>`, each with an optional `initramfs-<version>.img`, where `<version>` is the kernel's module directory in `/usr/lib/modules`. A kernel gets an entry only while `/usr/lib/modules/<version>/modules.builtin` exists, so files left behind by a removed kernel are skipped.
- limine.conf on the ESP. limen looks for it in `EFI/limine/`, `EFI/BOOT/`, `limine/` and the root of the ESP, in that order; set `limine_conf` to name it.
- Zig 0.17.1 to build.

## Building and installing

```sh
zig build -Doptimize=ReleaseSafe
sudo install -m 755 zig-out/bin/limen /usr/local/bin/limen
```

## Install from a release

Each release on the releases page has an archive, `limen-<version>-x86_64-linux.tar.gz`, with a static binary. Unpack it into `/usr/local` (`sudo tar -xzf limen-<version>-x86_64-linux.tar.gz -C /usr/local --strip-components=1`) to get `/usr/local/bin/limen`, then copy the files under `/usr/local/share/limen/` as described in [Files in dist/](#files-in-dist).

## Files in dist/

The build does not install anything outside the binary. Deploy these files yourself:

| In the repository                                 | On the system                                  |
| ------------------------------------------------- | ---------------------------------------------- |
| `dist/void/kernel.d/post-install/60-limen`        | `/etc/kernel.d/post-install/60-limen`          |
| `dist/void/kernel.d/post-remove/60-limen`         | `/etc/kernel.d/post-remove/60-limen`           |
| `dist/snapper/plugins/50-limen`                   | `/usr/lib/snapper/plugins/50-limen`            |
| `dist/dracut/limen.conf`                          | `/etc/dracut.conf.d/limen.conf`                |
| `dist/limen.conf`                                 | `/etc/limen.conf`                              |

`dist/void/` holds the kernel hook for Void Linux's xbps. It is a thin shim that runs `limen kernel-hook` from `/usr/local/bin`, or from `/usr/bin` when there is none there, and does nothing while limen is not installed. The `post-remove` entry is a symlink to the `post-install` script, so keep it a symlink when copying. On Void, kernel packages are preserved, so `xbps-remove` leaves a kernel's files in place and limen keeps its entry, without the deleted initramfs, until `vkpurge rm <version>` removes them. `dist/snapper/plugins/50-limen` is a snapper plugin, a shim of the same kind that runs `limen snapper-plugin`: it gives a new snapshot its entry and removes the entry of a deleted one. `dist/dracut/limen.conf` adds dracut's `overlayfs` module to the initramfs, which snapshot entries need. `dist/limen.conf` lists every setting, commented out with its default; limen runs without the file.

On other distributions, have the package manager run `limen kernel-hook` after a kernel or its initramfs is installed or removed. It does what `sync` does, but exits quietly when there is no ESP or no limine.conf (unless `limine_conf` names one), so a system that boots another way is left alone.

## Commands

```
limen [options] <command>
```

| Command                    | Purpose                                                              |
| -------------------------- | -------------------------------------------------------------------- |
| `sync`                     | Rebuild limine.conf: update the EFI binary and render the kernels and snapshots blocks. |
| `list`                     | Show the ESP, limine.conf, the kernels, the snapshots and the store. |
| `init`                     | Add the kernels block and the command line macro to limine.conf.     |
| `kernel-hook [<argument>...]` | Entry point for kernel hook scripts; not meant to be typed.       |

| Option                | Purpose                                                                 |
| --------------------- | ----------------------------------------------------------------------- |
| `-n`, `--dry-run`     | Print the planned file actions and the new limine.conf; change nothing. |
| `-c`, `--config FILE` | Config file (default `/etc/limen.conf`; a missing default file means defaults). |
| `-r`, `--root DIR`    | Operate on the system mounted at DIR (default `/`).                     |
| `--cmdline VALUE`     | The value of the command line macro; only for `init`.                   |
| `-v`, `--verbose`     | Explain decisions.                                                      |
| `-h`, `--help`        | Show the help.                                                          |
| `-V`, `--version`     | Show the version.                                                       |

Every mutating run is appended to `/var/log/limen.log`.

Whenever limine.conf changes, limen first writes the previous version next to it as `limine.conf.old`. To undo a change, copy it back, for example `sudo cp /boot/EFI/limine/limine.conf.old /boot/EFI/limine/limine.conf` (use the directory your limine.conf lives in).

## Setting up limine.conf

limen owns one block of limine.conf and copies the rest through byte for byte. To add the block to an existing limine.conf, run

```sh
sudo limen init
```

`init` adds two things right before the first menu entry, or at the end of the file when there is none. Comment lines directly above the first entry stay with it, so the new lines go above them. When only the macro is missing, it goes directly above `# BEGIN limen kernels`:

- the command line macro, `${CMDLINE}=...`, set to the running kernel's command line (without the `BOOT_IMAGE=` and `initrd=` parameters other bootloaders add), or to the value given with `--cmdline`;
- the two marker lines, `# BEGIN limen kernels` and `# END limen kernels`, which delimit the block limen owns.

It adds only what is missing, keeps the previous file as `limine.conf.old`, and does nothing when the file is already set up. Under `--root`, the running kernel's command line is not the target's, so pass `--cmdline`. Then run `limen sync --dry-run` to see the entries, and `sudo limen sync` to write them.

Existing entries stay as they are. limen's entry comes first in the menu, so Limine boots it by default once the block is filled, unless limine.conf sets `default_entry` or `remember_last_entry`; `init` warns about both. Delete the old entries for this system once limen's boot.

To do it by hand instead, limine.conf needs:

- the line `# BEGIN limen kernels` and the line `# END limen kernels`, each exactly once, which delimit the block limen owns;
- the line that defines the command line macro, `${CMDLINE}=...`, exactly once and with a value. The macro name can be changed with `cmdline_macro` in `/etc/limen.conf`.

For example:

```
timeout: 3

${CMDLINE}=root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rw loglevel=4

# BEGIN limen kernels
# END limen kernels

/Windows
    protocol: efi
    path: uuid(d0727da1-f3df-460e-9088-1b7c5703aa49):/EFI/Microsoft/Boot/bootmgfw.efi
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
/Void Linux (older kernels)
//6.12.121_1
    protocol: linux
    path: boot():/vmlinuz-6.12.121_1
    module_path: boot():/initramfs-6.12.121_1.img
    cmdline: ${CMDLINE}
# END limen kernels
```

The entries are titled with `PRETTY_NAME` from `/etc/os-release`; set `title` in `/etc/limen.conf` to change
it.

## Development

`zig build test` runs the unit and golden tests, and `just test` adds the self-test of the shell harness. The acceptance tests boot a virtual machine under QEMU and run limen in it; they are described in `test/vm/README.md`.

The linters are pinned in `mise.toml`. Run `just init` once to install them and the git hook, which runs every check on commit; `just lint` runs the same checks on the whole tree. Zig is not managed by mise: use the one on your `PATH` or set `ZIG`.

# AI Use

> | How | Why |
> | :--- | :--- |
> | ![AI:W](https://github.com/jdonszelmann/0rwx.com/blob/main/static/50x50/AI-W-50x50.png?raw=true) | [AI:W](http://0rwx.com) **Limen is written with LLM assistance using [superpowers](https://github.com/obra/superpowers). I read/modify the code when necessary and steer the agent.** |

# Mirrors
This repository is hosted on <img src="https://codeberg.org/delightful-commons/delightful-humane-design/raw/branch/main/logo/forgejo.svg" width="16"/>[Forgejo](https://code.hosaka.cc/hosaka/limen) which mirrors to the following git forges:
- [<img src="https://codeberg.org/delightful-commons/delightful-humane-design/raw/branch/main/logo/github.svg" width="16"/>](https://github.com/hosaka/limen) - https://github.com/hosaka/limen

