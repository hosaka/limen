# Publishing limen to the AUR from CI

## Intent

limen is in the AUR since 0.6.0-1, pushed by hand. The route behind it (`just aur update <clone>`, review the commit,
`git push` from a local clone) is too much routine for every release. The AUR has no review or approval step, and CI
already builds and checks the packages, so publishing belongs in CI. This is approach C of the AUR design
(`docs/superpowers/specs/2026-12-20-aur-package-design.md`), which listed it as a later step "if the manual step gets
old".

## Goals

- Every release published by `release.yml` reaches the AUR without a manual step, as `limen <version>-1`.
- A packaging-only fix between releases (a PKGBUILD or `limen.install` change on `main`, same limen version) reaches the
  AUR through CI as well, as the next `pkgrel`, from a workflow started by hand.
- The same workflow retries a release whose AUR publish failed.
- The AUR keywords come from the repository and CI sets them, since the web UI saved only the first one.
- One script holds the logic, and the shell self-test covers it, as it covers `update.sh` today.

## Non-goals

- Signed AUR commits. The user's signing key lives on a card that CI doesn't have.
- A separate SSH key for CI. The user reuses the key made for the first push (`~/.ssh/id_ed25519_aur`).
- Publishing from pull requests or branches other than `main`.
- Keeping the manual route. `update.sh`, `just aur update` and the local AUR clone go away. `just aur test` stays.

## Anti-goals

These make it a failure even if it works:

- The AUR gets a PKGBUILD that was not built and checked against the exact tarball it names.
- A run pushes a downgrade, or pushes into the AUR repository of another package.
- The SSH key appears in a log, or reaches a run started by a pull request.
- The AUR's host key is trusted at first use in CI.
- An unchanged release produces a new commit, and with it a pointless `pkgrel` bump, on every run.

## Constraints

- The release job runs in the Void container. The AUR check (`packaging/aur/check.sh`) needs the Arch container that CI's
  `aur` job uses (`docker.io/library/archlinux:base-devel@sha256:...`, pinned once in `ci.yml`). So the AUR publish is a
  job of its own, not a step of the release job.
- The release job pushes the tag with the job's own `FORGEJO_TOKEN`. Forgejo starts no workflow from such a push, so a
  tag-triggered workflow is out.
- `check.sh` runs as root and refuses to run outside a container (`aur_require_container`). In CI the job already runs in
  the Arch container, so the publish calls `check.sh` directly, not through `container.sh` and Podman.
- The tarball is Forgejo's archive of the tag (`$url/archive/v$pkgver.tar.gz` in the PKGBUILD). It exists as soon as the
  tag is pushed. Forgejo can regenerate it with a new checksum at the same version, which must bump `pkgrel`, as
  `update.sh` does today.
- The AUR takes only `master`, and only fast-forward pushes.

## Approaches

- **A. One script, two small jobs.** `release.yml` gets a second job and a new `aur.yml` has the same job, started by
  hand. Both run `packaging/aur/publish.sh`. About 25 lines of job setup appear twice.
- **B. A reusable `aur.yml` that `release.yml` calls through `workflow_call`.** No duplication. Forgejo supports it, but
  it isn't worth the indirection for a setup this small.
- **C. A workflow triggered by the release tag.** Out, see Constraints.

**The user picked A.**

## Decided

- The SSH key on the runner is fine. It is the key of the first push, stored as the repository secret `AUR_SSH_KEY`.
- The AUR's host keys are pinned in the repository, not trusted at first connect.
- AUR commits from CI are unsigned and made as `limen[bot]`, with the e-mail `noreply@<Forgejo host>`, like the release
  commits. The first commit, `limen 0.6.0-1`, stays as the user pushed it. Our call: the address is well formed, and as
  far as known the AUR's push hook checks the files and fast-forward pushes, not the author. The first real push is the
  first test of that identity. If the AUR refuses it, the identity changes and `aur.yml` retries.
- CI publishes `pkgrel` bumps too. `update.sh` goes away.
- Keywords, like the limine-* packages have. The user asked for these per package:
  - `limen`: boot, entry, limine, restore, rollback, snapper, snapshot
  - `limen-mkinitcpio`: boot, entry, hook, limine, initramfs, mkinitcpio
  - `limen-dracut`: boot, entry, hook, limine, initramfs, dracut

  The AUR keeps keywords per package base (`set-keywords <name>`, "Change package base keywords"), and the three
  packages share the base `limen`, unlike the limine-* packages, which are a base each. So all three get the union:
  boot, dracut, entry, hook, initramfs, limine, mkinitcpio, restore, rollback, snapper, snapshot. Splitting into three
  bases for separate keywords isn't worth it.

