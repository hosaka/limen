#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)
U=$(arch_repo_version linux)
[ "$V" != "$U" ] || fail "the local repository's linux is at $U, the installed one's version" || exit 1

arch_install_snapshot_support
arch_snap_pac_on
arch_install_local linux
arch_assert_hook_clean
installed=$(arch_kernel_version linux)
assert_eq "$U" "$installed" "the installed version of linux after the upgrade"

# The upgrade is the only transaction with snap-pac on, so its pair is the only pre and post snapshot.
snapshots=$(vm_ok "snapper -c root --csvout list --columns number,type,pre-number")
pre=$(awk -F , '$2 == "pre" { print $1 }' <<<"$snapshots")
[[ $pre =~ ^[0-9]+$ ]] || fail "no single pre snapshot in: $snapshots" || exit 1
post=$(awk -F , -v pre="$pre" '$2 == "post" && $3 == pre { print $1 }' <<<"$snapshots")
[[ $post =~ ^[0-9]+$ ]] || fail "no single post snapshot of pre snapshot $pre in: $snapshots" || exit 1

for pair in "$pre $V" "$post $U"; do
  read -r number version <<<"$pair"
  entry=$(snapshot_entry "$number")
  [ -n "$entry" ] || fail "snapshot $number has no entry" || exit 1
  kernel=$(vm_ok "sed -n 's/^kernel //p' /boot/limen/records/$number")
  assert_eq "$version" "$kernel" "the kernel in the record of snapshot $number"
done
