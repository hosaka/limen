#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "test/vm/tests/testlib.sh"
# shellcheck source=packaging/aur/lib.sh
. packaging/aur/lib.sh

# Any attempt to sign a commit fails.
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
git config --global user.name "Global Name"
git config --global user.email "global@example.invalid"
git config --global init.defaultBranch master
git config --global commit.gpgsign true
git config --global gpg.program false

src=$PWD
repo=$tmp/repo
mkdir -p "$repo/packaging/aur" "$repo/test/vm" "$tmp/bin" "$tmp/remotes"
for f in publish.sh lib.sh PKGBUILD limen.install limen-dracut.hook LICENSE keywords known_hosts; do
  cp "$src/packaging/aur/$f" "$repo/packaging/aur/$f"
done
cp "$src/test/vm/log.sh" "$repo/test/vm/log.sh"
printf '    .version = "1.2.3",\n' >"$repo/build.zig.zon"
cat >"$repo/packaging/aur/check.sh" <<STUB
#!/bin/bash
echo "\$*" >>"$tmp/check.log"
echo "\${AUR_SSH_KEY+set}" >>"$tmp/check-key.log"
[ ! -e "$tmp/check-fails" ] || exit 1
if [ -e "$tmp/check-empty" ]; then : >"\$1/.SRCINFO"; else echo "pkgbase = limen" >"\$1/.SRCINFO"; fi
STUB
chmod +x "$repo/packaging/aur/publish.sh" "$repo/packaging/aur/check.sh"
git -C "$repo" init -q
git -C "$repo" add -A
git -C "$repo" -c commit.gpgsign=false commit -q -m "release"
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
cat >"$tmp/bin/ssh" <<STUB
#!/bin/bash
echo "\$*" >>"$tmp/ssh.log"
echo "\${AUR_SSH_KEY+set}" >>"$tmp/ssh-key.log"
while [ \$# -gt 0 ]; do
  case \$1 in
    -i) cp "\$2" "$tmp/seen-key"; stat -c %a "\$2" >>"$tmp/key-mode.log"; shift 2 ;;
    -o | -p) shift 2 ;;
    --) shift; break ;;
    -*) shift ;;
    *) break ;;
  esac
