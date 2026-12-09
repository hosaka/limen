#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
proc_cmdline=$(vm_ok "cat /proc/cmdline")
read -ra cmdline_words <<<"$proc_cmdline"
C=${cmdline_words[*]}
assert_contains " $C " " rootflags=subvol=/@ " "the boot's root subvolume"

void_install_snapshot_support
vm_copy_out "$conf" "$RUN_DIR/before.conf"
vmlinuz=$(vm_ok "b2sum /boot/vmlinuz-$V")
vmlinuz=${vmlinuz%% *}
initramfs=$(vm_ok "b2sum /boot/initramfs-$V.img")
initramfs=${initramfs%% *}
sizes=$(vm_ok "stat -c %s /boot/vmlinuz-$V /boot/initramfs-$V.img")
pair_bytes=$((${sizes%$'\n'*} + ${sizes#*$'\n'}))

# expected_entry <number> <description>
expected_entry() {
  local date
  date=$(vm_ok "sed -n 's|^  <date>\\(.*\\)</date>\$|\\1|p' /.snapshots/$1/info.xml") || return
  # The image has no /etc/localtime, so the titles show UTC.
  echo "//$1  ${date:0:16} UTC  $2"
  echo "    comment: snapper snapshot $1 (single), kernel $V"
  echo "    protocol: linux"
  echo "    path: boot():/limen/store/${vmlinuz:0:32}#$vmlinuz"
  echo "    module_path: boot():/limen/store/${initramfs:0:32}#$initramfs"
  echo "    cmdline: ${C/" rootflags=subvol=/@ "/" rootflags=subvol=/@snapshots/$1/snapshot "} rd.overlay=1"
}

# check_conf <step> [<number> <description>]...: limine.conf is the one from before the first snapshot, with these
# entries, newest first, in its snapshots block.
check_conf() {
  local step=$1 file=${1// /-} text block='' marker=$'# BEGIN limen snapshots\n'
  shift
  if [ $# -gt 0 ]; then
    block=$'/Void Linux snapshots\n    comment: read-only root with a RAM overlay, changes are lost at reboot\n'
    while [ $# -gt 0 ]; do
      block+=$(expected_entry "$1" "$2")$'\n' || return
      shift 2
    done
  fi
  read_all text "$RUN_DIR/before.conf" || return
  printf '%s' "${text/"$marker"/"$marker$block"}" >"$RUN_DIR/expected-$file.conf"
  vm_copy_out "$conf" "$RUN_DIR/$file.conf" || return
  assert_files_eq "$RUN_DIR/expected-$file.conf" "$RUN_DIR/$file.conf" "limine.conf $step"
}

# check_files <step> [<number>]...: /boot/limen holds the records of these snapshots and, if any, the two store files.
check_files() {
  local step=$1 expected actual num
  shift
  expected=$(
    {
      for num in "$@"; do
        echo "/boot/limen/records/$num"
      done
      if [ $# -gt 0 ]; then
        echo "/boot/limen/store/${vmlinuz:0:32}"
        echo "/boot/limen/store/${initramfs:0:32}"
      fi
    } | LC_ALL=C sort
  )
  actual=$(void_limen_files) || return
  assert_eq "$expected" "$actual" "the files in /boot/limen $step"
}

N1=$(vm_ok "snapper -c root create -p -d test")
check_conf "after the first snapshot" "$N1" test
check_files "after the first snapshot" "$N1"
record=$(vm_ok "cat /boot/limen/records/$N1")
assert_eq "limen 1
kernel $V
vmlinuz $vmlinuz
initramfs $initramfs" "$record" "records/$N1"
log=$(void_last_log_line)
assert_eq "snapper-plugin: captured $N1 (kernel $V, $pair_bytes new bytes), default $V, 0 older, 0 EFI updated, limine.conf updated, 1 snapshot entry" \
  "$log" "the log line of the first capture"

# Without read access to the snapshot data, list says so and still shows the kernels.
snapshots_mode=$(vm_ok "stat -c %a /.snapshots")
vm_ok "chmod 750 /.snapshots"
unreadable=$(vm_ok --as tester "limen list")
vm_ok "chmod $snapshots_mode /.snapshots"
assert_contains "$unreadable" "kernels" "list without read access still shows the kernels"
assert_eq "snapshots
  could not read /.snapshots: permission denied, re-run as root to see the snapshot entries" \
  "${unreadable##*$'\n'$'\n'}" "list without read access to the snapshot data"

# snapperd runs the plugin as root for a user's snapshot too.
N2=$(vm_ok --as tester "snapper -c root create -p -d second")
check_conf "after the second snapshot" "$N2" second "$N1" test
check_files "after the second snapshot" "$N1" "$N2"
log=$(void_last_log_line)
assert_eq "snapper-plugin: captured $N2 (kernel $V, 0 new bytes), default $V, 0 older, 0 EFI updated, limine.conf updated, 2 snapshot entries" \
  "$log" "the log line of the second capture"

vm_ok "snapper -c root delete $N1"
check_conf "after deleting the first snapshot" "$N2" second
check_files "after deleting the first snapshot" "$N2"
log=$(void_last_log_line)
assert_eq "snapper-plugin: default $V, 0 older, 0 EFI updated, limine.conf updated, 1 snapshot entry, dropped $N1" \
  "$log" "the log line of the first deletion"

vm_ok --as tester "snapper -c root delete $N2"
check_conf "after deleting both snapshots"
check_files "after deleting both snapshots"
log=$(void_last_log_line)
assert_eq "snapper-plugin: default $V, 0 older, 0 EFI updated, limine.conf updated, 0 snapshot entries, dropped $N2" \
  "$log" "the log line of the second deletion"
