#!/bin/bash
set -euo pipefail

void_install_snapshot_support
N=$(vm_ok "snapper -c root create -p -d test")
entry=$(void_snapshot_entry "$N")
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

# The guest stays in Limine's panic, so the scenario reads the console instead of waiting for ssh, and stops QEMU
# itself because the guest cannot power off.
vm_probe reboot >/dev/null 2>&1 || true
deadline=$((SECONDS + 120))
until grep -qF "$panic" <<<"$(console_tail)"; do
  [ "$SECONDS" -lt "$deadline" ] || fail "Limine did not panic on the hash mismatch within 120 s, the console ends with:"$'\n'"$(console_tail)"
  sleep 2
done
pid=$(vm_qemu_pid)
kill "$pid"
for _ in {1..30}; do
  vm_is_qemu "$pid" || break
  sleep 1
done
vm_is_qemu "$pid" && kill -9 "$pid"
true
