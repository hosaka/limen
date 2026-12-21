# Publishing limen to the AUR from CI Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every release, and every packaging-only fix started by hand, reaches the AUR from CI, with the AUR keywords set
from the repository.

**Architecture:** One script, `packaging/aur/publish.sh`, replaces `update.sh`. It runs as root in the Arch container,
from a checkout of `main`. It clones the AUR repository over ssh with a pinned `known_hosts`, decides `pkgrel`, builds
and checks the packages with `check.sh`, and pushes `limen <version>-<pkgrel>` as `limen[bot]`. Then it sets the package
base's keywords. Two identical jobs run it: `aur` in `release.yml` after the release job, and `aur.yml`, dispatched by
hand.

**Tech Stack:** bash, git, OpenSSH, Forgejo Actions, the shell self-test (`test/vm/tests/testlib.sh`).

**Spec:** `docs/superpowers/specs/2026-12-21-aur-ci-publish-design.md`. It builds on
`docs/superpowers/specs/2026-12-20-aur-package-design.md`.

## Global Constraints

- bash with `set -euo pipefail`. Clean under the prek hooks: `shellcheck -x`, `shfmt -i 2 -ci`, arbitre for workflows.
  `just lint` runs them all.
- Messages go through `test/vm/log.sh` (`info`, `success`, `warning`, `error`). `lib.sh` sets `tag=aur`.
- Comments are minimal and say why, in the present tense. Docs use few semicolons (AGENTS.md).
- Conventional Commits. Each message ends with a blank line and:
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`
  `Claude-Session: https://claude.ai/code/session_01539KfzCQbLrH1iifyoCrKK`
- Never push to any remote, never run `publish.sh` against the real AUR, never send a write command to
  `aur.archlinux.org`. Task 1 may run `ssh-keyscan` against it, which is read-only.
- No changie release note: nothing changes for users.
- Exact values:
  - AUR remote, default: `ssh://aur@aur.archlinux.org/limen.git`. Environment override: `AUR_REMOTE`.
  - Secret: `AUR_SSH_KEY`, the private key's text.
  - Commit identity: `limen[bot]`, e-mail `noreply@<host>`, where `<host>` is `FORGEJO_URL` without scheme, path and
    port, as `release.yml` computes it. Unsigned.
  - Commit message: `limen <version>-<pkgrel>`.
  - Keywords, one per line in `packaging/aur/keywords`, in this order:
    `boot dracut entry hook initramfs limine mkinitcpio restore rollback snapper snapshot`.
  - Host key fingerprints for `packaging/aur/known_hosts`:
    `SHA256:RFzBCUItH9LZS0cKB5UE6ceAYhBD5C8GeOBip8Z11+4` (ED25519),
    `SHA256:uTa/0PndEgPZTf76e1DFqXKJEXKsn7m9ivhLQtzGOCI` (ECDSA),
    `SHA256:5s5cIyReIfNNVGRFdDbe3hdYiI5OelHGpw2rOUud3Q8` (RSA).
  - ssh options for the clone, the push and `set-keywords`: `-i <key file>`, `-o IdentitiesOnly=yes`,
    `-o UserKnownHostsFile=<repo>/packaging/aur/known_hosts`, `-o StrictHostKeyChecking=yes`, `-o UpdateHostKeys=no`,
    `-o BatchMode=yes`.
  - Workflows: `runs-on: linux-amd64`, the Arch image line exactly as in `ci.yml`.

## Review Focus

1. Forgejo can store a secret without its final newline, and ssh rejects a private key file that lacks one. The key file
   must end with a newline either way. Task 1: `test "the key file ends with a newline"`.
2. The key must never be printed, and never land in the AUR commit. Task 1: `test "the output never shows the key"` and
   `test "the AUR commit holds exactly the five files"`.
3. A runner's global git config may sign commits or set another identity, and its environment may carry `GIT_AUTHOR_*`.
   The commit must still be unsigned and by `limen[bot]`. Task 1: `test "the commit is unsigned and by limen[bot] despite
   the config and environment"`.
