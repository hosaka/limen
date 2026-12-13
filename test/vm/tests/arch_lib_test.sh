#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"
# shellcheck source=test/vm/lib.sh
. test/vm/lib.sh
# shellcheck source=test/vm/arch/lib.sh
. test/vm/arch/lib.sh

t_eq "$(
  cat <<'EOF'
# BEGIN limen kernels
/Arch Linux
    comment: kernel 7.3.7-arch1-1 (linux)
    protocol: linux
    path: boot():/vmlinuz-linux
    module_path: boot():/initramfs-linux.img
    cmdline: ${CMDLINE}
# END limen kernels
EOF
)" "$(arch_expected_block linux 7.3.7-arch1-1)" "expected block with one kernel"
t_eq "$(
  cat <<'EOF'
# BEGIN limen kernels
/Arch Linux
    comment: kernel 7.3.7-arch1-1 (linux)
    protocol: linux
    path: boot():/vmlinuz-linux
    module_path: boot():/initramfs-linux.img
    cmdline: ${CMDLINE}
/Arch Linux (other kernels)
//linux-lts
    comment: kernel 6.18.67-1-lts
    protocol: linux
    path: boot():/vmlinuz-linux-lts
    module_path: boot():/initramfs-linux-lts.img
    cmdline: ${CMDLINE}
//linux-zen
    comment: kernel 6.18.6-zen1-1-zen
    protocol: linux
    path: boot():/vmlinuz-linux-zen
    module_path: boot():/initramfs-linux-zen.img
    cmdline: ${CMDLINE}
# END limen kernels
EOF
)" "$(arch_expected_block linux 7.3.7-arch1-1 linux-lts 6.18.67-1-lts linux-zen 6.18.6-zen1-1-zen)" \
  "expected block with other kernels"
t_fails "expected block refuses a pkgbase without its version" arch_expected_block linux 7.3.7-arch1-1 linux-lts
t_fails "expected block refuses no kernel" arch_expected_block

plain=$'timeout: 3\n\n/Arch Linux (hand-written)\n    protocol: linux'
inserted=$'timeout: 3\n\n${CMDLINE}=root=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n'
t_eq "$inserted"$'/Arch Linux (hand-written)\n    protocol: linux' "$(after_init 'root=x rw' <<<"$plain")" \
  "after_init inserts above the first entry"

# Through files, not $(…) or <<<, which would hide a lost or added final newline.
t_same_bytes() {
  local name=$1 expected=$2 input=$3
  shift 3
  printf '%s' "$expected" >"$tmp/expected"
  printf '%s' "$input" | "$@" >"$tmp/actual" || true
  t_ok "$name" cmp -s "$tmp/expected" "$tmp/actual"
}
entry=$'/Arch Linux (hand-written)\n    protocol: linux'
setup=$'${CMDLINE}=root=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n'
kernels_setup=$'${CMDLINE}=root=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n'
block=$(arch_expected_block linux 7.3.7-arch1-1)
t_same_bytes "after_init keeps a trailing blank line" \
  "timeout: 3"$'\n\n'"$setup"$'\n'"$entry"$'\n\n' "timeout: 3"$'\n\n'"$entry"$'\n\n' after_init 'root=x rw'
t_same_bytes "after_init adds a blank line after a line that is not blank" \
  $'timeout: 3\n\n'"$setup"$'\n'"$entry"$'\n' $'timeout: 3\n'"$entry"$'\n' after_init 'root=x rw'
t_same_bytes "after_init adds no blank line at the start of the file" \
  "$setup"$'\n'"$entry" "$entry" after_init 'root=x rw'
t_same_bytes "after_init keeps a missing final newline" \
  "timeout: 3"$'\n\n'"$setup"$'\n'"$entry" "timeout: 3"$'\n\n'"$entry" after_init 'root=x rw'
t_same_bytes "fill_block fills the block where it is and keeps the final newline" \
  "timeout: 3"$'\n\n${CMDLINE}=root=x rw\n\n'"$block"$'\n\n'"$entry"$'\n' \
  "timeout: 3"$'\n\n'"$kernels_setup"$'\n'"$entry"$'\n' arch_fill_block linux 7.3.7-arch1-1
t_same_bytes "fill_block replaces a filled block and keeps what follows" \
  "timeout: 3"$'\n\n'"$block"$'\n\n'"$entry"$'\n' \
  "timeout: 3"$'\n\n'"$(arch_expected_block linux 7.3.7-arch1-1 linux-lts 6.18.67-1-lts)"$'\n\n'"$entry"$'\n' \
  arch_fill_block linux 7.3.7-arch1-1
t_fails "fill_block fails for a pkgbase without its version" arch_fill_block linux <<<"$kernels_setup"

