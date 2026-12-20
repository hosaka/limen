#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "test/vm/tests/testlib.sh"
# shellcheck source=packaging/aur/lib.sh
. packaging/aur/lib.sh

export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
git config --global user.name "Global Name"
git config --global user.email "global@example.invalid"
git config --global init.defaultBranch master

src=$PWD
repo=$tmp/repo
mkdir -p "$repo/packaging/aur" "$repo/test/vm" "$tmp/bin"
for f in update.sh lib.sh PKGBUILD limen.install limen-dracut.hook LICENSE; do
  cp "$src/packaging/aur/$f" "$repo/packaging/aur/$f"
done
cp "$src/test/vm/log.sh" "$repo/test/vm/log.sh"
printf '    .version = "1.2.3",\n' >"$repo/build.zig.zon"
cat >"$repo/packaging/aur/container.sh" <<STUB
#!/bin/bash
echo "\$*" >>"$tmp/container.log"
[ ! -e "$tmp/check-fails" ] || exit 1
echo "pkgbase = limen" >"\$2/.SRCINFO"
STUB
chmod +x "$repo/packaging/aur/update.sh" "$repo/packaging/aur/container.sh"
git -C "$repo" init -q
git -C "$repo" add -A
git -C "$repo" commit -q -m "release"
git -C "$repo" tag v1.2.3

cat >"$tmp/bin/curl" <<STUB
#!/bin/bash
out=''
while [ \$# -gt 1 ]; do
  case \$1 in
    -o) out=\$2 ;;
  esac
  shift
done
echo "\$1" >>"$tmp/curl.log"
cp "$tmp/tarball" "\$out"
STUB
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"

printf 'first tarball\n' >"$tmp/tarball"
git init -q --bare "$tmp/remote.git"

update="$repo/packaging/aur/update.sh"

mkclone() {
  git -c init.defaultBranch=master clone -q "$tmp/remote.git" "$tmp/$1" 2>/dev/null
  git -C "$tmp/$1" config user.name "Clone Name"
  git -C "$tmp/$1" config user.email "clone@example.invalid"
}
commits() { git -C "$1" rev-list --count HEAD 2>/dev/null || echo 0; }
head_subject() { git -C "$1" log -1 --format=%s; }
tarball_sha() { sha256sum "$tmp/tarball" | cut -d' ' -f1; }
clone_sha() { bash -c '. "$1"; echo "${sha256sums[0]}"' _ "$1/PKGBUILD"; }

mkclone clone
clone=$tmp/clone

printf '    .version = "9.9.9",\n' >"$repo/build.zig.zon"
t_fails "update refuses without the release's tag" "$update" "$clone"
t_eq 0 "$(commits "$clone")" "a missing tag leaves the clone without a commit"
printf '    .version = "1.2.3",\n' >"$repo/build.zig.zon"

mkclone noident
git -C "$tmp/noident" config --unset user.name
git -C "$tmp/noident" config --unset user.email
t_fails "update refuses a clone without its own name and e-mail" "$update" "$tmp/noident"
t_eq 0 "$(commits "$tmp/noident")" "a clone without identity has no commit"

mkclone wrongbranch
git -C "$tmp/wrongbranch" checkout -q -b main
t_fails "update refuses a clone that is not on master" "$update" "$tmp/wrongbranch"
t_eq 0 "$(commits "$tmp/wrongbranch")" "a clone on main has no commit"

sha=$(printf "ab%.0s" {1..32})
mkclone newer
aur_fill packaging/aur/PKGBUILD 2.0.0 1 "$sha" >"$tmp/newer/PKGBUILD"
git -C "$tmp/newer" add PKGBUILD
git -C "$tmp/newer" commit -q -m "newer"
t_fails "update refuses a clone with a newer version" "$update" "$tmp/newer"
t_eq 1 "$(commits "$tmp/newer")" "a clone with a newer version has no new commit"

mkclone foreign
sed 's/^pkgbase=.*/pkgbase=other/' packaging/aur/PKGBUILD >"$tmp/foreign/PKGBUILD"
git -C "$tmp/foreign" add PKGBUILD
git -C "$tmp/foreign" commit -q -m "other"
t_fails "update refuses a clone of another package" "$update" "$tmp/foreign"
t_eq 1 "$(commits "$tmp/foreign")" "a clone of another package has no new commit"