4. With "unless cancelled", the AUR job of `release.yml` would also start when the release job was skipped on a branch
   other than `main`. Task 2, Step 4 checks its `if:` holds both conditions.
5. Only the self-test's fake host checks the destination of `set-keywords`. The default remote must give
   `aur@aur.archlinux.org`. Task 1: `test "aur_ssh_destination of the default remote"`.

---

### Task 1: `publish.sh`, its self-test, keywords and host keys

**Files:**
- Create: `packaging/aur/publish.sh` (mode 755), `packaging/aur/keywords`, `packaging/aur/known_hosts`,
  `packaging/aur/tests/publish_test.sh`
- Modify: `packaging/aur/lib.sh` (add `aur_ssh_destination`), `packaging/aur/tests/lib_test.sh`,
  `packaging/aur/aur.just` (drop `update`), `justfile:79` (module comment)
- Delete: `packaging/aur/update.sh`, `packaging/aur/tests/update_test.sh`

**Interfaces:**
- Consumes: `lib.sh`'s `aur_version`, `aur_fill`, `aur_field`, `aur_source_url`, `fail`/`error`. `check.sh <dir>`, which
  builds and checks the packages in `<dir>` (filled `PKGBUILD`, `limen.install`, `limen-dracut.hook`, `LICENSE`,
  `limen-<version>.tar.gz`) and writes `<dir>/.SRCINFO`.
- Produces:
  - `aur_ssh_destination <remote>` in `lib.sh`: prints the `user@host` of an `ssh://user@host/path` URL, fails on any
    other form.
  - `packaging/aur/publish.sh`, no arguments. Reads `AUR_SSH_KEY`, `FORGEJO_URL` and `AUR_REMOTE`. Exit 0 when it pushed,
    or when the AUR already has this release, and set the keywords either way. Non-zero otherwise. Task 2's jobs run it
    from the repository root.

- [ ] **Step 1: Write the host keys and keywords**

  `packaging/aur/known_hosts`: a first line `# The AUR's host keys, checked against the fingerprints on
  https://aur.archlinux.org/`, then the output of `ssh-keyscan -t ed25519,ecdsa,rsa aur.archlinux.org 2>/dev/null | grep
  -v '^#' | sort`. Verify with `ssh-keygen -lf packaging/aur/known_hosts`. It must list exactly the three fingerprints
  of Global Constraints. If it lists anything else, stop and report BLOCKED.

  `packaging/aur/keywords`: the eleven keywords, one per line.

