#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"
# shellcheck source=test/vm/lib.sh
. test/vm/lib.sh
# shellcheck source=test/vm/void/lib.sh
. test/vm/void/lib.sh

t_eq "$(
  cat <<'EOF'
# BEGIN limen kernels
/Void Linux
    comment: kernel 6.18.67_1
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: ${CMDLINE}
/Void Linux (older kernels)
//6.12.121_1
    protocol: linux
    path: boot():/vmlinuz-6.12.121_1
    module_path: boot():/initramfs-6.12.121_1.img
    cmdline: ${CMDLINE}
# END limen kernels
EOF
)" "$(void_expected_block 6.18.67_1 6.12.121_1)" "expected block with an older kernel"
conf=$'timeout: 3\n\n# BEGIN limen kernels\n/X\n# END limen kernels\n\n/Void Linux (hand-written)\n    protocol: linux'
t_eq $'timeout: 3\n\n\n/Void Linux (hand-written)\n    protocol: linux' "$(void_strip_block <<<"$conf")" "strip_block keeps everything outside the block"
plain=$'timeout: 3\n\n/Void Linux (hand-written)\n    protocol: linux'
t_eq $'timeout: 3\n\n${CMDLINE}=root=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n/Void Linux (hand-written)\n    protocol: linux' "$(void_after_init 'root=x rw' <<<"$plain")" "after_init inserts above the first entry"
t_eq "$(
  cat <<'EOF'
# BEGIN limen kernels
/Void Linux
    comment: kernel 6.18.67_1
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: ${CMDLINE}
# END limen kernels
EOF
)" "$(void_expected_block 6.18.67_1)" "expected block with one kernel"

# Through files, not $(…) or <<<, which would hide a lost or added final newline.
t_same_bytes() {
  local name=$1 expected=$2 input=$3
  shift 3
  printf '%s' "$expected" >"$tmp/expected"
  printf '%s' "$input" | "$@" >"$tmp/actual" || true
  t_ok "$name" cmp -s "$tmp/expected" "$tmp/actual"
}
entry=$'/Void Linux (hand-written)\n    protocol: linux'
setup=$'${CMDLINE}=root=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n'
block=$(void_expected_block 6.18.67_1)
t_same_bytes "after_init keeps a trailing blank line" \
  "timeout: 3"$'\n\n'"$setup"$'\n'"$entry"$'\n\n' "timeout: 3"$'\n\n'"$entry"$'\n\n' void_after_init 'root=x rw'
t_same_bytes "after_init adds no blank line after a single blank line at the start" \
  $'\n'"$setup"$'\n'"$entry" $'\n'"$entry" void_after_init 'root=x rw'
t_same_bytes "after_init adds no blank line at the start of the file" \
  "$setup"$'\n'"$entry" "$entry" void_after_init 'root=x rw'
t_same_bytes "after_init keeps a missing final newline" \
  "timeout: 3"$'\n\n'"$setup"$'\n'"$entry" "timeout: 3"$'\n\n'"$entry" void_after_init 'root=x rw'
t_same_bytes "fill_block fills the block where it is and keeps the final newline" \
  "timeout: 3"$'\n\n${CMDLINE}=root=x rw\n\n'"$block"$'\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n'"$entry"$'\n' \
  "timeout: 3"$'\n\n'"$setup"$'\n'"$entry"$'\n' void_fill_block 6.18.67_1
t_same_bytes "fill_block fills a block below the entry and keeps a missing final newline" \
  "$entry"$'\n'"$block" "$entry"$'\n# BEGIN limen kernels\n# END limen kernels' void_fill_block 6.18.67_1
t_same_bytes "fill_block replaces a filled block and keeps what follows" \
  "timeout: 3"$'\n\n'"$(void_expected_block 6.18.67_1)"$'\n\n'"$entry"$'\n' \
  "timeout: 3"$'\n\n'"$(void_expected_block 6.18.67_1 6.12.121_1)"$'\n\n'"$entry"$'\n' void_fill_block 6.18.67_1

mountinfo='24 1 0:22 /@snapshots/5/snapshot /run/rootfsbase ro,noatime shared:1 - btrfs /dev/vda2 ro,subvol=/@snapshots/5/snapshot
26 1 0:31 / / rw,noatime shared:2 - overlay LiveOS_rootfs rw,lowerdir=/run/rootfsbase,upperdir=/run/overlayfs/rootfs
30 26 0:22 /@snapshots /.snapshots rw,noatime shared:3 - btrfs /dev/vda2 rw,subvol=/@snapshots'
t_eq overlay "$(mount_field "$mountinfo" / -3)" "mount_field counts from the end of the line"
t_eq /@snapshots/5/snapshot "$(mount_field "$mountinfo" /run/rootfsbase 4)" "mount_field counts from the start of the line"
t_eq "" "$(mount_field "$mountinfo" /home 4)" "mount_field prints nothing for a mount point without a mount"
t_eq /@ "$(mount_field "$mountinfo"$'\n''31 26 0:22 /@ / rw shared:4 - btrfs /dev/vda2 rw,subvol=/@' / 4)" \
  "mount_field takes the topmost mount at the mount point"

snapshots_conf=$'# BEGIN limen snapshots\n/Void Linux snapshots\n    comment: overlay\n//12  2026-12-08 20:40 UTC  twelve\n    protocol: linux\n//1  2026-12-08 20:39 UTC  one\n    protocol: linux\n# END limen snapshots\n\n/Void Linux (hand-written)\n    protocol: linux'
vm_ok() {
  printf '%s\n' "$snapshots_conf"
}
t_eq $'//12  2026-12-08 20:40 UTC  twelve\n    protocol: linux' "$(void_snapshot_entry 12)" "snapshot_entry ends at the next entry"
t_eq $'//1  2026-12-08 20:39 UTC  one\n    protocol: linux' "$(void_snapshot_entry 1)" "snapshot_entry ends at the end of the block"
t_eq "" "$(void_snapshot_entry 2)" "snapshot_entry prints nothing for a snapshot without an entry"
t_done