file_list=$'/usr/\n/usr/lib/modules/\n/usr/lib/modules/7.3.7-arch1-1/\n/usr/lib/modules/7.3.7-arch1-1/pkgbase\n/usr/lib/modules/7.3.7-arch1-1/vmlinuz\n/usr/lib/modules/7.3.7-arch1-1/kernel/vmlinuz'
t_eq 7.3.7-arch1-1 "$(arch_vmlinuz_version <<<"$file_list")" "vmlinuz_version takes the modules directory of vmlinuz"
t_fails "vmlinuz_version fails without a vmlinuz" \
  arch_vmlinuz_version <<<$'/usr/\n/usr/lib/modules/7.3.7-arch1-1/pkgbase'

vm_ok() {
  printf '%s\n' "$file_list"
}
t_eq 7.3.7-arch1-1 "$(arch_kernel_version linux)" "kernel_version reads the installed package's file list"
t_eq 7.3.7-arch1-1 "$(arch_repo_version linux)" "repo_version reads the file list of the local repository's package"
vm_ok() {
  printf '%s' "$1"
}
t_eq "printf '[root]\\nsnapshot = True\\n' >/etc/snap-pac.ini" "$(arch_snap_pac_on)" "snap_pac_on writes the root section enabled"
stub_listing=$'usr/lib/modules/7.3.7-arch1-1/kernel/fs/overlayfs/\nusr/lib/modules/7.3.7-arch1-1/kernel/fs/overlayfs/overlay.ko.zst\nusr/lib/systemd/system/systemd-volatile-root.service\nusr/lib/systemd/systemd-volatile-root'
t_ok "assert_overlay_files accepts lsinitcpio's listing" arch_assert_overlay_files x "$stub_listing"
t_ok "assert_overlay_files accepts lsinitrd's listing" arch_assert_overlay_files x \
  "${stub_listing//usr\//-rw-r--r--   1 root     root          743 Nov  5 13:36 usr/}"
t_ok "assert_overlay_files accepts an uncompressed module" arch_assert_overlay_files x "${stub_listing//.ko.zst/.ko}"
t_fails "assert_overlay_files refuses a listing without the unit" arch_assert_overlay_files x "$(grep -v '\.service$' <<<"$stub_listing")"
t_fails "assert_overlay_files refuses a listing without the binary" arch_assert_overlay_files x "$(grep -v 'root$' <<<"$stub_listing")"
t_fails "assert_overlay_files refuses a listing without the module" arch_assert_overlay_files x "$(grep -v '\.ko' <<<"$stub_listing")"