mkclone dirty
touch "$tmp/dirty/stray"
t_fails "update refuses a clone with uncommitted changes" "$update" "$tmp/dirty"
t_eq 0 "$(commits "$tmp/dirty")" "a dirty clone has no commit"
t_eq 0 "$([ -e "$tmp/curl.log" ] && echo 1 || echo 0)" "refusals download nothing"

t_ok "update commits a first version" env GIT_AUTHOR_NAME=Env GIT_AUTHOR_EMAIL=env@example.invalid \
  GIT_COMMITTER_NAME=Env GIT_COMMITTER_EMAIL=env@example.invalid "$update" "$clone"
t_eq "limen 1.2.3-1" "$(head_subject "$clone")" "the first version is pkgrel 1"
t_eq "Clone Name <clone@example.invalid> Clone Name <clone@example.invalid>" \
  "$(git -C "$clone" log -1 --format='%an <%ae> %cn <%ce>')" "the clone's identity wins over the environment"
t_eq ".SRCINFO
LICENSE
PKGBUILD
limen-dracut.hook
limen.install" "$(git -C "$clone" show --name-only --format= | LC_ALL=C sort)" "the commit holds the five files"
t_eq 1.2.3 "$(aur_field "$clone/PKGBUILD" pkgver)" "the clone's pkgver"
t_eq 1 "$(aur_field "$clone/PKGBUILD" pkgrel)" "the clone's pkgrel"
t_eq "$(tarball_sha)" "$(clone_sha "$clone")" "the clone has the tarball's checksum"
t_eq https://code.hosaka.cc/hosaka/limen/archive/v1.2.3.tar.gz "$(head -n1 "$tmp/curl.log")" "the release tarball is downloaded"
t_eq check.sh "$(head -n1 "$tmp/container.log" | cut -d' ' -f1)" "the check runs in the container"
t_eq "" "$(git -C "$tmp/remote.git" branch --list master)" "nothing is pushed"
t_eq "" "$(git -C "$clone" status --porcelain)" "the clone is clean"

before=$(commits "$clone")
t_ok "update stops when the clone already has this release" "$update" "$clone"
t_eq "$before" "$(commits "$clone")" "no commit for an unchanged release"

echo "# changed" >>"$repo/packaging/aur/limen.install"
t_ok "update bumps pkgrel when the packaging changes" "$update" "$clone"
t_eq "limen 1.2.3-2" "$(head_subject "$clone")" "the packaging change is pkgrel 2"

printf 'second tarball\n' >"$tmp/tarball"
t_ok "update bumps pkgrel when the tarball changes" "$update" "$clone"
t_eq "limen 1.2.3-3" "$(head_subject "$clone")" "the tarball change is pkgrel 3"
t_eq "$(tarball_sha)" "$(clone_sha "$clone")" "the new checksum replaces the old one"

head=$(git -C "$clone" rev-parse HEAD)
touch "$tmp/check-fails"
echo "# again" >>"$repo/packaging/aur/limen.install"
t_fails "a failed check leaves the clone as it was" "$update" "$clone"
t_eq "$head" "$(git -C "$clone" rev-parse HEAD)" "the failed check adds no commit"
t_eq "" "$(git -C "$clone" status --porcelain)" "the failed check leaves the work tree clean"
rm "$tmp/check-fails"

mkclone nocommit
printf '#!/bin/sh\nexit 1\n' >"$tmp/nocommit/.git/hooks/pre-commit"
chmod +x "$tmp/nocommit/.git/hooks/pre-commit"
t_fails "update fails when the commit fails" "$update" "$tmp/nocommit"
t_eq 0 "$(commits "$tmp/nocommit")" "the failed commit adds none"
t_eq 5 "$(git -C "$tmp/nocommit" diff --cached --name-only | grep -c .)" "the failed commit leaves the files staged"

printf '    .version = "1.2.4",\n' >"$repo/build.zig.zon"
git -C "$repo" commit -q -am "next"
git -C "$repo" tag v1.2.4
t_ok "update starts a new version at pkgrel 1" "$update" "$clone"
t_eq "limen 1.2.4-1" "$(head_subject "$clone")" "a new version is pkgrel 1"
t_eq 1.2.4 "$(aur_field "$clone/PKGBUILD" pkgver)" "the clone's pkgver follows"

mkclone relative
t_ok "update takes a clone path relative to the working directory" bash -c 'cd "$1" && "$2" relative' _ "$tmp" "$update"
t_eq "limen 1.2.4-1" "$(head_subject "$tmp/relative")" "the relative clone has its commit"

t_done
