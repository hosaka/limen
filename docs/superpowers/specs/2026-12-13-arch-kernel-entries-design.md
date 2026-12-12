# limen on Arch, part one: kernel entries

## Why

limen runs on Void today. The user wants it to run on Arch, so that people who use Limine on Arch can adopt it.
They may be starting with Limine and finding limen at the same time, or already use Limine on its own or with
limine-entry-tool. This was first planned as "mkinitcpio on Void", as groundwork for Arch. The user does not use
mkinitcpio on Void, and Void ships dracut, so the work is framed as "limen on Arch" instead, in two parts:

1. **Kernel entries on Arch** (this document): the kernel layout, the pacman hook, the Arch test image.
2. **Snapshot entries on Arch** (a later design): the mkinitcpio overlay hook, and rollback and
   `restore-kernels` with Arch's file names.

Each part boots something testable on its own.

## Who

- A plain Arch install, which uses mkinitcpio with its systemd-based initramfs by default (since mkinitcpio 40).
- An Arch install that uses dracut, whether a derivative ships it or the user chose it.
- Every user starts with `limen init`. limen trusts them to know how Limine is set up.

## Goals

- `limen init`, `sync`, `list` and the kernel hook work on Arch with mkinitcpio and with dracut.
- The kernels block shows one entry per installed kernel package.
- An Arch VM image and scenarios prove that the entries boot, for both initramfs generators.
- The README tells an Arch user how to install and set up limen.

## Non-goals

- Snapshot entries with mkinitcpio, and rollback and `restore-kernels` on Arch (part two).
- An AUR package. The release archive is the way to install for now. Later the user wants to submit an AUR
  package built from source, not a `-bin` one. Arch packages Zig 0.17, so the source build is possible.
- Unified kernel images, systemd's `kernel-install` layout (`/boot/<machine-id>/<version>/`), and the
  `-fallback` initramfs. mkinitcpio 40 stopped building the fallback by default.
- Older Arch installs whose configuration predates today's package defaults. limen starts from Arch and its
  packages as they are now.
- Microcode images (`<esp>/amd-ucode.img`, `<esp>/intel-ucode.img`) as `module_path` lines. Both generators
  bundle microcode into the initramfs by default.
- Kernels on a partition other than the one with limine.conf (an ESP at `/efi` with a separate `/boot`).
- Migration from limine-entry-tool or limine-snapper-sync. limen does no migration from other tools.

## Anti-goals

- A distribution name in the binary. The binary stays distribution-neutral, as for Void.
- Wording that is unkind to the limine-* tools or their developer.

## Constraints

- Zig 0.17.1, std only. The layout variant is pure and gets its data from the readers (SPEC §5.4, §5.5).
- Limine reads only FAT, so the kernels must sit on the ESP. `/boot` is the ESP, as the Arch wiki's Limine page
  sets it up.
- No distribution names under `src/`. The `no-distro-names` check gains `\bArch\b` (case-sensitive, so
  `cpu.arch` and "Architecture" pass) and `pacman`. Three test titles in `src/limine_menu.zig` say `Arch` and
  get another name. (my call)
- Conventional Commits, signed commits, a release note for the user-facing change.

## Approaches

**How limen tells the layouts apart** (the user picked A):

- **A. From the files.** Arch's naming applies when a `pkgbase` file exists under
  `<root>/usr/lib/modules/*/`, otherwise Void's. It reads the root limen works on, so `--root` and snapshots get
  the right answer. Arch derivatives ship the same file. No distribution name enters the binary. Void never
  writes `pkgbase`.
- B. From `/etc/os-release` (`ID=arch`, `ID_LIKE=arch`). Puts distribution names in the binary, and `ID_LIKE`
  needs upkeep as derivatives appear.
- C. A config key. One more setting to get wrong, and limen otherwise runs without `/etc/limen.conf`.

**How the menu shows several kernel packages** (the user picked B, "keeps it consistent"):

- A. One top-level entry per package.
- **B. Void's shape.** The newest kernel is the top entry, the others sit in a directory, one sub-entry per
  package. It matches GRUB's main entry plus "Advanced options", and both layouts share one renderer.

**How to make the Arch image** (the user picked the tarball):

- **The Arch bootstrap tarball**, unpacked on the build host, with pacman run inside a chroot. Needs nothing
  extra on the host or in CI.
- pacstrap through Void's `pacman` package. Adds a host dependency.

**How an Arch user installs limen** (the user picked A):

