#!/bin/bash
set -euo pipefail

void_install_snapshot_support
N=$(vm_ok "snapper -c root create -p -d test")
entry=$(snapshot_entry "$N")
[ -n "$entry" ] || fail "snapshot $N has no entry"
title=${entry%%$'\n'*}

store_path=$(grep -m 1 '^ *path: boot():/limen/store/' <<<"$entry") || fail "the entry of snapshot $N names no store kernel"
store_vmlinuz=/boot/${store_path#*boot():/}
store_vmlinuz=${store_vmlinuz%%#*}
panic="PANIC: Blake2b hash for URI \`boot():/limen/store/${store_vmlinuz##*/}\` does not match!"
vm_ok "byte=\$(dd if=$store_vmlinuz bs=1 skip=4096 count=1 status=none | od -An -tu1 | tr -d ' ') &&
  printf \"\$(printf '\\\\%03o' \$(( (byte + 1) % 256 )))\" | dd of=$store_vmlinuz bs=1 seek=4096 count=1 conv=notrunc status=none &&
  sync"
void_set_default_entry "$title"

vm_reboot_into_halt "$panic" "panic of Limine on the hash mismatch"
