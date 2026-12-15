#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"
# shellcheck source=test/vm/lib.sh
. test/vm/lib.sh
# shellcheck source=test/vm/void/lib.sh
. test/vm/void/lib.sh

t_eq "$(
  cat <<'EOF'
# BEGIN limen kernels
/Void Linux
    comment: kernel 6.18.67_1
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: ${CMDLINE}
/Void Linux (other kernels)
//6.12.121_1
    protocol: linux
    path: boot():/vmlinuz-6.12.121_1
    module_path: boot():/initramfs-6.12.121_1.img
    cmdline: ${CMDLINE}
# END limen kernels
EOF
)" "$(void_expected_block 6.18.67_1 6.12.121_1)" "expected block with another kernel"
conf=$'timeout: 3\n\n# BEGIN limen kernels\n/X\n# END limen kernels\n\n/Void Linux (hand-written)\n    protocol: linux'
t_eq $'timeout: 3\n\n\n/Void Linux (hand-written)\n    protocol: linux' "$(void_strip_block <<<"$conf")" "strip_block keeps everything outside the block"
plain=$'timeout: 3\n\n/Void Linux (hand-written)\n    protocol: linux'
t_eq $'timeout: 3\n\n${CMDLINE}=root=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n/Void Linux (hand-written)\n    protocol: linux' "$(after_init 'root=x rw' <<<"$plain")" "after_init inserts above the first entry"
t_eq "$(
  cat <<'EOF'
# BEGIN limen kernels
/Void Linux
    comment: kernel 6.18.67_1
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: ${CMDLINE}
# END limen kernels
EOF
)" "$(void_expected_block 6.18.67_1)" "expected block with one kernel"

# Through files, not $(…) or <<<, which would hide a lost or added final newline.
t_same_bytes() {
  local name=$1 expected=$2 input=$3
  shift 3
  printf '%s' "$expected" >"$tmp/expected"
  printf '%s' "$input" | "$@" >"$tmp/actual" || true
  t_ok "$name" cmp -s "$tmp/expected" "$tmp/actual"
}
entry=$'/Void Linux (hand-written)\n    protocol: linux'
setup=$'${CMDLINE}=root=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n'
block=$(void_expected_block 6.18.67_1)
t_same_bytes "after_init keeps a trailing blank line" \
  "timeout: 3"$'\n\n'"$setup"$'\n'"$entry"$'\n\n' "timeout: 3"$'\n\n'"$entry"$'\n\n' after_init 'root=x rw'
t_same_bytes "after_init adds no blank line after a single blank line at the start" \
  $'\n'"$setup"$'\n'"$entry" $'\n'"$entry" after_init 'root=x rw'
t_same_bytes "after_init adds no blank line at the start of the file" \
  "$setup"$'\n'"$entry" "$entry" after_init 'root=x rw'
t_same_bytes "after_init keeps a missing final newline" \
  "timeout: 3"$'\n\n'"$setup"$'\n'"$entry" "timeout: 3"$'\n\n'"$entry" after_init 'root=x rw'
t_same_bytes "fill_block fills the block where it is and keeps the final newline" \
  "timeout: 3"$'\n\n${CMDLINE}=root=x rw\n\n'"$block"$'\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n'"$entry"$'\n' \
  "timeout: 3"$'\n\n'"$setup"$'\n'"$entry"$'\n' void_fill_block 6.18.67_1
t_same_bytes "fill_block fills a block below the entry and keeps a missing final newline" \
  "$entry"$'\n'"$block" "$entry"$'\n# BEGIN limen kernels\n# END limen kernels' void_fill_block 6.18.67_1
t_same_bytes "fill_block replaces a filled block and keeps what follows" \
  "timeout: 3"$'\n\n'"$(void_expected_block 6.18.67_1)"$'\n\n'"$entry"$'\n' \
  "timeout: 3"$'\n\n'"$(void_expected_block 6.18.67_1 6.12.121_1)"$'\n\n'"$entry"$'\n' void_fill_block 6.18.67_1
store_entry=$'/Void Linux\n    protocol: linux\n    path: boot():/limen/store/aaaa#aaaa1111\n    module_path: boot():/limen/store/bbbb#bbbb2222'
t_eq bbbb2222 "$(void_path_digest module_path <<<"$store_entry")" "path_digest takes the hash suffix of the option's path"
t_eq aaaa1111 "$(void_path_digest path <<<"$store_entry")" "path_digest matches the option's whole name"
t_eq "" "$(void_path_digest module_path <<<'    module_path: boot():/initramfs-6.18.67_1.img')" \
  "path_digest prints nothing for a path without a hash"

# A stand-in guest, which keeps the commands it is given.
guest_commands=$tmp/guest-commands
vm_ok() {
  printf '%s\n' "$1" >>"$guest_commands"
  case $1 in
    *SecureBoot-*) printf '%s\n' "$secure_boot_bytes" ;;
    *SetupMode-*) printf '%s\n' "$setup_mode_bytes" ;;
    "cat /boot/EFI/limine/limine.conf") printf '%s\n' "$limine_conf" ;;
    "limen sync") printf '%s\n' "$sync_output" ;;
  esac
}

secure_boot_bytes='   6   0   0   0   1' setup_mode_bytes='   6   0   0   0   0'
t_ok "secure_boot_active holds with SecureBoot 1 and SetupMode 0" void_secure_boot_active
secure_boot_bytes='   6   0   0   0   0'
t_fails "secure_boot_active fails with SecureBoot 0" void_secure_boot_active
secure_boot_bytes='   6   0   0   0   1' setup_mode_bytes='   6   0   0   0   1'
t_fails "secure_boot_active fails in setup mode" void_secure_boot_active
secure_boot_bytes=$'   6   0   0   0   0   0   0   0   0   0   0   0   0   0   0   0\n   1'
t_eq 1 "$(void_efi_variable SecureBoot)" "efi_variable takes the last byte over od's lines"

limine_conf=$'timeout: 3\n\n# BEGIN limen kernels\n/Void Linux\n# END limen kernels\n\n/Void Linux (hand-written)'
t_eq $'# BEGIN limen kernels\n/Void Linux\n# END limen kernels' "$(void_kernels_block)" "kernels_block prints the block alone"

sync_output=$'limen: enrolled limine.conf in /boot/EFI/limine/BOOTX64.EFI and signed it\nlimen: kernel 6.18.67_1 is the default, no other kernels'
: >"$guest_commands"
t_ok "secure_boot_setup holds when the sync enrolls and signs the binary" void_secure_boot_setup
t_eq "sbctl create-keys,sbctl enroll-keys -m,limine enroll-config,sbctl sign -s,secure_boot = yes,limen sync" \
  "$(grep -o -e 'sbctl create-keys' -e 'sbctl enroll-keys -m' -e 'limine enroll-config' -e 'sbctl sign -s' \
    -e 'secure_boot = yes' -e '^limen sync$' "$guest_commands" | paste -sd ,)" \
  "secure_boot_setup enrolls the keys, enrolls the binary before signing it, then turns the switch on and syncs"
t_ok "secure_boot_setup enrolls the hash of limine.conf in the image's binary" grep -qF \
  "limine enroll-config /boot/EFI/limine/BOOTX64.EFI \$(b2sum /boot/EFI/limine/limine.conf | cut -d ' ' -f 1)" \
  "$guest_commands"
sync_output='limen: /boot/EFI/limine/limine.conf unchanged'
t_fails "secure_boot_setup fails when the sync does not enroll the binary" void_secure_boot_setup
t_done
