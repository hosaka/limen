#!/bin/bash
set -euo pipefail

V=$(void_kernel_version linux6.18)
conf=/boot/EFI/limine/limine.conf
proc_cmdline=$(vm_ok "cat /proc/cmdline")
read -ra cmdline_words <<<"$proc_cmdline"
C=${cmdline_words[*]}
assert_contains "$C" "root=UUID=" "the boot passed a root"

before=$(vm_ok "cat $conf")
vm_run "limen sync --dry-run"
assert_eq 1 "$VM_STATUS" "the status of sync --dry-run without the block"
assert_eq "limen: $conf has no limen kernels block, nothing was changed
Run 'limen init' to add it, or add these lines before the first entry:
\${CMDLINE}=$C
# BEGIN limen kernels
# END limen kernels" "$VM_STDERR" "the errors of sync --dry-run without the block"
current=$(vm_ok "cat $conf")
assert_eq "$before" "$current" "limine.conf after sync --dry-run"

vm_ok "limen init --dry-run"
current=$(vm_ok "cat $conf")
assert_eq "$before" "$current" "limine.conf after init --dry-run"
vm_run "test -e $conf.old"
assert_eq 1 "$VM_STATUS" "the status of 'test -e limine.conf.old' after init --dry-run"

output=$(vm_ok "limen init")
assert_eq "limen: added the \${CMDLINE}= line and the limen kernels block to $conf, previous version in limine.conf.old
limen: next, run 'limen sync --dry-run' to see the entries, then 'limen sync'" "$output" "the output of init"
after=$(vm_ok "cat $conf")
assert_eq "$(void_after_init "$C" <<<"$before")" "$after" "limine.conf after init"
old=$(vm_ok "cat $conf.old")
assert_eq "$before" "$old" "limine.conf.old after init"

output=$(vm_ok "limen sync")
assert_eq "limen: $conf updated, previous version in limine.conf.old" "${output##*$'\n'}" "the last line of sync"
old=$(vm_ok "cat $conf.old")
assert_eq "$after" "$old" "limine.conf.old after sync"
block=$(void_block '# BEGIN limen kernels' '# END limen kernels')
assert_eq "$(void_expected_block "$V")" "$block" "the kernels block after sync"
synced=$(vm_ok "cat $conf")
assert_eq "$(void_strip_block <<<"$after")" "$(void_strip_block <<<"$synced")" "limine.conf outside the block after sync"

output=$(vm_ok "limen sync")
assert_eq "limen: $conf unchanged" "${output##*$'\n'}" "the last line of a second sync"

output=$(vm_ok "limen init")
assert_eq "limen: $conf is already set up, nothing was changed" "$output" "the output of init on a set-up limine.conf"