- **A. The release archive, as today.** Unpack into `/usr/local`, copy the pacman hook by hand.
- B. An AUR package. Later, and built from source.

## Design

### What Arch's packages do

Read from the packages themselves, mkinitcpio 42.2 and dracut 112 (2026-12-13):

- A kernel package installs `usr/lib/modules/<ver>/vmlinuz` and `usr/lib/modules/<ver>/pkgbase`, nothing in
  `/boot`. The generator's pacman hooks put the files on the ESP.
- **mkinitcpio:** `90-mkinitcpio-install.hook` (PostTransaction, on Install and Upgrade of
  `usr/lib/modules/*/vmlinuz` and more) copies the kernel to `/boot/vmlinuz-<pkgbase>` and builds
  `/boot/initramfs-<pkgbase>.img` from `/etc/mkinitcpio.d/<pkgbase>.preset`. The preset template has
  `PRESETS=('default')`, so no fallback. `60-mkinitcpio-remove.hook` (PreTransaction, on Remove of
  `usr/lib/modules/*/vmlinuz`) deletes the kernel's files from `/boot`. The default `HOOKS` include
  `systemd` and `microcode`.
- **dracut:** the official package ships `90-dracut-install.hook` (PostTransaction, on Install and Upgrade of
  `usr/lib/modules/*/vmlinuz` and `usr/lib/modules/*/pkgbase`) and `60-dracut-remove.hook` (PreTransaction, on
  Remove of `usr/lib/modules/*/pkgbase`). They write and delete the same two file names, and build no
  fallback. dracut's `early_microcode` defaults to yes.
- **Switching generators** rebuilds nothing on its own: installing dracut does not rebuild the existing
  kernels' initramfs, and removing mkinitcpio deletes only its presets. The next kernel install or upgrade, or
  a reinstall of the kernel package, rebuilds them with dracut.

### The `pkgbase` kernel layout

A second variant behind the kernel layout seam (`src/layout.zig`), in `src/layout/pkgbase.zig`.

- **Selection.** The seam picks `pkgbase` when at least one `<root>/usr/lib/modules/<ver>/pkgbase` exists,
  else `versioned`. The choice moves from a compile-time constant to a runtime decision made in the seam file
  only. The core still never branches on a variant.
- **Input.** Besides the ESP root listing, the variant needs, for each `<root>/usr/lib/modules/<ver>/` that has
  `modules.builtin`, the content of its `pkgbase` file (the first line, trimmed). The readers gather it, the
  variant stays pure.
- **Discovery.** A kernel is an ESP file `vmlinuz-<pkgbase>` for which a modules directory names that
  `pkgbase`. Its version is that directory's name (for example `6.18.3-arch1-1`). When several directories name
  the same pkgbase (a leftover from a hook that keeps old modules), the newest version wins. (my call) Its
  initramfs is `initramfs-<pkgbase>.img`, optional as on Void. A `vmlinuz-<pkgbase>` that no modules directory
  names is skipped with the same warning as Void's vmlinuz without modules.
- **Not kernel files.** `initramfs-<pkgbase>-fallback.img`, the `*-ucode.img` microcode images and anything
  else on the ESP are not limen's. An entry has at most the kernel and its initramfs, as on Void.
- **Order.** Newest version first, with the existing version comparison. With `linux` and `linux-lts` the
  default never changes. With `linux` and `linux-zen` it can flip between upgrades. `default_entry` in
  limine.conf is the user's way to pin one. limen reads `default_entry` and `remember_last_entry` and never
  writes them.

### Rendering

The renderer stays one for both layouts. On both, the kernels other than the default go into
`<title> (other kernels)`, and the sync summary and the log line say `other` (the user asked for the same word
on Void, which says `older` today). Only the sub-entry title differs: the version on Void, the pkgbase on Arch.

Arch example, with `title` from os-release's `PRETTY_NAME`:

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

The top entry's comment names the package, since its title does not. Arch sub-entries carry the version as a
comment, since their title is the package. Void's output changes only in `older` becoming `other`. (my call on
both comments)

### The pacman hook

`dist/arch/hooks/95-limen.hook`, installed by hand to `/etc/pacman.d/hooks/95-limen.hook`.

- Triggers: `Type = Path`, `Operation = Install`, `Upgrade`, `Remove`, `Target = usr/lib/modules/*/vmlinuz`.
- `When = PostTransaction`. The `95-` prefix orders it after mkinitcpio's and dracut's `90-` install hooks.
  Both generators' remove hooks run before the transaction, so limen sees a removed kernel's files gone.
