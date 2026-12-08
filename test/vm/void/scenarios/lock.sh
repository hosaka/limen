#!/bin/bash
set -euo pipefail

conf=/boot/EFI/limine/limine.conf

void_setup
before=$(vm_ok "sha256sum $conf")

# The hook waits 60 s for the lock after dracut has rebuilt the initramfs: the holder outlives both on a slow
# runner.
vm_ok "setsid nohup flock /run/limen.lock sleep 300 >/dev/null 2>&1 </dev/null &"
vm_ok "for _ in \$(seq 50); do flock -n /run/limen.lock true || exit 0; sleep 0.1; done; exit 1"

# xbps ignores the exit status of kernel hooks.
vm_run "xbps-reconfigure -f linux6.18"
assert_contains "$VM_STDOUT$VM_STDERR" "limen: another limen run holds /run/limen.lock, nothing was changed" "the output of the kernel hook while the lock is held"

after=$(vm_ok "sha256sum $conf")
assert_eq "$before" "$after" "the checksum of limine.conf while the lock was held"
