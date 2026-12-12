#!/bin/bash
set -euo pipefail

V=$(arch_kernel_version linux)
N=$(arch_repo_version linux)
conf=/boot/EFI/limine/limine.conf
after_init=$RUN_DIR/after-init.conf
expected=$RUN_DIR/expected.conf
hash_esp="find /boot -type f ! -name 'vmlinuz-*' ! -name 'initramfs-*' -print0 | sort -z | xargs -0 sha256sum"

arch_setup
vm_copy_out "$conf" "$after_init"
arch_fill_block linux "$V" <"$after_init" >"$expected"
vm_copy_out "$conf" "$RUN_DIR/after-setup.conf"
assert_files_eq "$expected" "$RUN_DIR/after-setup.conf" "limine.conf after setup"

vm_ok "mv $conf /root/limine.conf.away"
esp_before=$(vm_ok "$hash_esp")
arch_reinstall linux
arch_assert_hook_clean
esp_after=$(vm_ok "$hash_esp")
assert_eq "$esp_before" "$esp_after" "the files on the ESP besides the kernels after a transaction without limine.conf"
vm_run "test -e $conf"
assert_eq 1 "$VM_STATUS" "the status of 'test -e $conf' after a transaction without limine.conf"
vm_ok "mv /root/limine.conf.away $conf"

# An upgrade is the transaction that would change limine.conf, if limen ran.
vm_ok "mv /usr/local/bin/limen /root/limen.away"
arch_install_local linux
arch_assert_hook_clean
assert_eq "$N" "$(arch_kernel_version linux)" "the installed version of linux after the upgrade"
vm_copy_out "$conf" "$RUN_DIR/after-upgrade.conf"
assert_files_eq "$expected" "$RUN_DIR/after-upgrade.conf" "limine.conf after a transaction without limen"
vm_ok "mv /root/limen.away /usr/local/bin/limen"