- [ ] **Step 2: Write the failing tests**

  `lib_test.sh` gains:

  ```bash
  t_eq aur@aur.archlinux.org "$(aur_ssh_destination ssh://aur@aur.archlinux.org/limen.git)" \
    "aur_ssh_destination of the default remote"
  t_fails "aur_ssh_destination refuses a path" aur_ssh_destination /srv/limen.git
  ```

  `publish_test.sh` follows `update_test.sh` for its fake repository: copies of `publish.sh`, `lib.sh`, `PKGBUILD`,
  `limen.install`, `limen-dracut.hook`, `LICENSE`, `keywords`, `known_hosts`, `test/vm/log.sh`, and a
  `build.zig.zon` with `1.2.3`. It also has a stub `check.sh` in place of the real one: it logs, writes
  `pkgbase = limen` to `$1/.SRCINFO`, and fails while `$tmp/check-fails` exists. Also:
  - `GIT_CONFIG_GLOBAL` (a temp file) and `GIT_CONFIG_NOSYSTEM=1`, with `commit.gpgsign=true` and
    `gpg.program=false` in that global config, so any signing attempt fails the commit
  - the stub `curl` of `update_test.sh`
  - a stub `ssh` on `PATH`:
    - it logs its arguments one line per call
    - for `git-upload-pack '<path>'` and `git-receive-pack '<path>'` it runs that command against
      `$tmp/remotes/<basename of path>`
    - for `set-keywords` it logs, and fails while `$tmp/keywords-fails` exists
    - it copies the file after `-i` to `$tmp/seen-key`
  - `FORGEJO_URL=https://code.example.invalid:3000`, `AUR_SSH_KEY="$(printf 'KEY-TEXT')"` without a final newline, and
    `AUR_REMOTE=ssh://aur@aur.example.invalid/limen.git`, with `$tmp/remotes/limen.git` an empty bare repository

  Cases, in order, each asserting on the bare repository and the logs:

  ```bash
  t_fails "publish refuses without AUR_SSH_KEY" env -u AUR_SSH_KEY "$publish"
  t_fails "publish refuses without FORGEJO_URL" env -u FORGEJO_URL "$publish"
  t_fails "publish refuses without the release's tag" "$publish"     # before git tag v1.2.3
  t_eq 0 "$(pushed limen)" "refusals push nothing"
  t_eq 0 "$(calls curl)" "refusals download nothing"

  t_ok "publish pushes a first version" env GIT_AUTHOR_NAME=Env GIT_AUTHOR_EMAIL=env@example.invalid \
    GIT_COMMITTER_NAME=Env GIT_COMMITTER_EMAIL=env@example.invalid "$publish"
  t_eq "limen 1.2.3-1" "$(subject limen)" "the first version is pkgrel 1"
  t_eq ".SRCINFO
  LICENSE
  PKGBUILD
  limen-dracut.hook
  limen.install" "$(files limen)" "the AUR commit holds exactly the five files"
  t_eq "limen[bot] <noreply@code.example.invalid> limen[bot] <noreply@code.example.invalid> 0" \
    "$(git -C "$tmp/remotes/limen.git" log -1 --format='%an <%ae> %cn <%ce>') $(git -C "$tmp/remotes/limen.git" cat-file -p master | grep -c '^gpgsig' || :)" \
    "the commit is unsigned and by limen[bot] despite the config and environment"
  t_eq "$(tarball_sha)" "$(pushed_sha limen)" "the AUR has the tarball's checksum"
  t_eq "KEY-TEXT" "$(cat "$tmp/seen-key")" "ssh gets the key"
  t_eq "" "$(tail -c1 "$tmp/seen-key")" "the key file ends with a newline"
  t_eq 0 "$(grep -c KEY-TEXT "$tmp/publish.out" || :)" "the output never shows the key"
  t_ok "ssh pins the AUR's host keys" grep -q -- "UserKnownHostsFile=$repo/packaging/aur/known_hosts" "$tmp/ssh.log"
  t_ok "ssh never trusts a new host key" grep -q -- "StrictHostKeyChecking=yes" "$tmp/ssh.log"
  t_eq "aur@aur.example.invalid set-keywords limen boot dracut entry hook initramfs limine mkinitcpio restore rollback snapper snapshot" \
    "$(keywords_call)" "the keywords are set after the push"

  t_ok "publish finds an unchanged release published" "$publish"
  t_eq 1 "$(pushed limen)" "an unchanged release pushes nothing"
  t_eq 2 "$(calls set-keywords)" "an unchanged release still sets the keywords"

  # a commit in the fake repository that changes limen.install
  t_ok "publish bumps pkgrel for a packaging change" "$publish"
  t_eq "limen 1.2.3-2" "$(subject limen)" "a packaging change is pkgrel 2"
  # a new $tmp/tarball
  t_ok "publish bumps pkgrel for a new tarball" "$publish"
  t_eq "limen 1.2.3-3" "$(subject limen)" "a new tarball is pkgrel 3"

  # touch $tmp/check-fails and a further change to limen.install
  t_fails "a failed check stops the publish" "$publish"
  t_eq 3 "$(pushed limen)" "a failed check pushes nothing"
  t_eq "$keywords_before" "$(calls set-keywords)" "a failed check sets no keywords"

  # newer.git holds a PKGBUILD with pkgver=9.9.9, foreign.git one with pkgbase=other
  t_fails "publish refuses a newer version on the AUR" env AUR_REMOTE=ssh://aur@aur.example.invalid/newer.git "$publish"
  t_fails "publish refuses another package's repository" env AUR_REMOTE=ssh://aur@aur.example.invalid/foreign.git "$publish"
  # both: no new commit in their repositories, no download

  # touch $tmp/keywords-fails
  t_fails "a failed set-keywords fails the run" "$publish"
  # build.zig.zon at 1.2.4, committed and tagged
  t_ok "publish starts a new version at pkgrel 1" "$publish"
  t_eq "limen 1.2.4-1" "$(subject limen)" "a new version is pkgrel 1"
  ```

  The helpers `pushed`, `subject`, `files`, `pushed_sha`, `calls`, `keywords_call` and `tarball_sha` read
  `$tmp/remotes/<name>.git` and the logs. The first-version run tees its output to `$tmp/publish.out`.

