# CI

Both workflows run in a Void Linux container, with the tools from `mise.toml` and Zig from a third-party package repository, as `test/vm/README.md` describes. The `aur` job of `ci.yml` runs in an Arch Linux container instead, with Arch's Zig.

| Workflow | Runs on | Runs what |
|---|---|---|
| `ci.yml` | push to `main`, every PR | lints, runs the unit tests, builds the release archive and runs the shell self-test, then the VM scenarios, and publishes the VM image on `main`, and the `aur` job builds and checks the AUR packages alongside |
| `release.yml` | manual dispatch on `main` | bumps the version from the release notes, lints and tests, packages and publishes releases |

**Release notes:** run `changie new` and commit the fragment it writes to `.changes/unreleased/` with the change it describes. `Added`, `Changed`, `Deprecated` and `Removed` bump the minor version, `Fixed` and `Security` bump the patch. Nothing bumps major; 1.0 is a deliberate `major` dispatch. `release.yml` turns the fragments into `.changes/vX.Y.Z.md` and `CHANGELOG.md`, sets the version in `build.zig.zon`, commits it as `chore(release): vX.Y.Z` and tags it.

**The AUR:** `packaging/aur/` holds the PKGBUILD of `limen`, `limen-mkinitcpio` and `limen-dracut`. After a release, `just aur update <clone>` writes the release's `PKGBUILD`, `.SRCINFO`, `limen.install`, `limen-dracut.hook` and `LICENSE` into the AUR clone, builds and checks them against the release's tarball in Podman, and commits them as `limen <version>-<pkgrel>`. It never pushes. Review the commit, then `git -C <clone> push origin master`. A packaging fix between releases goes the same way, after it is on `main`, and bumps `pkgrel`. A fix that needs a file the released tarball lacks waits for the next release.

**AUR setup, once:** run `ssh-keygen -f ~/.ssh/aur`, add the public key to the AUR account, and add a `Host aur.archlinux.org` block with `IdentityFile ~/.ssh/aur` and `User aur` to `~/.ssh/config`. Clone with `git -c init.defaultBranch=master clone ssh://aur@aur.archlinux.org/limen.git <clone>`, and expect its warning about an empty repository. Then set `git -C <clone> config user.name ...` and `user.email ...`, the identity every AUR commit carries, which can't be changed after a push. `update.sh` refuses a clone without them.

**Secrets and variables:** `VM_IMAGE_TOKEN`, `XBPS_MIRROR_URL` and `ARCH_MIRROR_URL` are described in `test/vm/README.md`. Both workflows install their tools with mise, which downloads them from GitHub with the read-only `MISE_GITHUB_TOKEN` secret, so the runner is not held to GitHub's anonymous rate limit. `release.yml` publishes with the job's own `FORGEJO_TOKEN` secret. It also publishes to Codeberg and GitHub with the `CODEBERG_RELEASE_TOKEN` and `GH_RELEASE_TOKEN` secrets, and skips each with a warning while its secret is unset. The mirror repository has the same path as this one unless the repository variable `MIRROR_REPOSITORY` names another.

**Backfilling a mirror:** put that release's archive in an empty directory and run `TOKEN=... GITHUB_REPOSITORY=owner/name .forgejo/scripts/publish-release.sh github vX.Y.Z <dir>` from a checkout that has the tag, with `codeberg` for Codeberg.

**Retrying a failed Forgejo publish:** rerunning `release.yml` stops at "Tag ... already exists", by design. Check out the tag, run `.forgejo/scripts/package.sh <dir>`, then `publish-release.sh forgejo vX.Y.Z <dir>` with `GITHUB_SERVER_URL`, `GITHUB_REPOSITORY` and `TOKEN` set.
