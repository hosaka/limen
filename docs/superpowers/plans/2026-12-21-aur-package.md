# limen in the AUR Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One PKGBUILD in `packaging/aur/` builds `limen`, `limen-mkinitcpio` and `limen-dracut`. CI builds and checks
them from every push's tree in an Arch container, and after a release `just aur update <clone>` prepares the AUR commit
for the user to review and push.

**Architecture:** The kept PKGBUILD has three placeholders (`@PKGVER@`, `@PKGREL@`, `@SHA256@`) that the scripts fill
in. `check.sh` takes a directory with a filled PKGBUILD and its source tarball and, as root in an Arch system, builds
the packages with makepkg as an unprivileged user, runs namcap, checks every file's path and mode, then installs them
and checks the initramfs rebuilds. `test.sh` feeds it a tarball of the checkout (CI, `just aur test`), and `update.sh`
feeds it the release's tarball before committing into the AUR clone. `container.sh` runs either in Podman.

**Tech Stack:** bash, makepkg, namcap, pacman, Podman, Forgejo Actions. Zig 0.17.1 from Arch's `extra/zig`.

**Spec:** docs/superpowers/specs/2026-12-20-aur-package-design.md

## Global Constraints

**Checks and commits**
- After every task: `zig build test`, `just lint` and `test/vm/selftest.sh` pass.
- Conventional Commits, ending with the trailer `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Commit with a plain `git commit`, which signs. Only when it fails because no card is present, use
  `git -c commit.gpgsign=false commit`. Never `--no-verify`, never change git config, never check or blame gpg.
- Only Task 5 writes a release note.

**Scope**
- The packaging lives in `packaging/aur/`. Nothing in `dist/` changes, nor `release.yml`, `.changie.yaml`,
  `.forgejo/scripts/package.sh` or the Void template in `~/Code/vast-packages`.
- Never push anything, never contact `aur.archlinux.org`, never run `update.sh` against a real AUR clone.

**Containers**
- The image is `docker.io/library/archlinux:base-devel` pinned by digest. Its only pin is the `aur` job in
  `.forgejo/workflows/ci.yml`, and `container.sh` reads it from there. The job runs on `linux-amd64`.
- Local runs go through `container.sh`: `podman run --rm`, no volumes, nothing left behind but the pulled image. Stop
  only containers you started.
- `just aur test` takes 10 to 20 minutes (Zig with LLVM, `linux`, several initramfs builds). Run it in the background
  with its output in a log under the scratchpad, and read the log when it exits.

**Shell and wording**
- bash with `set -euo pipefail`, clean under the prek hooks (shellcheck, `shfmt -i 2 -ci`). The PKGBUILD stays under
  100 columns, just recipes under 120.
- Messages go through `test/vm/log.sh` (`info`, `success`, `warning`, `error`), with `tag=aur`.
- Tool output says "as root", never sudo. README examples may use `sudo`.
- Comments are minimal and say why, never what changed.
- Docs and notes use few semicolons. limine-entry-tool and limine-snapper-sync are "not compatible with limen and must
  not be used together", never "uninstall first". No migration help.

## Review Focus

1. Removing `limen-mkinitcpio` must leave an initramfs without the overlay, since mkinitcpio's hook also fires on
   removal. Task 3 checks the image after the removal. (`limen-dracut` can't do the same, see the ruling in Task 3.)
2. When Forgejo regenerates a release tarball with a new checksum at the same version, `update.sh` must bump `pkgrel`
   and never reuse the old checksum. Task 4 tests this with `test "update bumps pkgrel when the tarball changes"`.
3. A check that fails in the container must leave the AUR clone exactly as it was, so a rerun starts clean. Task 4
   tests this with `test "a failed check leaves the clone as it was"`.
4. A new file in `dist/arch/`, `dist/snapper/` or `dist/dracut/` that the PKGBUILD doesn't ship must fail the check and
   name the file. Task 2 runs this once by hand (Step 8).
5. An AUR clone made without `-c init.defaultBranch=master` sits on another branch, and the AUR takes only `master`.
   `update.sh` must refuse it. Task 4 tests this with `test "update refuses a clone that is not on master"`.

---

### Task 1: The package sources and their helpers

**Files:**
- Create:
  - `packaging/aur/PKGBUILD`
  - `packaging/aur/limen.install`
  - `packaging/aur/LICENSE`
  - `packaging/aur/lib.sh`
  - `packaging/aur/tests/lib_test.sh`
- Modify:
  - `test/vm/selftest.sh:10` (add `packaging/aur/tests/*_test.sh` to the loop)
  - `prek.toml` (hooks for `*.install`)

**Interfaces:**
- Produces, in `packaging/aur/lib.sh`, which is sourced. It starts with `#!/bin/bash` like `test/vm/log.sh`, sources
  `log.sh` through a path relative to its own location (`${BASH_SOURCE[0]}`), and sets `tag=aur`:
  - `aur_version <build.zig.zon>` prints the version. It uses package.sh's pattern,
    `s/^    \.version = "\(.*\)",$/\1/p`, and fails when nothing matches.
  - `aur_fill <template> <pkgver> <pkgrel> <sha256>` prints the template with `@PKGVER@`, `@PKGREL@` and `@SHA256@`
    replaced. It fails, printing nothing, unless each placeholder occurs exactly once.
  - `aur_field <PKGBUILD> <name>` prints the value of the one line `<name>=...`, and fails unless there is exactly one.
    It reads the line and never sources the file, since it also reads the AUR clone's PKGBUILD.
  - `aur_source_url <filled PKGBUILD>` sources the file in a subshell and prints `source[0]` after its `::`.
  - `aur_prepare` runs as root on Arch:
    - When `ARCH_MIRROR_URL` is set, it writes `Server = ${ARCH_MIRROR_URL%/}/$repo/os/$arch` to
      `/etc/pacman.d/mirrorlist`, as `test/vm/arch/build.sh` does.
    - It runs `pacman -Syu --noconfirm --needed git namcap zig`.
    - It creates the user `builder` (`useradd -m`) unless it exists.
- The PKGBUILD's tarball is `limen-<pkgver>.tar.gz` and unpacks to `limen/`.

- [ ] **Step 1: Write the failing test `packaging/aur/tests/lib_test.sh`**

  Use the pattern of `test/vm/tests/lib_test.sh`: source `test/vm/tests/testlib.sh`, then `packaging/aur/lib.sh`,
  run from the repository root, and end with `t_done`. Use a fixed 64-hex `sha`. The assertions:
  - `t_eq 1.2.3` for `aur_version` on a zon with `    .version = "1.2.3",`, and `t_fails` on a zon without the line.
  - Fill the real `packaging/aur/PKGBUILD` with `1.2.3 4 "$sha"` into `$tmp/PKGBUILD`, then:
    - `aur_field` gives `1.2.3` for `pkgver` and `4` for `pkgrel`
    - the `sha256sums=` line is `sha256sums=('<sha>')`
    - `grep -q '@[A-Z0-9]*@'` fails on the result
  - `aur_source_url "$tmp/PKGBUILD"` is `https://code.hosaka.cc/hosaka/limen/archive/v1.2.3.tar.gz`.
  - `bash -c '. "$1"; echo "${source[0]%%::*}"' _ "$tmp/PKGBUILD"` is `limen-1.2.3.tar.gz`.
  - `aur_fill` fails on the template without its `@SHA256@` line, and on the template written twice into one file.
  - `aur_field` fails on a name with no line.

- [ ] **Step 2: Add the test to `test/vm/selftest.sh`'s loop and run it**

  Run: `test/vm/selftest.sh`
  Expected: FAIL in `packaging/aur/tests/lib_test.sh` (no `lib.sh`).

- [ ] **Step 3: Write `packaging/aur/PKGBUILD`**

  ```bash
  # Maintainer: Alex March <alex at hosaka dot cc>
  # shellcheck shell=bash disable=SC2034,SC2154

  pkgbase=limen
  pkgname=(limen limen-mkinitcpio limen-dracut)
  pkgver=@PKGVER@
  pkgrel=@PKGREL@
  pkgdesc='Boot entry and snapshot automation for the Limine bootloader'
  arch=('x86_64')
  url='https://code.hosaka.cc/hosaka/limen'
  license=('GPL-3.0-or-later')
  makedepends=('zig>=0.17.1' 'zig<0.18')
  source=("$pkgbase-$pkgver.tar.gz::$url/archive/v$pkgver.tar.gz")
  sha256sums=('@SHA256@')
  ```

  The functions:
  - `build()`: `cd "$pkgbase"`, then
    `zig build -Doptimize=ReleaseSafe -Dtarget="$CARCH-linux" --build-id=sha1 --summary all --global-cache-dir "$srcdir/zig-global-cache"`.
    `$CARCH-linux` is package.sh's `x86_64-linux`, written so namcap doesn't flag the literal.
  - `check()`: `cd "$pkgbase"`, then `zig build test --summary all` with the same cache dir.
  - `package_limen()`:
    - `depends=('limine')`
    - `optdepends`: `limen-mkinitcpio: snapshot entries with mkinitcpio`, `limen-dracut: snapshot entries with dracut`,
      `snapper: snapshot entries`, `sbctl: Secure Boot`
    - `conflicts`, in this order: `limine-entry-tool`, `limine-mkinitcpio-hook`, `limine-dracut-support`,
      `limine-snapper-sync`, `limine-snapper-sync-git`, `limine-snapper-cli`
    - `backup=('etc/limen.conf')`, `install=limen.install`
    - installs the files of the spec's `limen` table with `install -Dm<mode> ... -t <dir>`: `zig-out/bin/limen` to
      `usr/bin`, the docs as `README.md` in `usr/share/doc/limen` and `docs/*.md` in `usr/share/doc/limen/docs`
  - `package_limen-mkinitcpio()`:
    - `pkgdesc="mkinitcpio hook for limen's snapshot entries"`
    - `depends=('limen' 'mkinitcpio')`, `backup=('etc/mkinitcpio.conf.d/limen.conf')`
    - installs the two files of its table
  - `package_limen-dracut()`:
    - `pkgdesc="dracut configuration for limen's snapshot entries"`
    - `depends=('limen' 'dracut')`
    - installs `dist/dracut/limen.conf` to `usr/lib/dracut/dracut.conf.d`

  Every package function starts its installs with `cd "$pkgbase"`.

- [ ] **Step 4: Write `packaging/aur/limen.install` and `packaging/aur/LICENSE`**

  `limen.install` has only `post_install`, which prints this with a quoted heredoc:

  ```
  ==> To set limen up, mount the ESP at /boot and run, as root:
        limen init
        limen sync --dry-run
        limen sync
  ==> For snapshot entries, install limen-mkinitcpio or limen-dracut as well.
  ==> The setup is in /usr/share/doc/limen/README.md.
  ```

  `LICENSE` is devtools' 0BSD text, word for word, wrapped at 72 columns:

  ```
  Copyright Arch Linux Contributors

  Permission to use, copy, modify, and/or distribute this software for any
  purpose with or without fee is hereby granted.

  THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
  WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
  MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
  ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
  WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
  ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
  OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
  ```

- [ ] **Step 5: Implement `packaging/aur/lib.sh`** with the five functions of the Interfaces block.

- [ ] **Step 6: Run the self-test**

  Run: `test/vm/selftest.sh`
  Expected: PASS, `packaging/aur/tests/lib_test.sh` included.

- [ ] **Step 7: Bring `limen.install` under the linters**

  prek's `types = ["shell"]` already picks up `PKGBUILD`, which a check on 2026-12-21 confirmed, but not `*.install`.
  Add two hooks to `prek.toml`, after `shfmt`, both with `files = '\.install$'`:
  - `shellcheck-install`, with entry `mise exec -- shellcheck -s bash`
  - `shfmt-install`, with entry `mise exec -- shfmt -d -i 2 -ci -ln bash`

  Run: `mise exec -- prek run --files packaging/aur/PKGBUILD packaging/aur/limen.install packaging/aur/lib.sh packaging/aur/tests/lib_test.sh`
  Expected: shellcheck, shfmt, shellcheck-install and shfmt-install show `Passed`, not `(no files to check)`.

- [ ] **Step 8: Commit**

  ```bash
  git add packaging/aur prek.toml test/vm/selftest.sh
  git commit -m "feat: add the AUR packages' PKGBUILD"
  ```

### Task 2: Build and check the packages in an Arch container

**Files:**
- Create:
  - `packaging/aur/check.sh`
  - `packaging/aur/test.sh`
  - `packaging/aur/container.sh`
  - `packaging/aur/aur.just`
- Modify:
  - `justfile` (add `mod aur 'packaging/aur/aur.just'` after the `vm` module, commented like the others)
  - `.forgejo/workflows/ci.yml` (the `aur` job)
  - `packaging/aur/PKGBUILD`, if namcap or makepkg ask for changes

**Interfaces:**
- Consumes: `aur_prepare`, `aur_field` and `aur_fill` from Task 1.
- Produces:
  - `check.sh <dir>` runs as root on Arch. `<dir>` holds a filled `PKGBUILD`, `limen.install`, `LICENSE` and
    `limen-<pkgver>.tar.gz`. It writes `<dir>/.SRCINFO` and nothing else outside its own temporary directory. It exits
    non-zero on the first failed check.
  - `test.sh` runs as root on Arch, from any checkout. It leaves the checkout untouched, so a read-only mount works.
  - `container.sh <script> [<dir>]` runs `packaging/aur/<script>` in the pinned image. It mounts the repository at
    `/src` read-only and `<dir>`, when given, at `/work`, passing `/work` as the script's argument.

- [ ] **Step 1: Write `check.sh` (the build checks), in this order**

  1. `aur_prepare`, then copy the four inputs into a fresh `mktemp -d` owned by `builder`. The tarball's name comes
     from `aur_field PKGBUILD pkgver`.
  2. Run `namcap PKGBUILD`.
  3. Run `makepkg --noconfirm` as `builder` with `runuser -u builder --`, which also runs `check()`.
  4. Write `makepkg --printsrcinfo` (as `builder`) into `<dir>/.SRCINFO`. The redirection runs as root, so in rootless
     Podman the file belongs to the host user.
  5. Take the package paths from `makepkg --packagelist`. Select the three by name and ignore `limen-debug`.
  6. Run `namcap` on each package. Here and in step 2, print namcap's output, and fail on any line containing ` E: `.
     Fix what an `E:` asks for in the PKGBUILD (a `bash` dependency, for example) instead of filtering it. Put the `W:`
     lines that stay in a comment above the namcap call, with why each is expected.
  7. Check the files. Extract each package with `bsdtar -xpf` into its own directory and list its regular files as
     `%P %m` with `find`, leaving out the top-level `.PKGINFO`, `.BUILDINFO`, `.MTREE` and `.INSTALL`. `diff` the sorted
     list against the expected one. That list is built from this table, plus one `limen` line
     `usr/share/doc/limen/docs/<name>.md 644` for each `docs/<name>.md` of the unpacked source, with that file as its
     source:

     ```
     limen             usr/bin/limen                                 755  -
     limen             usr/share/libalpm/hooks/00-limen-guard.hook   644  dist/arch/hooks/00-limen-guard.hook
     limen             usr/share/libalpm/hooks/95-limen.hook         644  dist/arch/hooks/95-limen.hook
     limen             usr/lib/snapper/plugins/50-limen              755  dist/snapper/plugins/50-limen
     limen             etc/limen.conf                                644  dist/limen.conf
     limen             usr/share/doc/limen/README.md                 644  README.md
     limen-mkinitcpio  usr/lib/initcpio/install/limen-overlay        644  dist/arch/initcpio/install/limen-overlay
     limen-mkinitcpio  etc/mkinitcpio.conf.d/limen.conf              644  dist/arch/mkinitcpio.conf.d/limen.conf
     limen-dracut      usr/lib/dracut/dracut.conf.d/limen.conf       644  dist/dracut/limen.conf
     ```

     Two more checks:
     - Each file with a source is byte-equal (`cmp`) to it in the unpacked source (makepkg's `src/limen/`).
     - Every file under the unpacked source's `dist/arch/`, `dist/snapper/` and `dist/dracut/`, plus `dist/limen.conf`,
       is a source in the table. Otherwise the check fails with `dist/<path> is in no package`.

  End with `success "the packages build and hold the right files"`.

- [ ] **Step 2: Write `test.sh`**

  `test.sh` runs these steps in order:
  1. Run `aur_prepare`, for git.
  2. Read the version with `aur_version`.
  3. Build `limen-<version>.tar.gz` in a `mktemp -d`. It holds the checkout's tracked files (`git -c safe.directory=<repo> ls-files -z`)
     as they are on disk, minus deleted ones, under `limen/`.
     - Use GNU tar `--null -T - --transform 's,^,limen/,S'`. The `S` keeps symlink targets as they are, which matters
       for `dist/void/kernel.d/post-remove/60-limen`.
     - Uncommitted edits are included, untracked files are not.
  4. Fill the PKGBUILD with that version, pkgrel `1` and the tarball's `sha256sum`.
  5. Copy `limen.install` and `LICENSE` next to it.
  6. Run `"$here/check.sh" "$dir"`.
  7. Print the `.SRCINFO` it wrote to stderr, under `header ".SRCINFO"`, so that the CI log shows what the AUR would
     get.

- [ ] **Step 3: Pin the image and add the `aur` job to `ci.yml`**

  Get the digest with `podman pull docker.io/library/archlinux:base-devel`, then
  `podman image inspect --format '{{.Digest}}' docker.io/library/archlinux:base-devel`. The job comes after `unit`:
  - `runs-on: linux-amd64`, `timeout-minutes: 45`, no `needs`.
  - `container.image: docker.io/library/archlinux:base-devel@sha256:<digest> # base-devel`, with
    `options: --platform linux/amd64`.
  - `env`: `FORGEJO_URL: ${{ github.server_url }}` and `ARCH_MIRROR_URL: ${{ vars.ARCH_MIRROR_URL }}`.
  - The steps:
    - `Prepare container` writes the mirrorlist when `ARCH_MIRROR_URL` is set, the same line as `aur_prepare`, then
      runs `pacman -Syu --noconfirm git`.
    - `Checkout repository` is the same as in `unit`.
    - `Build and check the AUR packages` runs `packaging/aur/test.sh`.

- [ ] **Step 4: Write `container.sh` and `aur.just`**

  `container.sh`:
  - Fails when `podman` is missing.
  - Reads the image from `ci.yml`, with the one line matching
    `image: docker.io/library/archlinux:base-devel@sha256:<hex>`, and fails unless exactly one line matches.
  - Runs `podman run --rm -e ARCH_MIRROR_URL -v "$repo:/src:ro"`, plus `-v "$dir:/work"` when a dir is given, then
    `<image> bash /src/packaging/aur/<script>`, with `/work` when a dir is given.

  `aur.just` follows `test/vm/vm.just`: the header comment, `import '../../common.just'`, `help`, and the recipe
  `test`, with `[doc('build and check the AUR packages from the checkout, in a Podman container')]` and `[no-cd]`, which
  runs `{{ quote(source_directory()) }}/container.sh test.sh`. The module's comment in the justfile is
  `# the AUR packages: build and check them, prepare the AUR commit of a release`.

- [ ] **Step 5: Run the check**

  Run: `just aur test` (in the background, see Global Constraints)
  Expected: it ends with `the packages build and hold the right files`.

  - If `--build-id=sha1` is refused, or `readelf -n` on the built binary shows no `Build ID`, drop the flag and say so
    in the report.
  - If `check()` fails because a test assumes root, fix the test in its own `test:` commit and report it. That means
    0.6.0 can't be the first AUR version (`src/` is the same as v0.6.0's).

- [ ] **Step 6: Read the `.SRCINFO` in the run's log**

  Expected: it has a `pkgname` section for each of the three packages. The `limen` section lists the six conflicts,
  `backup = etc/limen.conf` and `install = limen.install`.

- [ ] **Step 7: Lint**

  Run: `just lint`
  Expected: PASS. arbitre accepts the job, and `_lint-just` accepts `aur.just`.

- [ ] **Step 8: Check that a stray `dist/` file fails the check (Review Focus 4)**

  Run: `touch dist/arch/stray && git add -N dist/arch/stray && just aur test`
  Expected: FAIL with `dist/arch/stray is in no package`.

  Then undo it: `git rm -q --cached dist/arch/stray && rm dist/arch/stray`, and check that `git status` is clean.

- [ ] **Step 9: Commit, the CI job on its own**

  ```bash
  git add packaging/aur justfile
  git commit -m "feat: build and check the AUR packages in an Arch container"
  git add .forgejo/workflows/ci.yml
  git commit -m "ci: build and check the AUR packages on every push"
  ```

### Task 3: Install the packages and check the initramfs rebuilds

**Files:**
- Modify:
  - `packaging/aur/check.sh` (the install checks, after the file checks)
  - `packaging/aur/lib.sh` (`aur_prepare` also installs `linux` and `mkinitcpio`)

**Interfaces:**
- Consumes: `check.sh`'s package paths and version from Task 2.
- Produces: `check.sh` ends with `success "the packages install and rebuild the initramfs"`.

- [ ] **Step 1: Add `linux mkinitcpio` to `aur_prepare`'s pacman line**

  Installing `linux` makes mkinitcpio build `/boot/initramfs-linux.img`.

- [ ] **Step 2: Add the install checks to `check.sh`, in this order**

  Each check is an assertion that names what it saw when it fails. `img` is `/boot/initramfs-linux.img`. "Has the
  overlay" means:
  - with mkinitcpio, `lsinitcpio "$img"` lists `usr/lib/systemd/systemd-volatile-root`
  - with dracut, `lsinitrd "$img"`'s module list has `overlayfs`

  Find lsinitrd's exact output in the container and match that.

  1. `$img` exists and has no overlay.
  2. Install `limen` alone with `pacman -U --noconfirm`. Then:
     - `limen --version` prints `limen <pkgver>`.
     - The `Conflicts With` line of `pacman -Qi limen` lists exactly the six conflicts in the PKGBUILD's order.
     - `pacman -Qii limen` lists `/etc/limen.conf` as a backup file.
     - `$img`'s `sha256sum` hasn't changed (anti-goal: `limen` alone leaves the initramfs alone).
  3. Install `limen-mkinitcpio`. `$img` has the overlay, and `pacman -Qii` lists `/etc/mkinitcpio.conf.d/limen.conf`
     as a backup file.
  4. Remove `limen-mkinitcpio`. `$img` has no overlay (Review Focus 1).
  5. Install `dracut`, then remove `mkinitcpio`. `linux` needs an `initramfs`, which dracut provides, as in
     `test/vm/arch/scenarios/dracut.sh`. Then:
     - `$img`, now built by dracut's hook, has no overlay.
     - `rm -f "$img"`, so that only the next install can build it.
  6. Install `limen-dracut`. `$img` exists and has the overlay.
  7. Remove `limen-dracut`. `$img` has no overlay (Review Focus 1).

  If dracut can't build in the container, keep steps 1 to 4. For steps 5 to 7, find the closest check that proves
  dracut's hook ran with limen's snippet, such as the hook's output in the pacman log naming `overlayfs`, or
  `dracut --print-cmdline`, or `--list-modules`, with the snippet in place. Put why in a comment, and say so in the
  report.

- [ ] **Step 3: Run the check**

  Run: `just aur test` (in the background)
  Expected: it ends with `the packages install and rebuild the initramfs`.

- [ ] **Step 4: Lint and commit**

  Run: `just lint`
  Expected: PASS.

  ```bash
  git add packaging/aur
  git commit -m "test: check the AUR packages' installs and initramfs rebuilds"
  ```

### Task 4: Prepare the AUR commit of a release

**Files:**
- Create:
  - `packaging/aur/update.sh`
  - `packaging/aur/tests/update_test.sh`
- Modify: `packaging/aur/aur.just` (the `update` recipe)

**Interfaces:**
- Consumes:
  - from Task 1, `aur_version`, `aur_fill`, `aur_field` and `aur_source_url`
  - from Task 2, `container.sh check.sh <dir>`, which writes `<dir>/.SRCINFO`
- Produces: `update.sh <clone>`, which runs on the host as the user. It finds the repository from its own location,
  `$(dirname "$0")/../..`.

- [ ] **Step 1: Write the failing test `packaging/aur/tests/update_test.sh`**

  The setup:
  - Export `GIT_CONFIG_GLOBAL="$tmp/gitconfig"` and `GIT_CONFIG_NOSYSTEM=1`, so the user's signing and identity never
    apply. That file holds a global `user.name` and `user.email`.
  - Build a fake repository in `$tmp/repo`:
    - copies of `packaging/aur/{update.sh,lib.sh,PKGBUILD,limen.install,limen-dracut.hook,LICENSE}` and
      `test/vm/log.sh`
    - a `build.zig.zon` with `    .version = "1.2.3",`
    - a stub `packaging/aur/container.sh` that appends its arguments to `$tmp/container.log`, exits 1 when
      `$tmp/check-fails` exists, and otherwise writes `pkgbase = limen` to `$2/.SRCINFO`
    - one commit, tagged `v1.2.3`
  - A stub `curl` first on `PATH` appends its URL to `$tmp/curl.log` and copies `$tmp/tarball` to its `-o` path.
  - `$tmp/remote.git` is a bare repository. The clone comes from it with `git -c init.defaultBranch=master clone`, and
    has `user.name` and `user.email` set in its local config.

  The cases, in order, named by behavior:
  - `update refuses without the release's tag`: with build.zig.zon edited to 9.9.9, the command fails and the clone
    has no commit.
  - `update refuses a clone without its own name and e-mail`: in a second clone without local identity, the command
    fails although the global identity is set.
  - `update refuses a clone that is not on master`: on a branch `main`, the command fails.
  - `update refuses a clone with uncommitted changes`
  - `update commits a first version as pkgrel 1`:
    - The clone's HEAD message is `limen 1.2.3-1`.
    - `git show --name-only` lists exactly `.SRCINFO`, `LICENSE`, `PKGBUILD`, `limen-dracut.hook` and `limen.install`.
    - `aur_field` reads `1.2.3` and `1` from the clone's PKGBUILD.
    - The PKGBUILD's `sha256sums` is `$tmp/tarball`'s.
    - `curl.log` holds `https://code.hosaka.cc/hosaka/limen/archive/v1.2.3.tar.gz`.
    - `container.log`'s first word is `check.sh`.
    - `$tmp/remote.git` still has no `master`.
  - `update stops when the clone already has this release`: the command succeeds and the commit count is unchanged.
  - `update bumps pkgrel when the packaging changes`: after an edit to the fake repository's `limen.install`, HEAD is
    `limen 1.2.3-2`.
  - `update bumps pkgrel when the tarball changes`: with new bytes in `$tmp/tarball`, HEAD is `limen 1.2.3-3` with
    the new checksum.
  - `a failed check leaves the clone as it was`: with `$tmp/check-fails` and another change, the command fails, and
    HEAD and `git status --porcelain` are unchanged.
  - `update starts a new version at pkgrel 1`: with the fake repository at 1.2.4, committed and tagged, HEAD is
    `limen 1.2.4-1`.
  - `update takes a clone path relative to the working directory`: run from `$tmp` with the clone's relative path.

- [ ] **Step 2: Run it to see it fail**

  Run: `test/vm/selftest.sh`
  Expected: FAIL in `packaging/aur/tests/update_test.sh` (no `update.sh`).

- [ ] **Step 3: Implement `packaging/aur/update.sh <clone>`**

  It goes in the spec's order and touches the clone only after the check passed:
  1. It takes one argument, resolved with `realpath`, which must be a git work tree.
  2. It reads `version` with `aur_version`. It refuses unless `refs/tags/v$version` exists in the repository, saying to
     fetch the tags.
  3. It refuses unless `git -C <clone> config --local` has both `user.name` and `user.email`. The message names the AUR
     setup in `.forgejo/README.md`.
  4. It refuses unless the clone is on `master`, the only branch the AUR takes, and unless `git status --porcelain` is
     empty.
  5. In a `mktemp -d` work dir, removed on exit:
     - Fill the template with `1` and a dummy checksum to get `aur_source_url`.
     - Download it with `curl -fsSL -o "$work/limen-$version.tar.gz"`, and take its `sha256sum`.
  6. The pkgrel:
     - When the clone's PKGBUILD exists and its `pkgver` is `$version`, fill with the clone's `pkgrel`, which must be a
       number. If that PKGBUILD, `limen.install`, `limen-dracut.hook` and `LICENSE` all equal the clone's (`cmp -s`), print
       `success "<clone> already has limen <version>-<pkgrel>"` and exit 0. Otherwise use the clone's `pkgrel` plus one.
     - Else use `1`.
  7. Write the filled PKGBUILD, `limen.install`, `limen-dracut.hook` and `LICENSE` to the work dir. Run `"$here/container.sh" check.sh "$work"`,
     then require a non-empty `$work/.SRCINFO`.
  8. Copy the four files into the clone and `git add` them. Run a plain `git commit -q -m "limen <version>-<pkgrel>"`,
     which signs when the user's git signs.
  9. Print `git -C <clone> show --stat`, then `info "review the commit, then push it: git -C <clone> push origin master"`.
     It never pushes.

  The `update` recipe in `aur.just`:
  - `[arg('clone', help='The clone of the AUR repository limen.git')]`
  - `[doc('prepare the AUR commit of the release in build.zig.zon, never pushes')]`
  - `[no-cd]`, so a relative path means the caller's directory
  - runs `{{ quote(source_directory()) }}/update.sh {{ quote(clone) }}`

- [ ] **Step 4: Run the self-test**

  Run: `test/vm/selftest.sh`
  Expected: PASS.

- [ ] **Step 5: Rehearse the release step for v0.6.0 on a throwaway clone**

  Run:

  ```bash
  c=$(mktemp -d -p /tmp/claude-1000/s/002200496864/scratchpad)
  git -C "$c" init -q -b master
  git -C "$c" config user.name test
  git -C "$c" config user.email test@example.invalid
  GIT_CONFIG_GLOBAL=/dev/null just aur update "$c"
  ```

  Run it in the background, since it is a full container check.

  Expected: it ends with the push hint, and `git -C "$c" log --oneline` shows `limen 0.6.0-1`. Put the clone's
  `PKGBUILD` and `.SRCINFO` in the report, then delete `$c`. This downloads the real v0.6.0 tarball and shows whether
  0.6.0 can be the first AUR version.

- [ ] **Step 6: Lint and commit**

  Run: `just lint`
  Expected: PASS.

  ```bash
  git add packaging/aur
  git commit -m "feat: prepare the AUR commit of a release with just aur update"
  ```

### Task 5: Documentation and release note

**Files:**
- Modify:
  - `README.md` (Install, Arch Linux, CachyOS)
  - `docs/snapshots.md` (What an entry needs)
  - `docs/configuration.md:92`
  - `docs/SPEC.md` (§3.3, §9.4, §13, §16)
  - `docs/development.md`
  - `.forgejo/README.md`
- Create: a changie fragment in `.changes/unreleased/`

- [ ] **Step 1: Update the README**

  - **Install:** replace the Void line with: "On Void Linux, limen is also a package, see [Void Linux](#void-linux). On
    Arch Linux and CachyOS it is in the AUR, see [Arch Linux](#arch-linux)."
  - **Arch Linux step 1**, written like Void's step 1:
    - Install limen from the AUR with an AUR helper, for example `paru -S limen`. For snapshot entries, also install
      `limen-mkinitcpio`, or `limen-dracut` if dracut builds the initramfs.
    - Then one paragraph:
      - `limen` installs the binary, the two pacman hooks, the snapper plugin and `/etc/limen.conf`.
      - `limen-mkinitcpio` adds limen's overlay hook to mkinitcpio, and `limen-dracut` adds dracut's `overlayfs` module.
        Either one rebuilds the initramfs as it installs.
      - The overlay needs mkinitcpio's `systemd` hook in `HOOKS`, see Snapshots.
    - Then "Or unpack the [release archive](#install) and copy the two pacman hooks", with today's two `install`
      commands.
    - Then "For snapshot entries, copy the snapper plugin and limen's overlay hook for mkinitcpio, then rebuild the
      initramfs", with today's `install` and `mkinitcpio -P` commands and today's dracut sentence.
  - **The old steps 3 and 4** become 2 and 3, unchanged.
  - **The old step 5** becomes 4: "For snapshot entries, check that `limen init` added the snapshots block, …" (today's
    sentence).
  - **The old step 6** becomes 5.
  - **The closing line** of the Arch section becomes: "limine-entry-tool and limine-snapper-sync are not compatible with
    limen and must not be used together, and the `limen` package conflicts with them."
  - **CachyOS:**
    - After the removal commands, add: "The `limen` package conflicts with both, so pacman does not install it next to
      them."
    - Where the section sends the reader to Arch's steps, say to install `limen-mkinitcpio` along with `limen` in step 1,
      since CachyOS builds its initramfs with mkinitcpio.
  - Fix the step numbers the CachyOS section names (Arch's steps 3 and 4 become 2 and 3).

- [ ] **Step 2: Update `docs/snapshots.md`, `docs/configuration.md` and `docs/development.md`**

  - `docs/snapshots.md`, "What an entry needs":
    - The initramfs bullet starts: "On Arch and CachyOS, the AUR package `limen-mkinitcpio` or `limen-dracut` does this
      step, and on Void the package ships the dracut snippet."
    - The plugin bullet starts: "The Void package and the `limen` AUR package install it."
    - The manual instructions stay as they are, for the release archive.
  - `docs/configuration.md:92`: `/etc/limen.conf` comes "from the Void and AUR packages".
  - `docs/development.md`, after the sentence on the acceptance tests: "`just aur test` builds the AUR packages from the
    checkout in an Arch container with Podman and checks them, as CI's `aur` job does."

- [ ] **Step 3: Update `docs/SPEC.md`**

  - **§3.3, From the user:**
    - It starts with "the AUR package `limen` or the two pacman hooks from the release archive".
    - For snapshot entries: "`limen-mkinitcpio` or `limen-dracut`, or with the archive limen's mkinitcpio hook and
      drop-in with `mkinitcpio -P` or dracut's snippet, and the snapper plugin".
  - **§3.3, Tested:** "in the Arch VM image, and the AUR packages in an Arch container
    ([section 13](#13-testing))."
  - **§9.4**, after the paragraph on the release archive:
    - "The AUR packages, built from the release's source tarball with `packaging/aur/PKGBUILD`, install these files
      under package-owned paths", then a block in the table's style that lists each package and its files, from the
      spec's tables, with `/etc/limen.conf` and the mkinitcpio drop-in marked as kept on upgrade.
    - One paragraph:
      - `limen` conflicts with `limine-entry-tool`, which `limine-mkinitcpio-hook` and `limine-dracut-support` provide,
        and with limine-snapper-sync and its variants.
      - Installing `limen-mkinitcpio` rebuilds the initramfs through mkinitcpio's own pacman hook, and removing it
        rebuilds the initramfs without the overlay.
      - `limen-dracut` ships `90-limen-dracut.hook`, since Arch's dracut hook rebuilds only for kernel changes. It hands
        every installed kernel to Arch's dracut script when the snippet is installed or upgraded. After a removal, the
        `overlayfs` module stays in the initramfs until its next rebuild, and does nothing without `rd.overlay`.
  - **§13**, a new bullet "**AUR packages**", before the VM tests:
    - `packaging/aur/test.sh` builds the three packages from the checkout with makepkg, which runs the unit tests as an
      unprivileged user.
    - It checks them with namcap, and checks that every Arch, snapper and dracut file of `dist/` is in one package, at
      its path and mode.
    - It installs `limen` alone, which leaves the initramfs as it was, then `limen-mkinitcpio` and `limen-dracut`, whose
      installs rebuild the initramfs with the overlay. Removing `limen-mkinitcpio` rebuilds it without.
    - CI's `aur` job runs it on every push and PR, and `just aur test` runs it in Podman.
    - The shell self-test covers `update.sh`, which prepares the AUR commit of a release.
  - **§16:** delete the bullet "The AUR package, built from source and never as a `-bin` package."

  The SPEC is in the present tense.

- [ ] **Step 4: Update `.forgejo/README.md`**

  - **The first line:** add "The `aur` job of `ci.yml` runs in an Arch Linux container instead, with Arch's Zig."
  - **The `ci.yml` row:** add that the job builds and checks the AUR packages alongside.
  - **A paragraph `**The AUR:**`:**
    - `packaging/aur/` holds the PKGBUILD of `limen`, `limen-mkinitcpio` and `limen-dracut`.
    - After a release, `just aur update <clone>` writes the release's `PKGBUILD`, `.SRCINFO`, `limen.install`,
      `limen-dracut.hook` and `LICENSE` into the AUR clone, builds and checks them against the release's tarball in Podman, and commits them as
      `limen <version>-<pkgrel>`.
    - It never pushes. Review the commit, then `git -C <clone> push origin master`.
    - A packaging fix between releases goes the same way, after it is on `main`, and bumps `pkgrel`. A fix that needs a
      file the released tarball lacks waits for the next release.
  - **A paragraph `**AUR setup, once:**`**, from the spec's one-time setup:
    - `ssh-keygen -f ~/.ssh/aur`, the public key in the AUR account, and the `Host aur.archlinux.org` block with
      `IdentityFile ~/.ssh/aur` and `User aur`.
    - `git -c init.defaultBranch=master clone ssh://aur@aur.archlinux.org/limen.git <clone>`. Its warning about an empty
      repository is expected.
    - `git -C <clone> config user.name ...` and `user.email ...`, the identity every AUR commit carries, which can't be
      changed after a push. `update.sh` refuses a clone without them.

- [ ] **Step 5: Write the release note**

  Run:
  `changie new --kind Added --body 'On Arch Linux and CachyOS, limen is in the AUR as `limen`, with `limen-mkinitcpio` and `limen-dracut` for the initramfs of snapshot entries.'`

- [ ] **Step 6: Check and commit**

  Run: `just lint`, then `grep -n 'The AUR package' docs/SPEC.md`
  Expected: lint passes and grep finds nothing. Every anchor the edits link to exists.

  ```bash
  git add README.md docs .forgejo/README.md .changes/unreleased
  git commit -m "docs: install limen from the AUR on Arch and CachyOS"
  ```

---

## After the tasks (the user's part, from the spec's rollout)

1. Push the branch, so that CI runs the `aur` job on `linux-amd64`.
2. Do the AUR setup in `.forgejo/README.md`, then run `just aur update <clone>` for v0.6.0, if Task 2 found no test that
   assumes root.
3. Review the commit and push it to the AUR.
4. Rebase `aur-package` onto `main` and fast-forward, with no merge commit.
