# Limen

limen keeps the [Limine](https://github.com/Limine-Bootloader/Limine) boot menu of a Linux system in sync with
its kernels and makes btrfs snapshots taken by [snapper](https://github.com/openSUSE/snapper) bootable.
It is a single, dependency-free Zig binary that replaces two Java tools and the logic of a shell kernel hook.

Snapshot support is planned; the current version manages kernel entries only.

## What it does

`limen sync` rebuilds the kernels block of `limine.conf` from the installed kernels and refreshes the Limine
EFI binary next to it. The newest kernel becomes the top-level menu entry and older kernels go into an
"older kernels" directory, newest first. Everything outside the block is left untouched, and limine.conf is
only rewritten when its content changes. limen reads the current state each time, so it never needs to be
told what changed.

## Building and installing

```sh
zig build -Doptimize=ReleaseSafe
doas install -m 755 zig-out/bin/limen /usr/local/bin/limen
```

Build as a regular user and install only the result, so the build cache is not owned by root.

## Files in dist/

The build does not install anything outside the binary. Deploy these files yourself:

| In the repository                                 | On the system                                  |
| ------------------------------------------------- | ---------------------------------------------- |
| `dist/void/kernel.d/post-install/60-limen`        | `/etc/kernel.d/post-install/60-limen`          |
| `dist/void/kernel.d/post-remove/60-limen`         | `/etc/kernel.d/post-remove/60-limen`           |
| `dist/limen.conf`                                 | `/etc/limen.conf`                              |

`dist/void/` holds the kernel hook for Void Linux's xbps. It is a thin shim that runs
`limen kernel-hook`, and does nothing while limen is not installed. The `post-remove` entry is a symlink to
the `post-install` script, so keep it a symlink when copying. `dist/limen.conf` lists every setting,
commented out with its default; limen runs without the file.

## Commands

```
limen [options] <command>
```

| Command                    | Purpose                                                              |
| -------------------------- | -------------------------------------------------------------------- |
| `sync`                     | Rebuild limine.conf: update the EFI binary and render the kernels block. |
| `list`                     | Show the ESP, limine.conf and the installed kernels.                 |
| `kernel-hook [<argument>...]` | Entry point for the kernel hook script; not meant to be typed.    |

| Option                | Purpose                                                                 |
| --------------------- | ----------------------------------------------------------------------- |
| `-n`, `--dry-run`     | Print the planned file actions and the new limine.conf; change nothing. |
| `-c`, `--config FILE` | Config file (default `/etc/limen.conf`; a missing default file means defaults). |
| `-r`, `--root DIR`    | Operate on the system mounted at DIR (default `/`).                     |
| `-v`, `--verbose`     | Explain decisions.                                                      |
| `-h`, `--help`        | Show the help.                                                          |
| `-V`, `--version`     | Show the version.                                                       |

Every mutating run is appended to `/var/log/limen.log`.

Whenever limine.conf changes, limen first writes the previous version next to it as `limine.conf.old`. To
undo a change, copy it back, for example `doas cp /boot/EFI/limine/limine.conf.old /boot/EFI/limine/limine.conf`
(use the directory your limine.conf lives in).

## limine.conf requirements

limen looks at two things in limine.conf and copies the rest through byte for byte:

- the line `# BEGIN limen kernels` and the line `# END limen kernels`, each exactly once, which delimit the
  block limen owns;
- the line that defines the command line macro, `${CMDLINE}=...`, exactly once. The macro name can be changed
  with `cmdline_macro` in `/etc/limen.conf`.

## Migrating from the 60-limine hook

1. Install the binary as described above.
2. In limine.conf, rename `# BEGIN 60-limine` and `# END 60-limine` to `# BEGIN limen kernels` and
   `# END limen kernels`. Rename the macro `VOID_CMDLINE` to `CMDLINE` in the same edit, every occurrence:
   the definition line and every entry that uses it. Renaming only the definition leaves entries that expand
   an undefined macro to nothing, so they boot without `root=`. Alternatively, keep the old name and set
   `cmdline_macro = VOID_CMDLINE` in `/etc/limen.conf`. limen does not migrate markers or the macro itself;
   when it finds the old markers and none of its own, its error message names the lines to change.
3. Run `limen sync --dry-run` and compare the result with the current kernels block. Do this before the
   first real run.
4. Remove both old `60-limine` files (`/etc/kernel.d/post-install/60-limine` and
   `/etc/kernel.d/post-remove/60-limine`) and install `60-limen` in their place (see the table above).
5. Run `doas xbps-reconfigure -f linux6.18` (use your kernel package) and check that the hook ran and
   limine.conf is right.

License: GPL-3.0-or-later, see LICENSE.
