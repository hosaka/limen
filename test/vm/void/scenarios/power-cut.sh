#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
managed=$RUN_DIR/managed.conf
edited=$RUN_DIR/edited.conf
expected=$RUN_DIR/expected.conf

void_install_snapshot_support
vm_copy_out "$conf" "$managed"
# The added comment makes the text differ from init's, which limine.conf.old already holds, so the check of .old
# below fails if limen's write of it is lost.
awk '/^# END limen kernels$/ { inside = 0 } !inside { print } /^# BEGIN limen kernels$/ { inside = 1 }
  END { print "# power-cut" }' "$managed" >"$edited"
void_fill_block "$V" <"$edited" >"$expected"
vm_copy_in "$edited" /root/edited.conf
vm_ok "cat /root/edited.conf >$conf && sync"

vm_power_cut "limen sync"
vm_copy_out "$conf" "$RUN_DIR/after-sync.conf"
assert_files_eq "$expected" "$RUN_DIR/after-sync.conf" "limine.conf after a power cut right after limen sync"
vm_copy_out "$conf.old" "$RUN_DIR/after-sync.conf.old"
assert_files_eq "$edited" "$RUN_DIR/after-sync.conf.old" "limine.conf.old after a power cut right after limen sync"
out=$(vm_ok "limen sync")
[[ ${out##*$'\n'} == *unchanged ]] || fail "limen sync after the power cut changed something:"$'\n'"$out"

# eliminate takes the record and the store files away, so the capture by hand writes each of them under a new name.
N=$(vm_ok "snapper -c root create -p -d power-cut")
captured=$RUN_DIR/captured.conf
vm_copy_out "$conf" "$captured"
record=$(vm_ok "cat /boot/limen/records/$N")
files=$(void_limen_files)
vm_ok "limen eliminate $N && sync"
assert_eq "" "$(void_limen_files)" "the files under /boot/limen after limen eliminate $N"

vm_power_cut "limen capture $N"
after=" after a power cut right after limen capture $N"
assert_eq "$files" "$(void_limen_files)" "the files under /boot/limen$after"
assert_eq "$record" "$(vm_ok "cat /boot/limen/records/$N")" "records/$N$after"
sums=$(vm_ok "b2sum /boot/limen/store/*")
while read -r sum path; do
  name=${path##*/}
  assert_eq "$name" "${sum:0:${#name}}" "the start of the BLAKE2b digest of $path$after"
done <<<"$sums"
vm_copy_out "$conf" "$RUN_DIR/after-capture.conf"
assert_files_eq "$captured" "$RUN_DIR/after-capture.conf" "limine.conf$after"
out=$(vm_ok "limen sync")
[[ ${out##*$'\n'} == *unchanged ]] || fail "limen sync$after changed something:"$'\n'"$out"
