#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "test/vm/tests/testlib.sh"
# shellcheck source=packaging/aur/lib.sh
. packaging/aur/lib.sh

sha=$(printf 'ab%.0s' {1..32})
template=packaging/aur/PKGBUILD

printf 'const x = 1;\n    .version = "1.2.3",\n' >"$tmp/build.zig.zon"
t_eq 1.2.3 "$(aur_version "$tmp/build.zig.zon")" "aur_version reads the version line"
printf '    .name = .limen,\n' >"$tmp/no-version.zon"
t_fails "aur_version fails without a version line" aur_version "$tmp/no-version.zon"

aur_fill "$template" 1.2.3 4 "$sha" >"$tmp/PKGBUILD"
t_eq 1.2.3 "$(aur_field "$tmp/PKGBUILD" pkgver)" "aur_fill sets pkgver"
t_eq 4 "$(aur_field "$tmp/PKGBUILD" pkgrel)" "aur_fill sets pkgrel"
t_eq "$sha" "$(bash -c '. "$1"; echo "${sha256sums[0]}"' _ "$tmp/PKGBUILD")" "aur_fill sets the checksum"
t_fails "aur_fill leaves no placeholder" grep -q '@[A-Z0-9]*@' "$tmp/PKGBUILD"
t_eq https://code.hosaka.cc/hosaka/limen/archive/v1.2.3.tar.gz "$(aur_source_url "$tmp/PKGBUILD")" \
  "aur_source_url prints the download address"
t_eq limen-1.2.3.tar.gz "$(bash -c '. "$1"; echo "${source[0]%%::*}"' _ "$tmp/PKGBUILD")" \
  "the tarball is named after the base and the version"

grep -v '@SHA256@' "$template" >"$tmp/no-sha"
t_fails "aur_fill fails without the checksum placeholder" aur_fill "$tmp/no-sha" 1.2.3 4 "$sha"
cat "$template" "$template" >"$tmp/twice"
t_fails "aur_fill fails on a repeated placeholder" aur_fill "$tmp/twice" 1.2.3 4 "$sha"
t_eq "" "$(aur_fill "$tmp/twice" 1.2.3 4 "$sha" 2>/dev/null || true)" "aur_fill prints nothing on failure"
t_fails "aur_field fails on a missing name" aur_field "$tmp/PKGBUILD" nothing
t_eq aur@aur.archlinux.org "$(aur_ssh_destination ssh://aur@aur.archlinux.org/limen.git)" \
  "aur_ssh_destination of the default remote"
t_fails "aur_ssh_destination refuses a path" aur_ssh_destination /srv/limen.git

ci=$(aur_image .forgejo/workflows/ci.yml)
t_eq "$ci" "$(aur_image .forgejo/workflows/release.yml)" "release.yml pins CI's Arch image"
t_eq "$ci" "$(aur_image .forgejo/workflows/aur.yml)" "aur.yml pins CI's Arch image"
t_fails "aur_image fails without an Arch image line" aur_image "$tmp/no-version.zon"
t_done
