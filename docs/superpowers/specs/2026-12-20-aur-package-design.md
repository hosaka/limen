# limen in the AUR

## Intent

Arch and CachyOS users install limen today by unpacking the release archive into `/usr/local` and copying the pacman
hooks, the snapper plugin and the initramfs files into place by hand. The users of the limine-* tools install them from
the AUR, and limen should be just as easy to install there, with less setup than those tools and without their GraalVM
build. Users still need to know that limen and the limine-* tools can't be installed together. Some setup is fine,
which is why `limen init` exists.

Two kinds of users:

- New Limine users looking for kernel and snapshot entries.
- Users switching away from limine-entry-tool and limine-snapper-sync to something lighter. limen is a small static
  Zig binary and covers most of their features.

The roadmap already settled the shape: built from source with Arch's Zig (`extra/zig` is 0.17.1), never a `-bin`
package.

## Goals

- Three AUR packages from one PKGBUILD (`pkgbase=limen`):
  - `limen`: everything kernel entries need, plus the generator-neutral parts of snapshot entries.
  - `limen-mkinitcpio` and `limen-dracut`: the initramfs part of snapshot entries, one per generator. Installing one
    is the opt-in. It turns the overlay on and the initramfs is rebuilt in the same pacman transaction.
- Arch setup comes down to: install the packages, mount the ESP at `/boot`, `limen init`, `limen sync`, and the nested
  subvolumes step before the first rollback.
- The PKGBUILD lives in limen's repository. CI builds and checks the three packages from each PR's own tree, so a change
  to `dist/` that would break the package fails in the same PR.
- After a release, one recipe prepares the AUR commit for that release. The user reviews it and pushes it by hand.

## Non-goals

- A `-bin` or `-git` package.
- Pushing to the AUR from CI. That can come later (approach C below) if the manual step gets old.
- Migration from the limine-* tools, or cleanup of what they leave behind (SPEC §15, "No migration").
- Snapshot entries with mkinitcpio's busybox `HOOKS`. `limen-overlay` needs the `systemd` hook, as it does today, and
  mkinitcpio defaults to `systemd` since v40. Installing `limen-mkinitcpio` on a busybox setup surfaces
  `limen-overlay`'s error during the rebuild. Before, it surfaced at the user's own `mkinitcpio -P`.
- Conflicts with Limine tools other than the limine-* family (limine-bootsmith, limine-booster and so on).
- Cleanup when the packages are removed. limine.conf keeps limen's blocks and the entries keep booting.
- Installing the packages in the Arch VM image. The VM scenarios keep installing from `dist/`. The packages ship the
  same files under other paths, and the container test below checks the paths.
- Changes to the Void package, the release archive or `release.yml`.

## Anti-goals

- Installing `limen` alone changes the initramfs, or `HOOKS`, of a user who only wants kernel entries.
- A user installs limen next to limine-entry-tool or limine-snapper-sync without pacman stopping them, and both tools
  write entries into one limine.conf.
- The AUR gets a PKGBUILD that was never built against the exact tarball it names.
- An AUR commit goes out under the wrong git identity. The AUR guidelines warn that pushed commits can't be changed.

## Constraints

- AUR rules (from the submission guidelines the user pasted): `PKGBUILD` and `.SRCINFO` in every commit, pushes to
  `master` only, a `# Maintainer:` line, a license for the package sources (0BSD encouraged), x86_64 support required.
  Automated updates are allowed "at your own risk" and "can not replace manual intervention".
- Arch package guidelines (offline copy from `arch-wiki-docs`): nothing in `/usr/local`, configuration in `/etc` with
  `backup=`, documentation in `/usr/share/doc/<pkg>`, SPDX license names, an `.install` file for messages about needed
  setup, and `optdepends` printed by pacman itself. The wiki has no Zig page. Arch's own Zig packages (`ncdu`) show the
  practice: `--release=safe -Dcpu=baseline`, a global cache dir under `$srcdir`, and `zig build test` in `check()`.
- Pacman hooks of a package go in `/usr/share/libalpm/hooks/`. mkinitcpio build hooks go in `/usr/lib/initcpio/install/`.
  mkinitcpio reads drop-ins only from `/etc/mkinitcpio.conf.d/`. dracut reads `*.conf` from
  `/usr/lib/dracut/dracut.conf.d/` as well as `/etc/dracut.conf.d/`.