done
destination=\$1
shift
command="\$*"
case \$command in
  git-upload-pack* | git-receive-pack*)
    path=\${command#* }
    path=\${path//\'/}
    exec "\${command%% *}" "$tmp/remotes/\$(basename "\$path")"
    ;;
  set-keywords*)
    echo "\$destination \$command" >>"$tmp/keywords.log"
    [ ! -e "$tmp/keywords-fails" ] || exit 1
    ;;
esac
STUB
chmod +x "$tmp/bin/curl" "$tmp/bin/ssh"
export PATH="$tmp/bin:$PATH"

printf 'first tarball\n' >"$tmp/tarball"
git init -q --bare "$tmp/remotes/limen.git"

publish="$repo/packaging/aur/publish.sh"
export FORGEJO_URL=https://code.example.invalid:3000
AUR_SSH_KEY="$(printf 'KEY-TEXT')"
export AUR_SSH_KEY
export AUR_REMOTE=ssh://aur@aur.example.invalid/limen.git

remote() { printf '%s\n' "$tmp/remotes/$1.git"; }
pushed() { git -C "$(remote "$1")" rev-list --count --all; }
subject() { git -C "$(remote "$1")" log -1 --format=%s master; }
files() { git -C "$(remote "$1")" show --name-only --format= master | LC_ALL=C sort; }
pushed_sha() { git -C "$(remote "$1")" show master:PKGBUILD | bash -c '. /dev/stdin; echo "${sha256sums[0]}"'; }
calls() {
  local log=$tmp/curl.log
  [ "$1" = curl ] || log=$tmp/keywords.log
  if [ -e "$log" ]; then wc -l <"$log"; else echo 0; fi
}
keywords_call() { tail -n1 "$tmp/keywords.log"; }
tarball_sha() { sha256sum "$tmp/tarball" | cut -d' ' -f1; }

mkremote() {
  git init -q --bare "$tmp/remotes/$1.git"
  git clone -q "$tmp/remotes/$1.git" "$tmp/work-$1" 2>/dev/null
  cp "$2" "$tmp/work-$1/PKGBUILD"
  git -C "$tmp/work-$1" add PKGBUILD
  git -C "$tmp/work-$1" -c commit.gpgsign=false commit -q -m "$1"
  git -C "$tmp/work-$1" push -q origin master 2>/dev/null
}

t_fails "publish refuses without AUR_SSH_KEY" env -u AUR_SSH_KEY "$publish"
t_fails "publish refuses without FORGEJO_URL" env -u FORGEJO_URL "$publish"
git -C "$repo" tag -d v1.2.3 >/dev/null
t_fails "publish refuses without the release's tag" "$publish"
git -C "$repo" tag v1.2.3
t_eq 0 "$(pushed limen)" "refusals push nothing"
t_eq 0 "$(calls curl)" "refusals download nothing"
t_eq 0 "$(calls set-keywords)" "refusals set no keywords"

t_ok "publish pushes a first version" bash -c '
  env GIT_AUTHOR_NAME=Env GIT_AUTHOR_EMAIL=env@example.invalid \
    GIT_COMMITTER_NAME=Env GIT_COMMITTER_EMAIL=env@example.invalid "$1" 2>&1 | tee "$2"
  exit "${PIPESTATUS[0]}"' _ "$publish" "$tmp/publish.out"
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
t_eq "" "$(cat "$tmp/check-key.log" "$tmp/ssh-key.log" | tr -d '\n')" "check.sh and ssh never see AUR_SSH_KEY"
t_ok "check.sh and ssh both ran" test -s "$tmp/check-key.log" -a -s "$tmp/ssh-key.log"
t_eq 600 "$(sort -u "$tmp/key-mode.log")" "ssh only gets a private key file"
for option in IdentitiesOnly=yes UpdateHostKeys=no BatchMode=yes; do
  t_eq 0 "$(grep -vc -- "$option" "$tmp/ssh.log" || :)" "every ssh call sets $option"
  t_ok "the set-keywords call sets $option" bash -c 'grep -- " set-keywords " "$1" | tail -n1 | grep -q -- "$2"' _ "$tmp/ssh.log" "$option"
done
t_eq "$(aur_source_url <(aur_fill packaging/aur/PKGBUILD 1.2.3 1 x))" "$(head -n1 "$tmp/curl.log")" \
  "the tarball comes from the PKGBUILD's url"
t_eq "aur@aur.example.invalid set-keywords limen boot dracut entry hook initramfs limine mkinitcpio restore rollback snapper snapshot" \
  "$(keywords_call)" "the keywords are set after the push"

t_ok "publish finds an unchanged release published" "$publish"
t_eq 1 "$(pushed limen)" "an unchanged release pushes nothing"
t_eq 2 "$(calls set-keywords)" "an unchanged release still sets the keywords"

echo "# changed" >>"$repo/packaging/aur/limen.install"
t_ok "publish bumps pkgrel for a packaging change" "$publish"
t_eq "limen 1.2.3-2" "$(subject limen)" "a packaging change is pkgrel 2"
printf 'second tarball\n' >"$tmp/tarball"
t_ok "publish bumps pkgrel for a new tarball" "$publish"
t_eq "limen 1.2.3-3" "$(subject limen)" "a new tarball is pkgrel 3"
t_eq "$(tarball_sha)" "$(pushed_sha limen)" "the new checksum replaces the old one"

keywords_before=$(calls set-keywords)
touch "$tmp/check-fails"
echo "# again" >>"$repo/packaging/aur/limen.install"
t_fails "a failed check stops the publish" "$publish"
t_eq 3 "$(pushed limen)" "a failed check pushes nothing"
t_eq "$keywords_before" "$(calls set-keywords)" "a failed check sets no keywords"
rm "$tmp/check-fails"

touch "$tmp/check-empty"
t_fails "an empty .SRCINFO stops the publish" "$publish"
t_ok "the empty .SRCINFO is named" bash -c '"$1" 2>&1 | grep -q "wrote no .SRCINFO"' _ "$publish"
t_eq 3 "$(pushed limen)" "an empty .SRCINFO pushes nothing"
t_eq "$keywords_before" "$(calls set-keywords)" "an empty .SRCINFO sets no keywords"
rm "$tmp/check-empty"

sha=$(printf 'ab%.0s' {1..32})
mkremote newer <(aur_fill packaging/aur/PKGBUILD 9.9.9 1 "$sha")
sed 's/^pkgbase=.*/pkgbase=other/' <(aur_fill packaging/aur/PKGBUILD 1.2.3 1 "$sha") >"$tmp/other-pkgbuild"
mkremote foreign "$tmp/other-pkgbuild"
mkremote badrel <(aur_fill packaging/aur/PKGBUILD 1.2.3 x "$sha")
refusal() { env AUR_REMOTE="ssh://aur@aur.example.invalid/$1.git" "$publish" 2>&1 || :; }
curl_before=$(calls curl)
t_fails "publish refuses a newer version on the AUR" env AUR_REMOTE=ssh://aur@aur.example.invalid/newer.git "$publish"
t_fails "publish refuses another package's repository" env AUR_REMOTE=ssh://aur@aur.example.invalid/foreign.git "$publish"
t_ok "the newer version is named" bash -c 'grep -q "newer than" <<<"$1"' _ "$(refusal newer)"
t_ok "the other package is named" bash -c 'grep -q "is not for limen" <<<"$1"' _ "$(refusal foreign)"
t_eq 1 "$(pushed newer)" "a newer version on the AUR gets no commit"
t_eq 1 "$(pushed foreign)" "another package's repository gets no commit"
t_eq "$curl_before" "$(calls curl)" "those refusals download nothing"
t_eq "$keywords_before" "$(calls set-keywords)" "those refusals set no keywords"

t_fails "publish refuses a pkgrel that is not a number" env AUR_REMOTE=ssh://aur@aur.example.invalid/badrel.git "$publish"
t_ok "the pkgrel is named" bash -c 'grep -q "is not a number" <<<"$1"' _ "$(refusal badrel)"
t_eq 1 "$(pushed badrel)" "a pkgrel that is not a number gets no commit"
t_eq "$keywords_before" "$(calls set-keywords)" "a pkgrel that is not a number sets no keywords"

touch "$tmp/keywords-fails"
t_fails "a failed set-keywords fails the run" "$publish"
rm "$tmp/keywords-fails"
t_eq "limen 1.2.3-4" "$(subject limen)" "the push before the failed set-keywords stays"
t_ok "a retry sets the keywords" "$publish"
t_eq 4 "$(pushed limen)" "a retry pushes nothing new"
t_eq "aur@aur.example.invalid set-keywords limen boot dracut entry hook initramfs limine mkinitcpio restore rollback snapper snapshot" \
  "$(keywords_call)" "a retry sets the keywords"

printf '    .version = "1.2.4",\n' >"$repo/build.zig.zon"
git -C "$repo" -c commit.gpgsign=false commit -q -am "next"
git -C "$repo" tag v1.2.4
t_ok "publish starts a new version at pkgrel 1" "$publish"
t_eq "limen 1.2.4-1" "$(subject limen)" "a new version is pkgrel 1"

t_done