- [ ] **Step 3: Run them to see them fail**

  Run: `bash packaging/aur/tests/lib_test.sh` and `bash packaging/aur/tests/publish_test.sh` from the repository root.
  Expected: `aur_ssh_destination` is not found, and `publish.sh` is missing.

- [ ] **Step 4: Implement `aur_ssh_destination` and `packaging/aur/publish.sh`**

  `publish.sh` runs the design's steps 1 to 9 in that order ("The script"). It takes the `pkgrel` logic and the
  refusals from `update.sh`, without the clone checks (identity, branch, clean tree) and without the failed-commit hint.

  Implementation notes:
  - Write the key with `umask 077` and `printf '%s\n'` into the temporary work directory. That directory is outside the
    clone, and a `trap` removes it on exit.
  - git gets the ssh options through `GIT_SSH_COMMAND`, with the paths quoted. `set-keywords` uses the same options,
    and its destination comes from `aur_ssh_destination "$AUR_REMOTE"`.
  - Clone with `git -c init.defaultBranch=master clone -q`.
  - In the clone, set `user.name` and `user.email`, and commit with `-c commit.gpgsign=false` under `env -u` of the four
    `GIT_AUTHOR_*` and `GIT_COMMITTER_*` variables. Push with `git push -q origin master`.

  Delete `update.sh` and `update_test.sh`. Drop the `update` recipe from `aur.just`. The justfile's comment on the module
  becomes `# the AUR packages: build and check them`.

- [ ] **Step 5: Run the tests and the linters**

  Run: `test/vm/selftest.sh` and `just lint`.
  Expected: every self-test passes, `publish_test.sh` included, and lint passes.

- [ ] **Step 6: Commit**

  `feat: publish to the AUR with packaging/aur/publish.sh`

### Task 2: The two jobs

**Files:**
- Modify: `packaging/aur/lib.sh` (add `aur_image`), `packaging/aur/container.sh`, `packaging/aur/tests/lib_test.sh`,
  `.forgejo/workflows/release.yml`
- Create: `.forgejo/workflows/aur.yml`

**Interfaces:**
- Consumes: `packaging/aur/publish.sh` from Task 1.
- Produces: `aur_image <workflow file>` in `lib.sh`, which prints the pinned Arch image of that file and fails unless
  there is exactly one such line. It is `container.sh`'s current lookup, moved, and `container.sh` uses it.

- [ ] **Step 1: Write the failing test**

  ```bash
  ci=$(aur_image .forgejo/workflows/ci.yml)
  t_eq "$ci" "$(aur_image .forgejo/workflows/release.yml)" "release.yml pins CI's Arch image"
  t_eq "$ci" "$(aur_image .forgejo/workflows/aur.yml)" "aur.yml pins CI's Arch image"
  ```

  Run: `bash packaging/aur/tests/lib_test.sh`. Expected: FAIL, `aur_image` not found.