- Checked in an Arch container: mkinitcpio's `90-mkinitcpio-install.hook` fires on `usr/lib/initcpio/*`, and dracut's
  `90-dracut-install.hook` fires on `usr/lib/dracut/*` (install, upgrade and remove). For mkinitcpio, that is what
  rebuilds the initramfs when `limen-mkinitcpio` is installed or removed. dracut's hook does not rebuild for
  `limen-dracut`, see the `limen-dracut` section.
- The hooks and the snapper plugin in `dist/` already look for `/usr/bin/limen` after `/usr/local/bin/limen`, so they
  work unchanged from the package.
- A release tarball's checksum exists only after `release.yml` has tagged the release, so the AUR copy of the PKGBUILD
  can only be finished after the tag.
- Forgejo's archive `.../archive/v<version>.tar.gz` unpacks to `limen/`. The Void template uses the same tarball.
- `dist/` goes into the release archive whole (`package.sh` copies it to `share/limen/`), so the packaging files must
  not live in `dist/`.
- The CI job runs on the `linux-amd64` runner (the user's pick), not the privileged one.
- Local runs happen in the user's Podman, which the user offered for testing the PKGBUILD. The host runs Void and has
  no makepkg. This is packaging, not acceptance testing: the VM scenarios keep running the real hook paths in QEMU,
  without a container layer.
- Every check is a prek hook, and `just` only wraps scripts that work without it. Tool output says "as root", never
  sudo.

## Approaches

The ways considered for where the PKGBUILD lives and how a release reaches the AUR:

- **A. PKGBUILD in limen's repo, built in CI, pushed to the AUR by hand.** A `dist/` change that breaks the package
  fails in its own PR, and the user still looks at every AUR push. The cost is two scripts and a CI job that downloads
  Arch's `zig` with its LLVM libraries.
- **B. PKGBUILD only in the AUR clone, bumped by hand like the xbps template.** Nothing new in limen's repo, but nothing
  notices a `dist/` change until the next release fails to build, or builds and misses a file.
- **C. Like A, with `release.yml` pushing to the AUR.** No manual step per release, but an SSH key that can push to
  every package of the user's AUR account sits on the runner, the commits go out unsigned under the user's name, and
  the guidelines warn against relying on automation.

**The user picked A**, on its own branch, with the CI job on `linux-amd64`.

## Decided with the user

- The split into `limen`, `limen-mkinitcpio` and `limen-dracut` (the user's proposal, after the limine-* tools'
  `limine-mkinitcpio-hook` and `limine-dracut-support`).
- `limen` declares `conflicts=` with the limine-* tools.
- On Arch, snapshot entries keep needing a systemd root (every Arch root has one through `base`), and with mkinitcpio
  a `systemd` hook in `HOOKS`. Kernel entries need neither.
- Approach A, on branch `aur-package`, CI on `linux-amd64`.

## The packages

### `limen`

| From the source tarball | Installed as | Notes |
|---|---|---|
| `zig build` output | `/usr/bin/limen` | |
| `dist/arch/hooks/00-limen-guard.hook` | `/usr/share/libalpm/hooks/00-limen-guard.hook` | 644 |
| `dist/arch/hooks/95-limen.hook` | `/usr/share/libalpm/hooks/95-limen.hook` | 644 |
| `dist/snapper/plugins/50-limen` | `/usr/lib/snapper/plugins/50-limen` | 755, does nothing without the snapshots block |
| `dist/limen.conf` | `/etc/limen.conf` | 644, in `backup=` |
| `README.md`, `docs/*.md` | `/usr/share/doc/limen/`, `/usr/share/doc/limen/docs/` | as the Void package does |

- `depends=('limine')`. limen runs no other program except sbctl, so nothing else.
- `makedepends=('zig>=0.17.1' 'zig<0.18')`. When `extra/zig` moves on, makepkg stops with a dependency error instead of
  compile errors. (My call.)
- `optdepends`: `limen-mkinitcpio` and `limen-dracut` (snapshot entries with each generator), `snapper` (snapshot
  entries), `sbctl` (Secure Boot). (My call.)
- `conflicts`: `limine-entry-tool`, which `limine-mkinitcpio-hook`, `limine-dracut-support` and all their `-git`
  variants provide, so the one name covers them. Also `limine-snapper-sync`, `limine-snapper-sync-git` (provides
  nothing) and `limine-snapper-cli` (limine-snapper-sync without the desktop dependencies). Naming
  `limine-mkinitcpio-hook` and `limine-dracut-support` as well, for readers of the PKGBUILD, is fine. (The variants are
  my call, checked against the AUR's RPC on 2026-12-20.)
- `install=limen.install`, with a `post_install` that prints the next steps: `limen init` as root, look at
  `limen sync --dry-run`, then `limen sync`. For snapshot entries, install `limen-mkinitcpio` or `limen-dracut`. Point to
  `/usr/share/doc/limen/README.md`. Nothing on upgrade or removal. It says "as root", never sudo.
- `license=('GPL-3.0-or-later')`. Arch's `licenses` package already has that text, so no copy is installed.

### `limen-mkinitcpio`

| From the source tarball | Installed as | Notes |
|---|---|---|
| `dist/arch/initcpio/install/limen-overlay` | `/usr/lib/initcpio/install/limen-overlay` | 644 |
| `dist/arch/mkinitcpio.conf.d/limen.conf` | `/etc/mkinitcpio.conf.d/limen.conf` | 644, in `backup=` |

- `depends=('limen' 'mkinitcpio')`. Not `snapper`: setting snapper up is a step of its own anyway
  ([btrfs and snapper](../../btrfs-and-snapper.md)). (My call.)
- Installing it fires mkinitcpio's own hook, which runs `mkinitcpio -P` with the drop-in in place. Removing it fires the
  hook again and the rebuilt initramfs has no overlay.

### `limen-dracut`

| From the source tarball | Installed as | Notes |
|---|---|---|
| `dist/dracut/limen.conf` | `/usr/lib/dracut/dracut.conf.d/limen.conf` | 644, package-owned like on Void |

- `depends=('limen' 'dracut')`.
- Its own pacman hook, `packaging/aur/limen-dracut.hook` → `/usr/share/libalpm/hooks/90-limen-dracut.hook` (644), a
  local source of the PKGBUILD. Arch's `90-dracut-install.hook` fires on `usr/lib/dracut/*`, but its script rebuilds
  only for the `usr/lib/modules/*/pkgbase` lines among its targets, so a snippet alone rebuilds nothing (found while
  building, 2026-12-21). limen's hook fires when the snippet is installed or upgraded and feeds every installed kernel's
  `pkgbase` path to Arch's `/usr/share/libalpm/scripts/dracut-install`, which builds `/boot/initramfs-<pkgbase>.img`
  as Arch names it. Removing the package removes its hook before pacman runs post-transaction hooks, so the initramfs
  keeps dracut's `overlayfs` module until its next rebuild. The module does nothing without `rd.overlay` on the
  command line, which only limen's snapshot entries pass.

All three are `arch=('x86_64')`. The two small ones carry no binary, but they are no use without `limen`. (My call.)

## The PKGBUILD

- Source: `"$pkgname-$pkgver.tar.gz::https://code.hosaka.cc/hosaka/limen/archive/v$pkgver.tar.gz"` with a `sha256sums`
  entry, unpacking to `limen/`. With a split package `$pkgname` is not the base name in every function, so the builder
  writes the file name and directory so that they hold for all three.
- `build()`: `zig build` with `-Doptimize=ReleaseSafe` (or `--release=safe`), `-Dtarget=x86_64-linux`, `--summary all`,
  and the global cache under `$srcdir`. The explicit target is what `package.sh` uses for the release archive: the
  baseline CPU, a static binary without libc, and Zig's default minimum kernel instead of the build host's, so a
  binary built under a new kernel still runs after booting `linux-lts`. (My call, from the reviewer.)
- `check()`: `zig build test --summary all` with the same cache. makepkg runs it as an unprivileged user. CI runs the
  tests as root today, so a test that assumes root shows up here first.
- makepkg's default `strip` and `debug` options stay, so a `limen-debug` package comes out too. The release archive
  keeps its debug info, a distribution package strips as usual.
- Header: `# Maintainer: Alex March <alex at hosaka dot cc>`, the address of the Void template, disguised the way the
  guidelines show. (My call. The user may prefer it plain.)
- Line length under ~100, and field order as in the PKGBUILD wiki page.

### Version and checksum

The repository keeps one PKGBUILD in which only `pkgver`, `pkgrel` and the checksum are filled in by the scripts. The
scripts take `pkgver` from `build.zig.zon` and the checksum from the tarball being built. The kept file passes
shellcheck and shfmt like every other shell file, so it goes through the same prek hooks. How the placeholders look is
left to the builder. `release.yml` and `.changie.yaml` don't change. (My call: the alternative, a changie replacement
that bumps `pkgver` at release, would still leave the checksum to a later step.)

## Repository layout

`packaging/aur/` (my call: not `dist/`, see Constraints):

- `PKGBUILD`, `limen.install`, and `LICENSE` with Arch's 0BSD text, the license of the package sources as the
  guidelines encourage. These are the files the AUR repo gets, plus the generated `.SRCINFO`.
- `test.sh`: builds and checks the packages from the checkout. It runs inside an Arch system as root: the CI container
  directly, a Podman container locally.
- `update.sh`: prepares the AUR commit for a release.
- `aur.just`: the `aur` module, `mod aur 'packaging/aur/aur.just'` in the justfile, after `test/vm/vm.just`.
  - `just aur test`: runs `test.sh` in Podman, with the repository mounted read-only.
  - `just aur update <dir>`: runs `update.sh` for the AUR clone at `<dir>`.

The Podman call lives in a script too, so nothing needs `just`. Both the CI job and the local run use the
`docker.io/library/archlinux:base-devel` image pinned by digest, like the Void image in `ci.yml`.

## `test.sh`

1. Build a tarball `limen-<version>.tar.gz` from the checkout's tracked files, uncommitted edits included, with the top
   directory `limen/` that Forgejo's archive has. Fill in the PKGBUILD with that version and the tarball's checksum.
   makepkg finds the tarball by its file name and doesn't download.
2. As root: install the build and test dependencies (`namcap`, `git`, the makedepends, and `linux` with `mkinitcpio`
   for step 6). Honour `ARCH_MIRROR_URL` for the mirror when set, as the Arch image build does.
3. As an unprivileged build user: `namcap PKGBUILD`, then `makepkg`, which runs `check()`.
4. `namcap` on each package. An `E:` line fails the test, `W:` lines are printed. Which warnings are expected, such as
   for a static binary, is up to the builder to find out and note.
5. Check the three package files before installing anything: every Arch-relevant file of `dist/` (`dist/arch/`,
   `dist/snapper/`, `dist/dracut/`, `dist/limen.conf`) is in exactly one package, at the path and mode from the tables
   above. This catches a new `dist/` file the PKGBUILD doesn't ship. The expected paths may live in the script.
6. Install `limen` alone, then check that `limen --version` prints the version and that `pacman -Qi` shows the
   conflicts and the `backup` file.
7. The rebuild on install, one generator at a time:
   - mkinitcpio: with `linux` installed, installing `limen-mkinitcpio` rebuilds `/boot/initramfs-linux.img`, and
     `lsinitcpio` lists `usr/lib/systemd/systemd-volatile-root`.
   - dracut: install `dracut`, remove `limen-mkinitcpio` and `mkinitcpio` (as the Arch VM's `dracut` scenario does), then
     installing `limen-dracut` rebuilds the initramfs, and `lsinitrd` shows dracut's `overlayfs` module.

   If dracut can't build in a container, the builder finds the closest check that proves the hook fired with
   limen's snippet, and notes why.

The test leaves nothing behind outside the container. Locally the whole run happens in a throwaway container.

## `update.sh` (the release step)

1. Read the version V from `build.zig.zon`. Refuse unless tag `vV` exists.
2. Refuse unless the AUR clone at `<dir>` has its own `user.name` and `user.email` (`git config --local`), so that no
   commit goes out under the global identity. The message names the one-time setup.
3. Download the release tarball and compute its checksum.
4. `pkgrel`: 1 when the clone's PKGBUILD has another `pkgver`. When it has V already and the new PKGBUILD differs, the
   clone's `pkgrel` plus one. When nothing differs, say so and stop.
5. Write the PKGBUILD into the clone, with `limen.install` and `LICENSE`. In the container, regenerate `.SRCINFO` with
   `makepkg --printsrcinfo`, and build and check exactly this PKGBUILD against the downloaded tarball, steps 2 to 7 of
   `test.sh`. A failure stops before the commit.
6. Commit in the clone (`limen V-R`), signed if the user's git signs. Print `git -C <dir> show --stat` and the push
   command. It never pushes.

A packaging-only fix between releases goes the same way: merge it into main, then run `just aur update`, which bumps
`pkgrel`. A fix that needs a `dist/` file the released tarball lacks fails in step 5, and waits for the next release.

## CI

A job `aur` in `ci.yml`:

- `runs-on: linux-amd64`, container `archlinux:base-devel` pinned by digest, no `needs`, so it runs alongside `unit`.
- `ARCH_MIRROR_URL: ${{ vars.ARCH_MIRROR_URL }}` in the environment, for the mirror.
- Installs `git`, checks out `FORGEJO_SHA` like the other jobs, then runs `packaging/aur/test.sh`.
- Runs on every push to main and every PR, like `unit`. With the mirror, downloading `zig`, LLVM and `linux` is local.

When `extra/zig` moves past 0.17, this job fails on every PR until limen moves to the new Zig. That is also when the
AUR package breaks for users, so the failure is the signal and it is meant to show.

## Documentation

The SPEC describes limen as it is, in the present tense. The README stays setup and main use, for outside users:

- README:
  - **Install:** a line that on Arch and CachyOS limen is in the AUR, next to the line about the Void package.
  - **Arch Linux:** step 1 installs `limen` from the AUR, plus `limen-mkinitcpio` or `limen-dracut` for snapshot
    entries, with an AUR helper example (`paru`, which CachyOS ships, is my pick). It says what the packages install
    and that the generator package rebuilds the initramfs. The release archive stays as the alternative, with today's
    copy commands, the way the Void section handles it. Step 5 shrinks for package users.
  - **CachyOS:** removing the limine-* packages stays before Arch's steps. Then `limen` and `limen-mkinitcpio`. pacman
    stops on the conflict if they are still installed. The wording stays "not compatible, must not be used together".
- `docs/snapshots.md`, "What an entry needs": the AUR packages do the initramfs and snapper plugin steps.
- `docs/configuration.md`: `/etc/limen.conf` comes from the Void and AUR packages.
- `docs/SPEC.md`: §3.3 "From the user" and "Tested", §9.4 the AUR packages' paths next to the copy table, §13 the `aur`
  CI job and the container test, §16 drop "The AUR package".
- `docs/development.md`: `just aur test`.
- `.forgejo/README.md`: the `aur` job in the table. "After a release": `just aur update <clone>`, review, push. The
  one-time setup below.
- A release note, `Added`: limen is in the AUR as `limen`, with `limen-mkinitcpio` and `limen-dracut` for snapshot
  entries. (My call. It makes the next release a minor one.)

## One-time setup (the user's)

None of this goes in a script:

1. An SSH key for the AUR (`ssh-keygen -f ~/.ssh/aur`), its public half in the AUR account, and a `Host
   aur.archlinux.org` entry in `~/.ssh/config`.
2. `git -c init.defaultBranch=master clone ssh://aur@aur.archlinux.org/limen.git <dir>`. The empty-repository warning is
   expected.
3. `git -C <dir> config user.name ...` and `user.email ...`, the identity the AUR commits carry.

## Rollout

1. Build the branch. `just aur test` and the CI job pass.
2. The user does the one-time setup and runs `just aur update <dir>` for v0.6.0. Every file the PKGBUILD needs is
   already in v0.6.0's tarball, so 0.6.0 can be the first AUR version if `check()` passes on it. If it doesn't (a test
   that assumes root, for example), the fix lands with the branch and the first AUR version is the next release.
3. The user pushes the AUR commit, and the package exists.
4. Rebase the branch onto main and fast-forward, no merge commit, so the README points at a package that is already
   there.

## Left to the builder

- How the placeholders in the kept PKGBUILD look, and how the scripts fill them.
- The exact `zig build` flags beyond those above (`--build-id`, PIE), checked against limen's `build.zig`.
- What namcap asks for in `depends` beyond `limine`, such as `bash` or `sh` for the hooks and the plugin.
- The prek patterns that bring `PKGBUILD` and `limen.install` under shellcheck and shfmt, since `types = ["shell"]`
  may not pick them up.
- Whether `test.sh` and `update.sh` share their checks through a common file.
- The expected `namcap` warnings, and the wording of the `.install` message and the docs within the rules above.
- The order of fields and functions in the PKGBUILD, within the wiki's conventions.
