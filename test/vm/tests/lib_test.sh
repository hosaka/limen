#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"
# shellcheck source=test/vm/lib.sh
. test/vm/lib.sh

mkdir -p "$tmp/img"
t_fails "image without manifest is not ready" vm_image_ready "$tmp/img"
touch "$tmp/img/manifest"
t_ok "image with manifest is ready" vm_image_ready "$tmp/img"
t_ok "assert_eq passes on equal" assert_eq a a "x"
t_fails "assert_eq fails on different" assert_eq a b "x"
# wait_ssh against a port nothing listens on, with a fake image dir holding a throwaway key
ssh-keygen -q -t ed25519 -N '' -f "$tmp/img/id_ed25519"
: >"$tmp/img/known_hosts"
IMAGE_DIR=$tmp/img RUN_DIR=$tmp/run
mkdir -p "$RUN_DIR"
echo 1 >"$RUN_DIR/port"
start=$SECONDS
t_fails "wait_ssh times out on a closed port" vm_wait_ssh 3
t_ok "wait_ssh gives up within twice its timeout" test $((SECONDS - start)) -le 6
# A stand-in ssh whose output ends in a blank line
mkdir -p "$tmp/bin"
printf '#!/bin/sh\nprintf "out\\n\\n"\nprintf "err\\n" >&2\nexit 3\n' >"$tmp/bin/ssh"
chmod 755 "$tmp/bin/ssh"
PATH=$tmp/bin:$PATH vm_run "anything"
t_eq 3 "$VM_STATUS" "vm_run keeps the command's status"
t_eq $'out\n' "$VM_STDOUT" "vm_run strips only the final newline of stdout"
t_eq err "$VM_STDERR" "vm_run strips the final newline of stderr"

# A stand-in QEMU that keeps its arguments, one per line
cat >"$tmp/bin/qemu-system-x86_64" <<EOF
#!/bin/sh
printf '%s\n' "\$@" >"$tmp/qemu.args"
EOF
printf '#!/bin/sh\n' >"$tmp/bin/qemu-img"
chmod 755 "$tmp/bin/qemu-system-x86_64" "$tmp/bin/qemu-img"
echo vars >"$tmp/img/ovmf-vars.fd"
PATH=$tmp/bin:$PATH OVMF_DIR=/ovmf vm_start
qemu_args=$(cat "$tmp/qemu.args")
argument_after() {
  awk -v option="$1" 'previous == option { print } { previous = $0 }' <<<"$qemu_args"
}
t_eq q35,smm=on "$(argument_after -machine)" "vm_start gives QEMU one machine, with SMM on"
t_eq "$(printf '%s\n' if=pflash,format=raw,readonly=on,file=/ovmf/OVMF_CODE.secure.4m.fd \
  "if=pflash,format=raw,file=$RUN_DIR/ovmf-vars.fd")" "$(argument_after -drive | grep '^if=pflash,')" \
  "vm_start boots the Secure Boot capable firmware with the run's variables"
t_eq driver=cfi.pflash01,property=secure,value=on "$(argument_after -global)" \
  "vm_start lets only SMM write the firmware's flash"
t_eq vars "$(cat "$RUN_DIR/ovmf-vars.fd")" "vm_start copies the image's variables into the run"

# A stand-in QEMU whose guest halted, named with the run's pid file as vm_is_qemu expects
printf 'Limine\r\n\033[31mPANIC: !!! CHECKSUM MISMATCH FOR CONFIG FILE !!!\033[0m\r\n' >"$RUN_DIR/serial.log"
(exec -a "qemu-stand-in $RUN_DIR/qemu.pid" sleep 60) &
halted=$!
echo "$halted" >"$RUN_DIR/qemu.pid"
status=0
PATH=$tmp/bin:$PATH vm_reboot_into_halt "CHECKSUM MISMATCH FOR CONFIG FILE" "stop of Limine" 2>/dev/null || status=$?
t_eq 0 "$status" "vm_reboot_into_halt succeeds once the console shows the text"
t_fails "vm_reboot_into_halt stops the run's QEMU" vm_is_qemu "$halted"
wait "$halted" 2>/dev/null || true

out=$tmp/prune
mkdir -p "$out/runs/void-x" "$out/void-aaaaaaaaaaaa" "$out/void-bbbbbbbbbbbb" "$out/void-cccccccccccc.tmp" \
  "$out/void-dddddddddddd" "$out/void-eeeeeeeeeeee" "$out/other-aaaaaaaaaaaa" "$out/void-extra-aaaaaaaaaaaa"
touch "$out/void-aaaaaaaaaaaa.lock" "$out/void-bbbbbbbbbbbb.lock" "$out/void-dddddddddddd.lock" \
  "$out/other-aaaaaaaaaaaa.lock" "$out/void-aaaaaaaaaaaa/manifest"
exec {held}<"$out/void-dddddddddddd.lock"
flock -n "$held"
msg=$(VM_OUT=$out CI=true vm_prune_images void aaaaaaaaaaaa 2>&1)
t_ok "prune keeps the current image" test -f "$out/void-aaaaaaaaaaaa/manifest"
t_ok "prune keeps the current lock" test -f "$out/void-aaaaaaaaaaaa.lock"
t_fails "prune removes another hash's image" test -e "$out/void-bbbbbbbbbbbb"
t_fails "prune removes another hash's lock" test -e "$out/void-bbbbbbbbbbbb.lock"
t_fails "prune removes another hash's work directory" test -e "$out/void-cccccccccccc.tmp"
t_fails "prune removes an image without a lock file" test -e "$out/void-eeeeeeeeeeee"
t_ok "prune keeps an image whose lock is held" test -d "$out/void-dddddddddddd"
t_ok "prune keeps the lock that is held" test -f "$out/void-dddddddddddd.lock"
t_ok "prune keeps other images" test -d "$out/other-aaaaaaaaaaaa"
t_ok "prune keeps the lock of other images" test -f "$out/other-aaaaaaaaaaaa.lock"
t_ok "prune keeps an image whose name extends the given one" test -d "$out/void-extra-aaaaaaaaaaaa"
t_ok "prune keeps the run directories" test -d "$out/runs/void-x"
t_ok "prune names what it removed" grep -qF "removed $out/void-bbbbbbbbbbbb" <<<"$msg"
t_ok "prune names what it skipped" grep -qF "void-dddddddddddd is in use" <<<"$msg"
exec {held}>&-
t_ok "prune with nothing to remove succeeds" env VM_OUT="$tmp/nothing" bash -c '. test/vm/lib.sh; vm_prune_images void aaaaaaaaaaaa'
# Only the owner of a directory can empty it, so a root-owned leftover is the user's to delete
mkdir -p "$out/void-ffffffffffff"
touch "$out/void-ffffffffffff/disk.qcow2"
chmod 555 "$out/void-ffffffffffff"
if [ "$(id -u)" -ne 0 ]; then
  msg=$(VM_OUT=$out vm_prune_images void aaaaaaaaaaaa 2>&1)
  t_ok "prune warns about a directory it cannot remove" grep -qF "could not remove $out/void-ffffffffffff" <<<"$msg"
  chmod 755 "$out/void-ffffffffffff"
fi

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
t_eq $'//12  2026-12-08 20:40 UTC  twelve\n    protocol: linux' "$(snapshot_entry 12)" "snapshot_entry ends at the next entry"
t_eq $'//1  2026-12-08 20:39 UTC  one\n    protocol: linux' "$(snapshot_entry 1)" "snapshot_entry ends at the end of the block"
t_eq "" "$(snapshot_entry 2)" "snapshot_entry prints nothing for a snapshot without an entry"
t_done