vm_ok() {
  printf '%s\n' "$1" >>"$tmp/commands"
  case $1 in
    lsinitcpio*) printf '%s\n' "$stub_listing" ;;
    snapper*) echo 7 ;;
  esac
}
t_ok "install_snapshot_support checks the initramfs with the overlay" arch_install_snapshot_support
stub_listing=${stub_listing//systemd-volatile-root.service/other.service}
t_fails "install_snapshot_support refuses an initramfs without the unit" arch_install_snapshot_support
: >"$tmp/commands"
t_eq 7 "$(arch_create_snapshot 'a test')" "create_snapshot prints the snapshot's number"
t_eq "$(printf '%s\n' 'cat /proc/sys/kernel/random/uuid >/root/snapshot-marker' 'snapper -c root create -p -d a\ test' \
  'echo live >/root/snapshot-marker')" "$(cat "$tmp/commands")" "create_snapshot marks the live root after the snapshot"

vm_ok() {
  printf '%s' "$1"
}
default_command=$(arch_set_default_path 'Arch Linux snapshots/3  2026-12-13 10:43  test')
t_eq "$default_command" "$(arch_set_default_entry '//3  2026-12-13 10:43  test')" \
  "set_default_entry names the entry under the snapshots directory"
t_fails "set_default_entry refuses a title with a slash" arch_set_default_entry '//3  2026-12-13 10:43  a/b'

stub_conf=$'# BEGIN limen snapshots\n/Arch Linux snapshots\n//3  2026-12-13 10:43  test\n    protocol: linux\n# END limen snapshots'
vm_ok() {
  printf '%s\n' "$1" >>"$tmp/commands"
  [ "$1" != "cat /boot/EFI/limine/limine.conf" ] || printf '%s\n' "$stub_conf"
}
vm_reboot() {
  echo reboot >>"$tmp/commands"
}
: >"$tmp/commands"
status=0
arch_boot_snapshot 3 || status=$?
t_eq 0 "$status" "the status of boot_snapshot for a snapshot with an entry"
t_eq "$(printf '%s\n' 'cat /boot/EFI/limine/limine.conf' "$default_command" reboot)" "$(cat "$tmp/commands")" \
  "boot_snapshot makes the entry the default before the reboot"
t_fails "boot_snapshot refuses a snapshot without an entry" arch_boot_snapshot 2

# stub_vmlinuz <path> <offset> <version string>: a file with a boot header whose version string is at the offset.
stub_vmlinuz() {
  local pointer=$(($2 - 512))
  head -c 2048 /dev/zero >"$1"
  printf '%b' "\\0$(printf %o $((pointer % 256)))\\0$(printf %o $((pointer / 256)))" |
    dd of="$1" bs=1 seek=526 conv=notrunc status=none
  printf '%s\0' "$3" | dd of="$1" bs=1 seek="$2" conv=notrunc status=none
}
vm_ok() {
  bash -c "$1"
}
stub_vmlinuz "$tmp/vmlinuz" 768 '7.3.7-arch1-1 (linux@archlinux) #1 SMP PREEMPT_DYNAMIC'
t_eq 7.3.7-arch1-1 "$(arch_header_version "$tmp/vmlinuz")" "header_version reads the version string the header points to"
stub_vmlinuz "$tmp/vmlinuz" 1300 '6.18.67-1-lts (linux-lts@archlinux) #1 SMP'
t_eq 6.18.67-1-lts "$(arch_header_version "$tmp/vmlinuz")" "header_version follows the pointer"
head -c 2048 /dev/zero >"$tmp/vmlinuz"
t_fails "header_version fails without a version string" arch_header_version "$tmp/vmlinuz"

t_eq "limen: warning: /@/var/lib/portables is a subvolume, which snapshot 4 does not contain, it stays in /@.old
limen: warning: /@/var/lib/machines is a subvolume, which snapshot 4 does not contain, it stays in /@.old" \
  "$(arch_nested_warnings 4)" "nested_warnings names each nested subvolume"

vm_ok() {
  printf '%s\n' "$1" >>"$tmp/commands"
}
: >"$tmp/commands"
status=0
arch_move_nested_subvolumes || status=$?
t_eq 0 "$status" "the status of move_nested_subvolumes when every command passes"
t_eq "$(printf '%s\n' "mount -o subvolid=5 \$(findmnt -n -v -o SOURCE /.snapshots) /mnt" \
  'rmdir /mnt/@/var/lib/portables && mv /mnt/@.old/var/lib/portables /mnt/@/var/lib/portables' \
  'rmdir /mnt/@/var/lib/machines && mv /mnt/@.old/var/lib/machines /mnt/@/var/lib/machines' \
  'umount /mnt')" "$(cat "$tmp/commands")" "move_nested_subvolumes moves each into the rolled-back root"
vm_ok() {
  [[ $1 != rmdir* ]]
}
status=0
arch_move_nested_subvolumes || status=$?
t_eq 1 "$status" "the status of move_nested_subvolumes when a move fails"

vm_ok() {
  :
}
vm_run() {
  VM_STATUS=$stub_status
}
status=0 stub_status=1
arch_assert_old_root_gone now || status=$?
t_eq 0 "$status" "the status of assert_old_root_gone without /@.old"
stub_status=0
t_fails "assert_old_root_gone refuses a /@.old" arch_assert_old_root_gone now

stub_volatile=$'48 1 0:41 / / rw,relatime shared:1 - overlay overlay rw,lowerdir=/sysroot,upperdir=/run/systemd/overlay-sysroot/upper,workdir=/run/systemd/overlay-sysroot/work,uuid=on\n57 48 0:36 /@snapshots /.snapshots rw,noatime shared:107 - btrfs /dev/vda2 rw,subvolid=257,subvol=/@snapshots'
vm_ok() {
  case $1 in
    "cat /proc/self/mountinfo") printf '%s\n' "$stub_mounts" ;;
    "cat /.snapshots/4/snapshot/root/snapshot-marker") echo token ;;
    "cat /root/snapshot-marker") echo "$stub_marker" ;;
    "limen list") printf '%s\n' "$stub_list" ;;
    *" >/limen-write-test && cat /limen-write-test") echo written ;;
    *) return 1 ;;
  esac
}
vm_run() {
  VM_STATUS=0
  VM_STDOUT=$stub_state
}
stub_mounts=$stub_volatile stub_marker=token stub_state=running stub_list=$'booted   snapshot 4 (kernel 7.3.7-arch1-1)\nesp      /boot'
t_ok "assert_snapshot_root accepts the volatile overlay over the snapshot's files" arch_assert_snapshot_root 4
t_ok "assert_snapshot_boot accepts a running boot of the snapshot" arch_assert_snapshot_boot 4 7.3.7-arch1-1
t_fails "assert_snapshot_root refuses a snapshot without the marker" arch_assert_snapshot_root 5
stub_marker=live
t_fails "assert_snapshot_root refuses the live root's files" arch_assert_snapshot_root 4
stub_marker=token stub_mounts='26 1 0:22 /@ / rw,noatime shared:2 - btrfs /dev/vda2 rw,subvol=/@'
t_fails "assert_snapshot_root refuses a root that is no overlay" arch_assert_snapshot_root 4
stub_mounts='26 1 0:31 / / rw,noatime shared:2 - overlay LiveOS_rootfs rw,lowerdir=/run/rootfsbase,upperdir=/run/overlayfs/rootfs'
t_fails "assert_snapshot_root refuses dracut's overlay" arch_assert_snapshot_root 4
stub_mounts=$stub_volatile stub_state=degraded
t_fails "assert_snapshot_boot refuses a degraded system" arch_assert_snapshot_boot 4 7.3.7-arch1-1
stub_state=running
t_fails "assert_snapshot_boot refuses another kernel" arch_assert_snapshot_boot 4 7.3.8-arch1-1
t_done
