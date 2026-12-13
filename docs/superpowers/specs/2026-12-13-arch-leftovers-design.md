# Arch leftovers: limine upgrades, verify's kernel count, init's macro check

Three small fixes left over from limen on Arch, done as one batch before Debian. Approved by the user on
2026-12-13.

## Intent

Each fix removes a wrong result a user can meet today. None adds a setting or a new read.

## The fixes

**1. limine upgrades on Arch.** `sync` copies each `BOOT*.EFI` from `efi_dir` (default `/usr/share/limine`) next to
limine.conf (SPEC §6.4). `dist/arch/hooks/95-limen.hook` triggers only on `usr/lib/modules/*/vmlinuz`, so after
pacman upgrades limine, the ESP keeps the old `BOOTX64.EFI` until the next kernel change or a manual `sync`. The hook
gets a second target, `Target = usr/share/limine/BOOT*.EFI`. pacman runs a hook once per transaction, so a kernel
and limine upgrading together still run limen once. The description becomes `Updating limen's boot entries...`.
Void's xbps has no path-triggered hooks, so on Void the EFI binary stays as today, updated at the next `sync`.

**2. `verify` counts a fallback initramfs as a kernel.** `verify` recognizes kernel files by name through
`layout.kernelFileName`, which parses `initramfs-linux-fallback.img` as the initramfs of a kernel `linux-fallback`.
On Arch with a fallback preset, "checked … N kernels" counts one kernel too many per package, and the fallback image
gets the empty-file check. SPEC §7 says fallback images are not kernels. `layout.kernelFileName` stops recognizing
`initramfs-<x>-fallback.img`, on both layouts. No kernel version ends in `-fallback`, so the versioned layout loses
nothing.

**3. `init` and a macro inside a limen block.** `limine_conf.countMacroLines` counts every `${<macro>}=` line, also
those inside the kernels or snapshots block, which `parse` ignores. So `init` can decide the macro exists, skip adding
it, and leave a limine.conf that fails with the missing-macro problem. The same count decides whether the hint after a
missing kernels block includes the macro line. The count skips lines inside limen's blocks, matching `parse`. The
workaround for this bug in init's fuzz test goes.

## Approaches

- For fix 2, the user agreed to the name rule. The other way, having `verify` detect the layout and ask it which
  names are kernel files, would bring back the reads that plain `verify` avoids (it reads the layout only when a
  store file needs a live source).
- Fixes 1 and 3 have one sensible way each.

## Out of scope

- Pinning `default_entry` to one kernel package, which needs its own design.
- Entries for the fallback image (SPEC §15 keeps that idea).

## Release notes

Arch support is not released yet (its notes are under `.changes/unreleased/`), so fixes 1 and 2 get no note of their
own: fix 1 extends the unreleased Arch note that names `95-limen.hook`, and fix 2 only shows on Arch. Fix 3 reaches
released versions and gets a `Fixed` note.

## Testing fix 1

The Arch image installs its base packages through the bootstrap's pacman, whose cache is the bootstrap's, so the
guest cannot reinstall limine offline. The build copies limine's package into the guest's cache, as it does for the
older linux, and the image's revision goes up. The user rebuilds the image (it needs root).