- `Exec` runs `limen kernel-hook` from `/usr/local/bin`, then `/usr/bin`, and exits 0 when neither exists,
  like the Void shim. pacman runs hooks inside the target root, so no `--root` is passed. `kernel-hook`
  already ignores its arguments and has the lenient exit codes.
- A regenerated initramfs needs no sync: live kernel paths carry no hash.

### Snapshot features until part two

On the `pkgbase` layout, `rollback` and `restore-kernels` refuse with a message that this kernel layout does
not support them yet, and change nothing. Restoring would overwrite the package's current `vmlinuz-<pkgbase>`,
which part two has to design (with `--undo`). Capture, snapshot entries and the snapper plugin keep working as
they are. With dracut and `dist/dracut/limen.conf`, snapshot entries boot with the overlay. With mkinitcpio they
boot without it, as a Void snapshot captured before the dracut snippet does. (my call)

### The Arch test image

A recipe `test/vm/arch/` next to `test/vm/void/`, with the same machinery: the recipe hash names the image,
`build.sh` builds it, `fetch.sh arch` and `publish.sh arch` move it, CI fetches or builds it, runs the
scenarios and publishes it.

- **Base.** The bootstrap tarball from `${ARCH_MIRROR_URL}/iso/latest/`, checked against the checksum list
  published next to it. The mirror variable defaults to the official geo mirror, and the user's CI sets its
  own, as with `XBPS_MIRROR_URL`. Package versions are not pinned, as with the Void image. pacman inside the
  chroot checks packages with the populated keyring.
- **System.** `base`, `linux`, `mkinitcpio`, `limine`, `btrfs-progs`, `openssh` and what the harness needs. A
  FAT ESP mounted at `/boot`, a btrfs root in subvolume `@`, `rootflags=subvol=/@`. limine.conf at
  `/boot/EFI/limine/limine.conf` with a hand-written entry, as in the Void image.
- **Local repository** for offline scenarios: `linux-lts`, the official `dracut`, and a second version of
  `linux` for an in-place upgrade. The older `linux` can come from the Arch Linux Archive. How to get two versions is the
  builder's choice, but scenarios must not need the network.
- **Scenarios**, named by behavior, under `test/vm/arch/scenarios/`:
  - `first-use`: `init` then `sync` give the expected limine.conf, and a reboot boots limen's entry.
  - `kernel-install-remove`: installing `linux-lts` adds the `(other kernels)` directory, its sub-entry boots,
    and removing it removes the entry.
  - `kernel-upgrade`: upgrading `linux` in place updates the entry's version, and it boots.
  - `dracut`: replace mkinitcpio with dracut and reinstall `linux`, as a user would. dracut's hook rebuilds
    `initramfs-<pkgbase>.img` under the same name, limen's hook runs, limine.conf is unchanged, and the entry
    boots with dracut's initramfs.
  - `kernel-hook`: the hook exits 0 when there is no limine.conf and when limen is not installed.

  The refusal of `rollback` and `restore-kernels` on this layout is covered by golden cases in `testdata/`, not
  in the VM.

### Docs

- **README:** an Arch section: install from the release archive, copy `dist/arch/hooks/95-limen.hook` to
  `/etc/pacman.d/hooks/`, `/boot` must be the ESP, then `limen init` and `limen sync`. One sentence:
  limine-entry-tool and limine-snapper-sync are not compatible with limen and must not be used together. The
  Files in `dist/` list gains `dist/arch/`. The larger README rewrite stays for later.
- **SPEC:** §5.5 (the `pkgbase` variant and its selection), §7 (discovery and rendering per layout), §9.1 and
  §9.4 (the pacman hook, `dist/arch/`), §13 (the Arch image), §14 (a milestone for this part), §15 (the AUR
  package from source, the fallback image, UKIs and `kernel-install`).
- **Release notes:** Changed, the directory and the messages say `other` instead of `older`. Added, limen
  supports Arch's kernel layout and pacman.

## Left to the builder

- The exact seam interface change (what `Input` carries, how `kernelFileName` and `kernelFiles` map names to
  versions for `pkgbase`).
- The image build steps, the firstboot work, and how the older `linux` gets into the local repository.
- The hook's `Exec` line and its description text.
- The Arch scenario helpers (`test/vm/arch/lib.sh`), after the pattern of `test/vm/void/lib.sh`.
- Unit and fuzz tests for the new pure code, as SPEC §13 requires.