## The script

`packaging/aur/publish.sh`, run as root in the Arch container, from a checkout of `main` with its tags. It takes no
arguments. It reads:

- `AUR_SSH_KEY`, the private key. Refuses without it. Written to a temporary file with mode 600 and removed on exit,
  never printed.
- `FORGEJO_URL`, for the commit e-mail. Refuses without it.
- `AUR_REMOTE`, the AUR repository, `ssh://aur@aur.archlinux.org/limen.git` unless set. The self-test points it at a
  local bare repository.

What it does, in this order. Every refusal comes before the push.

1. The version is `build.zig.zon`'s (`aur_version`). The tag `v<version>` must exist in the checkout, or it refuses.
2. Clone `AUR_REMOTE` into a temporary directory. ssh runs with the pinned `packaging/aur/known_hosts`,
   `StrictHostKeyChecking=yes`, `UpdateHostKeys=no` and `IdentitiesOnly=yes`. An empty repository is fine, as before the
   first push.
3. If the clone has a PKGBUILD:
   - its `pkgbase` must be `limen`, or it refuses
   - its `pkgver` must not be newer than the version, by `sort -V`, or it refuses
4. Download the tarball named by the filled PKGBUILD (`aur_fill`, `aur_source_url`) and take its sha256.
5. Decide `pkgrel`, as `update.sh` does:
   - a new version starts at 1
   - at the same version, regenerate the PKGBUILD with the clone's `pkgrel`, then compare it and `limen.install`,
     `limen-dracut.hook` and `LICENSE` with the clone. If all match, print that the AUR already has
     `limen <version>-<pkgrel>` and exit 0 without a commit. Otherwise the next `pkgrel`, refusing a `pkgrel` that is
     not a plain number.
6. Fill the PKGBUILD, copy the three files next to it with the tarball, and run `check.sh` on that directory. It builds
   and checks the packages and writes `.SRCINFO`. A failure ends the run, with nothing pushed.
7. Copy `PKGBUILD`, `.SRCINFO` and the three files into the clone, commit them as `limen <version>-<pkgrel>` under
   `limen[bot]`, unsigned, with the environment's `GIT_AUTHOR_*` and `GIT_COMMITTER_*` dropped. Then push `master`.
8. Print the pushed commit (`git show --stat --format=fuller`).
9. Set the package base's keywords from `packaging/aur/keywords` (one per line): `set-keywords limen <keywords>` over
   ssh to the AUR, with the same key and ssh options as the clone. This runs after step 7, and also after the exit 0 of
   step 5, so a changed keywords file reaches the AUR through `aur.yml` without a commit. It runs after the push because
   on a first push the package base only exists afterwards. A failed `set-keywords` fails the run.

The AUR host for step 9 comes from `AUR_REMOTE`, so the self-test's stub `ssh` sees which host and command it would
reach.

`lib.sh` keeps its helpers. Its comment about reading "the AUR clone's PKGBUILD" stays true.

## The two jobs

Both jobs are the same apart from how they start:

- `runs-on: linux-amd64`, the Arch container with the image pinned in `ci.yml`, `ARCH_MIRROR_URL` and `FORGEJO_URL` in
  the environment, and a timeout like CI's `aur` job.
- Steps:
  - "Prepare container": the mirror line, then `pacman -Syu --noconfirm git openssh`
  - "Checkout repository": a clone of `main` with its tags
  - "Publish the AUR release": `packaging/aur/publish.sh`, with `AUR_SSH_KEY: ${{ secrets.AUR_SSH_KEY }}` only on this
    step

How each starts:

- **In `release.yml`:** job `aur`, `needs: release`. It runs unless the run was cancelled, and only on `main`, like the
  release job. Without the `main` check, "unless cancelled" would start it even when the release job was skipped on
  another branch. A failed mirror publish after the tag must not stop it. A release that failed before its push leaves
  `build.zig.zon` at the old version, so the script finds the AUR up to date and exits 0.
- **`.forgejo/workflows/aur.yml`:** `workflow_dispatch` with no inputs, and only on `main`, like `release.yml`.