- [ ] **Step 2: Implement `aur_image` and the jobs**

  The job, the same in both files, after the design's "The two jobs". Job id `aur`, `name: Publish to the AUR`:
  - `runs-on: linux-amd64` and `timeout-minutes: 45`
  - the container of `ci.yml`'s `aur` job, its image line copied as is
  - env `FORGEJO_URL: ${{ github.server_url }}` and `ARCH_MIRROR_URL: ${{ vars.ARCH_MIRROR_URL }}`
  - steps:
    - "Prepare container": `ci.yml`'s, with `pacman -Syu --noconfirm git openssh`
    - "Checkout repository": `git clone --branch main "$FORGEJO_URL/$FORGEJO_REPOSITORY.git" .`, then
      `git config --global --add safe.directory "$PWD"`. A full clone, because `publish.sh` needs the tags.
    - "Publish the AUR release": `packaging/aur/publish.sh`, with `AUR_SSH_KEY: ${{ secrets.AUR_SSH_KEY }}` in this
      step's env only

  In `release.yml` the job adds `needs: release` and `if: ${{ !cancelled() && github.ref == 'refs/heads/main' }}`.

  `aur.yml`:
  - `name: AUR`
  - `on: workflow_dispatch` with no inputs
  - `concurrency: { group: aur, cancel-in-progress: false }`
  - the job with `if: github.ref == 'refs/heads/main'`

- [ ] **Step 3: Run the tests and the linters**

  Run: `test/vm/selftest.sh` and `just lint`. Expected: pass, arbitre included.

- [ ] **Step 4: Check the release job's guard**

  Run: `grep -n "if: \${{ !cancelled() && github.ref == 'refs/heads/main' }}" .forgejo/workflows/release.yml`.
  Expected: exactly one line, in the `aur` job.

- [ ] **Step 5: Commit**

  `ci: publish to the AUR after a release and on demand`

### Task 3: Documentation

**Files:**
- Modify: `.forgejo/README.md`, `docs/SPEC.md` (§13, the "AUR packages" bullet)

- [ ] **Step 1: Update `.forgejo/README.md`**

  - **The opening paragraph:**
    - "Both workflows run in a Void Linux container" becomes true for three workflows.
    - Name the Arch container's jobs: `ci.yml`'s and `release.yml`'s `aur` jobs and `aur.yml`.
  - **The table:**
    - `release.yml`'s row adds "then publishes to the AUR".
    - A new row: `aur.yml`, manual dispatch on `main`, "publishes the version in `build.zig.zon` to the AUR, for a
      packaging fix or a retry".
  - **"The AUR" paragraph:** replace it with the design's behaviour, in a few sentences:
    - after a release, the `aur` job publishes `limen <version>-1`
    - a packaging fix on `main` goes out as the next `pkgrel` when `aur.yml` is dispatched
    - an unchanged release pushes nothing
    - `aur.yml` also retries a failed release-day publish
    - the keywords come from `packaging/aur/keywords` and are set on every run
    - a fix that needs a file the released tarball lacks waits for the next release (keep this sentence)
  - **"AUR setup, once" paragraph:** replace it:
    - the repository secret `AUR_SSH_KEY` holds the private key of an SSH key on the AUR account, without a passphrase
    - commits are unsigned, by `limen[bot]`
    - `packaging/aur/known_hosts` pins the AUR's host keys. When the AUR rotates them, the publish fails with "Host key
      verification failed", and the file gets the new keys from `ssh-keyscan`, checked against the fingerprints on the
      AUR's home page.
  - **The secrets paragraph:** list `AUR_SSH_KEY`.

- [ ] **Step 2: Update `docs/SPEC.md` §13**

  The bullet's last sentence becomes: "The shell self-test covers `publish.sh`, which publishes a release to the AUR
  from CI."

- [ ] **Step 3: Check**

  Run: `just lint`, and `grep -rn 'update.sh\|aur update' --include=*.md --include=*.yml --include=*.just . | grep -v
  superpowers/`. Expected: lint passes and the grep finds nothing.

- [ ] **Step 4: Commit**

  `docs: describe publishing to the AUR from CI`

## The User's Part

1. Add the repository secret `AUR_SSH_KEY` in Forgejo: the content of `~/.ssh/id_ed25519_aur`.
2. Merge the branch to `main`.
3. Dispatch `aur.yml` once. It should report the AUR already has `limen 0.6.0-1`, push nothing, and set the keywords.
   Check them with the AUR's API.
4. The next release publishes itself, and is the first push as `limen[bot]`.
5. Delete `~/Code/aur-limen`.
