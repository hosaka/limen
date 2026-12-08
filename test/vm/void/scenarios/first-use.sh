#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
proc_cmdline=$(vm_ok "cat /proc/cmdline")
read -ra cmdline_words <<<"$proc_cmdline"
C=${cmdline_words[*]}
assert_contains "$C" "root=UUID=" "the boot passed a root"

# check_conf <step> <expected limine.conf> [<expected limine.conf.old>]
check_conf() {
  vm_copy_out "$conf" "$RUN_DIR/$1.conf" || return
  assert_files_eq "$2" "$RUN_DIR/$1.conf" "limine.conf after $1" || return
  if [ $# -eq 3 ]; then
    vm_copy_out "$conf.old" "$RUN_DIR/$1.conf.old" || return
    assert_files_eq "$3" "$RUN_DIR/$1.conf.old" "limine.conf.old after $1"
  fi
}

before=$RUN_DIR/before.conf
after_init=$RUN_DIR/expected-init.conf
after_sync=$RUN_DIR/expected-sync.conf
vm_copy_out "$conf" "$before"

vm_run "limen sync --dry-run"
assert_eq 1 "$VM_STATUS" "the status of sync --dry-run without the block"
assert_eq "limen: $conf has no limen kernels block, nothing was changed
Run 'limen init' to add it, or add these lines before the first entry:
\${CMDLINE}=$C
# BEGIN limen kernels
# END limen kernels" "$VM_STDERR" "the errors of sync --dry-run without the block"
check_conf sync-dry-run "$before"

vm_ok "limen init --dry-run"
check_conf init-dry-run "$before"
vm_run "test -e $conf.old"
assert_eq 1 "$VM_STATUS" "the status of 'test -e limine.conf.old' after init --dry-run"

vm_ok "limen init"
assert_eq "limen: added the \${CMDLINE}= line and the limen kernels and snapshots blocks to $conf, previous version in limine.conf.old
limen: next, run 'limen sync --dry-run' to see the entries, then 'limen sync'" "$VM_STDOUT" "the output of init"
void_after_init "$C" <"$before" >"$after_init"
check_conf init "$after_init" "$before"

vm_ok "limen sync"
assert_eq "limen: $conf updated, previous version in limine.conf.old" "${VM_STDOUT##*$'\n'}" "the last line of sync"
void_fill_block "$V" <"$after_init" >"$after_sync"
check_conf sync "$after_sync" "$after_init"

vm_ok "limen sync"
assert_eq "limen: $conf unchanged" "${VM_STDOUT##*$'\n'}" "the last line of a second sync"
check_conf second-sync "$after_sync" "$after_init"

vm_ok "limen init"
assert_eq "limen: $conf is already set up, nothing was changed" "$VM_STDOUT" "the output of init on a set-up limine.conf"
check_conf second-init "$after_sync" "$after_init"

# init added the snapshots pair because the image has btrfs with /.snapshots; the image has no snapper snapshots yet.
running_kernel=$(vm_ok "uname -r")
vm_ok "limen list"
assert_eq "booted   normal (kernel $running_kernel)" "${VM_STDOUT%%$'\n'*}" "the booted line of list"
assert_contains "$VM_STDOUT" $'\nconfig   '"$conf"$'\n' "the config line of list"
assert_contains "$VM_STDOUT" $'\nkernels\n  '"$V   default" "the default kernel of list"
assert_eq "snapshots" "${VM_STDOUT##*$'\n'}" "the empty snapshots section closing the list"