Both check out `main`, not the tag. The release commit is on `main` by then. A commit pushed to `main` between the
release and the AUR job would ship its packaging with the release. That is the same rule as a `pkgrel` bump, which also
takes packaging from `main`.

The image pin stays in one place. `release.yml` and `aur.yml` repeat the digest from `ci.yml`, and a check keeps the
three equal. It can be in the self-test or in `container.sh`'s lookup, and fails when they differ.

## Secret and host key

- `AUR_SSH_KEY`: the private half of `~/.ssh/id_ed25519_aur`, which has no passphrase. A repository secret, so Forgejo
  doesn't hand it to runs from forks or pull requests.
- `packaging/aur/known_hosts`: the AUR's ED25519, ECDSA and RSA host keys, as `ssh-keyscan` returns them, each checked
  against the fingerprints on the AUR's home page:
  - `SHA256:RFzBCUItH9LZS0cKB5UE6ceAYhBD5C8GeOBip8Z11+4` (ED25519)
  - `SHA256:uTa/0PndEgPZTf76e1DFqXKJEXKsn7m9ivhLQtzGOCI` (ECDSA)
  - `SHA256:5s5cIyReIfNNVGRFdDbe3hdYiI5OelHGpw2rOUud3Q8` (RSA)

  The hybrid MLDSA44-ED25519 key the server also offers isn't on that page and is left out. If the AUR rotates its keys,
  the publish fails with "Host key verification failed", and the file needs the new keys.

## Tests

`packaging/aur/tests/publish_test.sh` replaces `update_test.sh`, in `test/vm/selftest.sh`'s loop. It uses a fake
repository like `update_test.sh`:

- a stub `check.sh` that writes `.SRCINFO` or fails on demand
- a stub `curl` that serves a tarball
- `AUR_REMOTE` pointing at a local bare repository
- `GIT_CONFIG_GLOBAL` and `GIT_CONFIG_NOSYSTEM` isolate it from the user's git config

It asserts on the bare repository, not only on exit codes:

- refusals without `AUR_SSH_KEY`, without `FORGEJO_URL`, without the tag, for a newer version and for another package.
  Each pushes nothing and downloads nothing.
- a first version into an empty repository: pushed as `limen <version>-1`, exactly the five files, author and committer
  `limen[bot] <noreply@...>` even with `GIT_AUTHOR_*` set, unsigned, with the tarball's checksum
- an unchanged release: exit 0, no new commit
- a packaging change: `pkgrel` 2, and a changed tarball: `pkgrel` 3
- a failed check: nothing pushed
- a new version after that: `pkgrel` 1
- keywords: a stub `ssh` on `PATH` records `set-keywords limen` with the file's keywords, after a push and after an
  unchanged release, and records nothing after a refusal or a failed check

The real run against the AUR happens at the next release. If it fails, `aur.yml` retries it.

## Documentation

- `.forgejo/README.md`:
  - "The AUR" describes the two jobs, the `pkgrel` rule, the retry through `aur.yml` and the keywords file.
  - "AUR setup, once" becomes the secret `AUR_SSH_KEY`, and what to do when the AUR rotates its host keys.
  - The secrets paragraph lists `AUR_SSH_KEY`.
- `docs/SPEC.md` §13: the self-test covers `publish.sh`, which publishes a release to the AUR from CI.
- `packaging/aur/aur.just` loses `update`. The justfile's module comment loses "prepare the AUR commit of a release".
- No release note, since nothing changes for users.

## Rollout

1. The user adds the repository secret `AUR_SSH_KEY` in Forgejo.
2. The branch merges to `main`. With 0.6.0-1 on the AUR and `main` at 0.6.0, a run of `aur.yml` should find the AUR up
   to date, push nothing and set the keywords. That proves the key, the host keys and the clone without a new commit.
   Any packaging change since 0.6.0-1 would instead go out as `0.6.0-2`, so check the diff first.
3. The next release publishes itself. It is also the first push as `limen[bot]`, since step 2 stops before a commit.
4. The user can delete `~/Code/aur-limen`.

## Left to the builder

- The name of the job and step outputs, if any, and the exact `if:` of the AUR job in `release.yml` for "unless
  cancelled".
- Whether job-level `concurrency` works on Forgejo for the two AUR jobs. Without it, two pushes at once end in a
  rejected non-fast-forward push, which fails loudly and is retried.
- Where the image-pin check lives.
