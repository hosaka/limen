#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
mib=$((1024 * 1024))

# disk_space avail|size: bytes on /boot, as df counts them
disk_space() {
  local lines
  lines=$(vm_ok "df -B1 --output=$1 /boot") || return
  echo $((${lines##*$'\n'}))
}

file_size() {
  vm_ok "stat -c %s $1"
}

set_reserve() {
  reserve=$1
  vm_ok "echo 'reserve = $reserve' >/etc/limen.conf"
}

# check_reserve <free bytes> <when>
check_reserve() {
  [ "$1" -ge $((reserve * mib)) ] || fail "$2, /boot had $1 bytes free, below the reserve of $reserve MiB"
}

# A capture writes and deletes files of tens of MiB within a second, so df after it would miss a dip: a loop in the
# guest samples the free space meanwhile.
watch_free_space() {
  vm_ok "touch /run/watch-free
    setsid nohup sh -c 'while [ -e /run/watch-free ]; do df -B1 --output=avail /boot | tail -n 1; done; echo end' \
      >/run/free.log 2>/run/free.err </dev/null &
    for _ in \$(seq 100); do
      [ ! -s /run/free.log ] || exit 0
      sleep 0.1
    done
    exit 1"
}

lowest_free_space() {
  local lowest
  lowest=$(vm_ok "rm /run/watch-free &&
    for _ in \$(seq 100); do
      if [ \"\$(tail -n 1 /run/free.log)\" = end ]; then sed '\$d' /run/free.log | sort -n | head -n 1; exit 0; fi
      sleep 0.1
    done
    exit 1") || return
  [ -n "$lowest" ] || {
    fail "df took no sample of the free space on /boot"
    return
  }
  echo "$lowest"
}

has_entry() {
  local entry
  entry=$(void_snapshot_entry "$1") || return
  [ -n "$entry" ]
}

void_install_snapshot_support
vmlinuz=$(vm_ok "b2sum /boot/vmlinuz-$V")
vmlinuz=${vmlinuz%% *}
vmlinuz_size=$(file_size "/boot/vmlinuz-$V")
initramfs_size=$(file_size "/boot/initramfs-$V.img")

# The first capture stores both files; the second, after the initramfs changed, only the new initramfs. With half an
# initramfs to spare after the first capture, the second fits only once the first's initramfs is gone.
free=$(disk_space avail)
reserve_mib=$(((free - vmlinuz_size - initramfs_size - initramfs_size / 2) / mib))
[ "$reserve_mib" -ge 1 ] || fail "/boot has $free bytes free, too little for a reserve with the files of $vmlinuz_size and $initramfs_size bytes"
set_reserve "$reserve_mib"

watch_free_space
N1=$(vm_ok "snapper -c root create -p -d first")
lowest=$(lowest_free_space)
check_reserve "$lowest" "during the first capture"
has_entry "$N1" || fail "snapshot $N1 has no entry after its capture"
log=$(void_last_log_line)
assert_eq "snapper-plugin: captured $N1 (kernel $V, $((vmlinuz_size + initramfs_size)) new bytes), default $V, 0 older, 0 EFI updated, limine.conf updated, 1 snapshot entry" \
  "$log" "the log line of the first capture"

# dracut's output need not change from one build to the next, an extra file in it does.
old_initramfs=$(vm_ok "b2sum /boot/initramfs-$V.img")
vm_ok "echo snapshot-reserve >/etc/limen-test &&
  echo 'install_items+=\" /etc/limen-test \"' >/etc/dracut.conf.d/90-limen-test.conf &&
  xbps-reconfigure -f linux6.18"
initramfs=$(vm_ok "b2sum /boot/initramfs-$V.img")
initramfs=${initramfs%% *}
[ "$initramfs" != "${old_initramfs%% *}" ] || fail "rebuilding the initramfs left it unchanged"
initramfs_size=$(file_size "/boot/initramfs-$V.img")
has_entry "$N1" || fail "the kernel hook dropped the entry of snapshot $N1"

watch_free_space
N2=$(vm_ok "snapper -c root create -p -d second")
lowest=$(lowest_free_space)
check_reserve "$lowest" "during the second capture"
has_entry "$N2" || fail "snapshot $N2 has no entry after its capture"
! has_entry "$N1" || fail "snapshot $N1 kept its entry after the second capture"
vm_ok "test -f /.snapshots/$N1/info.xml"
files=$(void_limen_files)
expected_files=$(printf '%s\n' "/boot/limen/records/$N2" "/boot/limen/store/${vmlinuz:0:32}" \
  "/boot/limen/store/${initramfs:0:32}" | LC_ALL=C sort)
assert_eq "$expected_files" "$files" "the files in /boot/limen after the second capture"
log=$(void_last_log_line)
assert_eq "snapper-plugin: captured $N2 (kernel $V, $initramfs_size new bytes), default $V, 0 older, 0 EFI updated, limine.conf updated, 1 snapshot entry, dropped $N1" \
  "$log" "the log line of the second capture"
# snapper logs the plugin's output, which says why limen dropped the entry.
snapper_log=$(vm_ok "cat /var/log/snapper.log")
assert_contains "$snapper_log" "stdout: limen: dropped the entry of snapshot $N1: below the space reserve" "the snapper log"

# The files on the ESP leave less free space than its size, even with every entry dropped.
set_reserve $(($(disk_space size) / mib))
vm_copy_out "$conf" "$RUN_DIR/before-refusal.conf"
free=$(disk_space avail)
vm_run "snapper -c root create -p -d 'no room'"
assert_eq 1 "$VM_STATUS" "the status of snapper create with no room for a capture"
assert_eq "Server-side plugin '/usr/lib/snapper/plugins/50-limen' failed." "$VM_STDERR" \
  "the errors of snapper create with no room for a capture"
N3=$VM_STDOUT
vm_ok "test -f /.snapshots/$N3/info.xml"
log=$(void_last_log_line)
assert_eq "snapper-plugin: error: not enough space on /boot for snapshot $N3: $(((reserve * mib - free + mib - 1) / mib)) MiB short of the reserve of $reserve MiB, nothing was changed" \
  "$log" "the log line of the refused capture"
vm_copy_out "$conf" "$RUN_DIR/after-refusal.conf"
assert_files_eq "$RUN_DIR/before-refusal.conf" "$RUN_DIR/after-refusal.conf" "limine.conf after the refused capture"
files=$(void_limen_files)
assert_eq "$expected_files" "$files" "the files in /boot/limen after the refused capture"
