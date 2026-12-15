#!/bin/bash
set -euo pipefail

conf=/boot/EFI/limine/limine.conf
refusal="/boot/initramfs-linux.img has no overlay for snapshot entries (systemd-volatile-root and the overlay module), see limen's docs/snapshots.md, nothing was changed"

arch_install_snapper_plugin
arch_setup
conf_before=$(vm_ok "cat $conf")

vm_run "snapper -c root create -p -d test"
assert_eq 1 "$VM_STATUS" "the status of snapper create when limen's plugin refuses the capture"
assert_eq "Server-side plugin '/usr/lib/snapper/plugins/50-limen' failed." "$VM_STDERR" \
  "the errors of snapper create when limen's plugin refuses the capture"
# snapper creates the snapshot all the same.
N=$VM_STDOUT
[[ $N =~ ^[0-9]+$ ]] || fail "snapper create printed '$N', not a snapshot number" || exit 1
log=$(vm_ok "tail -n 1 /var/log/limen.log")
assert_eq "snapper-plugin: error: $refusal" "${log#* }" "the log line of the snapper plugin for snapshot $N"

vm_run "limen capture $N"
assert_eq 1 "$VM_STATUS" "the status of limen capture $N"
assert_eq "limen: $refusal" "$VM_STDERR" "the errors of limen capture $N"

entry=$(snapshot_entry "$N")
assert_eq "" "$entry" "the entry of snapshot $N"
vm_run "test -e /boot/limen/records/$N"
assert_eq 1 "$VM_STATUS" "the status of 'test -e /boot/limen/records/$N'"
conf_after=$(vm_ok "cat $conf")
assert_eq "$conf_before" "$conf_after" "limine.conf after the refused captures"
