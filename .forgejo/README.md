# CI

`ci.yml`, `release.yml` and `fuzz.yml` run in a Void Linux container, with the tools from `mise.toml` (`fuzz.yml` installs only `just`) and Zig from a third-party package repository, as `test/vm/README.md` describes. The `aur` jobs of `ci.yml` and `release.yml`, and `aur.yml`, run in an Arch Linux container instead, with Arch's Zig.

| Workflow | Runs on | Runs what |
|---|---|---|
| `ci.yml` | push to `main`, every PR | lints, runs the unit tests, builds the release archive and runs the shell self-test, then the VM scenarios, and publishes the VM image on `main`. Alongside, the `aur` job builds and checks the AUR packages |
| `release.yml` | manual dispatch on `main` | bumps the version from the release notes, lints and tests, packages and publishes releases, then publishes to the AUR once the release is pushed |
| `aur.yml` | manual dispatch on `main` | publishes the version in `build.zig.zon` to the AUR, for a packaging fix or a retry |
| `fuzz.yml` | weekly, Sundays 18:00 UTC, and manual dispatch | fuzzes main with `just fuzz run 500K`, and uploads the input of a crash |

**Release notes:** run `changie new` and commit the fragment it writes to `.changes/unreleased/` with the change it describes. `Added`, `Changed`, `Deprecated` and `Removed` bump the minor version, `Fixed` and `Security` bump the patch. Nothing bumps major; 1.0 is a deliberate `major` dispatch. `release.yml` turns the fragments into `.changes/vX.Y.Z.md` and `CHANGELOG.md`, sets the version in `build.zig.zon`, commits it as `chore(release): vX.Y.Z` and tags it.

**The AUR:** `packaging/aur/` holds the PKGBUILD of `limen`, `limen-mkinitcpio` and `limen-dracut`. After a release, the `aur` job of `release.yml` runs `packaging/aur/publish.sh`, which builds and checks the packages against the release's tarball and pushes `limen <version>-1` to the AUR. A packaging fix on `main` goes out as the next `pkgrel` when `aur.yml` is dispatched. Nothing is pushed when the AUR already has the same files for the release. `aur.yml` also retries a publish that failed on release day. The keywords come from `packaging/aur/keywords` and are set on every run that publishes or finds the release already published. A fix that needs a file the released tarball lacks waits for the next release.

**AUR setup, once:** the repository secret `AUR_SSH_KEY` holds the private key of an SSH key on the AUR account, without a passphrase. Commits are unsigned, by `limen[bot]`. `packaging/aur/known_hosts` pins the AUR's host keys. When the AUR rotates them, the publish fails with "Host key verification failed", and the file gets the new keys from `ssh-keyscan`, checked against the fingerprints on the AUR's home page.

**Secrets and variables:** `VM_IMAGE_TOKEN`, `XBPS_MIRROR_URL` and `ARCH_MIRROR_URL` are described in `test/vm/README.md`. `AUR_SSH_KEY` is described under the AUR setup, and the AUR jobs fail without it. `ci.yml`, `release.yml` and `fuzz.yml` (only `just`) install their tools with mise, which downloads them from GitHub with the read-only `MISE_GITHUB_TOKEN` secret, so the runner is not held to GitHub's anonymous rate limit. `release.yml` publishes with the job's own `FORGEJO_TOKEN` secret. It also publishes to Codeberg and GitHub with the `CODEBERG_RELEASE_TOKEN` and `GH_RELEASE_TOKEN` secrets, and skips each with a warning while its secret is unset. The mirror repository has the same path as this one unless the repository variable `MIRROR_REPOSITORY` names another.

**Backfilling a mirror:** put that release's archive in an empty directory and run `TOKEN=... GITHUB_REPOSITORY=owner/name .forgejo/scripts/publish-release.sh github vX.Y.Z <dir>` from a checkout that has the tag, with `codeberg` for Codeberg.

**Retrying a failed Forgejo publish:** rerunning `release.yml` stops at "Tag ... already exists", by design. Check out the tag, run `.forgejo/scripts/package.sh <dir>`, then `publish-release.sh forgejo vX.Y.Z <dir>` with `GITHUB_SERVER_URL`, `GITHUB_REPOSITORY` and `TOKEN` set.
