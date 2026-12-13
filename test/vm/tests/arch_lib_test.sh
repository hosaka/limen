#!/bin/bash
set -euo pipefail
# shellcheck source=test/vm/tests/testlib.sh
source "$(dirname "$0")/testlib.sh"
# shellcheck source=test/vm/lib.sh
. test/vm/lib.sh
# shellcheck source=test/vm/arch/lib.sh
. test/vm/arch/lib.sh

t_eq "$(
  cat <<'EOF'
# BEGIN limen kernels
/Arch Linux
    comment: kernel 7.3.7-arch1-1 (linux)
    protocol: linux
    path: boot():/vmlinuz-linux
    module_path: boot():/initramfs-linux.img
    cmdline: ${CMDLINE}
# END limen kernels
EOF
)" "$(arch_expected_block linux 7.3.7-arch1-1)" "expected block with one kernel"
t_eq "$(
  cat <<'EOF'
# BEGIN limen kernels
/Arch Linux
    comment: kernel 7.3.7-arch1-1 (linux)
    protocol: linux
    path: boot():/vmlinuz-linux
    module_path: boot():/initramfs-linux.img
    cmdline: ${CMDLINE}
/Arch Linux (other kernels)
//linux-lts
    comment: kernel 6.18.67-1-lts
    protocol: linux
    path: boot():/vmlinuz-linux-lts
    module_path: boot():/initramfs-linux-lts.img
    cmdline: ${CMDLINE}
//linux-zen
    comment: kernel 6.18.6-zen1-1-zen
    protocol: linux
    path: boot():/vmlinuz-linux-zen
    module_path: boot():/initramfs-linux-zen.img
    cmdline: ${CMDLINE}
# END limen kernels
EOF
)" "$(arch_expected_block linux 7.3.7-arch1-1 linux-lts 6.18.67-1-lts linux-zen 6.18.6-zen1-1-zen)" \
  "expected block with other kernels"
t_fails "expected block refuses a pkgbase without its version" arch_expected_block linux 7.3.7-arch1-1 linux-lts
t_fails "expected block refuses no kernel" arch_expected_block

plain=$'timeout: 3\n\n/Arch Linux (hand-written)\n    protocol: linux'
inserted=$'timeout: 3\n\n${CMDLINE}=root=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n'
t_eq "$inserted"$'/Arch Linux (hand-written)\n    protocol: linux' "$(arch_after_init 'root=x rw' <<<"$plain")" \
  "after_init inserts above the first entry"

# Through files, not $(…) or <<<, which would hide a lost or added final newline.
t_same_bytes() {
  local name=$1 expected=$2 input=$3
  shift 3
  printf '%s' "$expected" >"$tmp/expected"
  printf '%s' "$input" | "$@" >"$tmp/actual" || true
  t_ok "$name" cmp -s "$tmp/expected" "$tmp/actual"
}
entry=$'/Arch Linux (hand-written)\n    protocol: linux'
setup=$'${CMDLINE}=root=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n'
kernels_setup=$'${CMDLINE}=root=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n'
block=$(arch_expected_block linux 7.3.7-arch1-1)
t_same_bytes "after_init keeps a trailing blank line" \
  "timeout: 3"$'\n\n'"$setup"$'\n'"$entry"$'\n\n' "timeout: 3"$'\n\n'"$entry"$'\n\n' arch_after_init 'root=x rw'
t_same_bytes "after_init adds a blank line after a line that is not blank" \
  $'timeout: 3\n\n'"$setup"$'\n'"$entry"$'\n' $'timeout: 3\n'"$entry"$'\n' arch_after_init 'root=x rw'
t_same_bytes "after_init adds no blank line at the start of the file" \
  "$setup"$'\n'"$entry" "$entry" arch_after_init 'root=x rw'
t_same_bytes "after_init keeps a missing final newline" \
  "timeout: 3"$'\n\n'"$setup"$'\n'"$entry" "timeout: 3"$'\n\n'"$entry" arch_after_init 'root=x rw'
t_same_bytes "fill_block fills the block where it is and keeps the final newline" \
  "timeout: 3"$'\n\n${CMDLINE}=root=x rw\n\n'"$block"$'\n\n'"$entry"$'\n' \
  "timeout: 3"$'\n\n'"$kernels_setup"$'\n'"$entry"$'\n' arch_fill_block linux 7.3.7-arch1-1
t_same_bytes "fill_block replaces a filled block and keeps what follows" \
  "timeout: 3"$'\n\n'"$block"$'\n\n'"$entry"$'\n' \
  "timeout: 3"$'\n\n'"$(arch_expected_block linux 7.3.7-arch1-1 linux-lts 6.18.67-1-lts)"$'\n\n'"$entry"$'\n' \
  arch_fill_block linux 7.3.7-arch1-1
t_fails "fill_block fails for a pkgbase without its version" arch_fill_block linux <<<"$kernels_setup"

file_list=$'/usr/\n/usr/lib/modules/\n/usr/lib/modules/7.3.7-arch1-1/\n/usr/lib/modules/7.3.7-arch1-1/pkgbase\n/usr/lib/modules/7.3.7-arch1-1/vmlinuz\n/usr/lib/modules/7.3.7-arch1-1/kernel/vmlinuz'
t_eq 7.3.7-arch1-1 "$(arch_vmlinuz_version <<<"$file_list")" "vmlinuz_version takes the modules directory of vmlinuz"
t_fails "vmlinuz_version fails without a vmlinuz" \
  arch_vmlinuz_version <<<$'/usr/\n/usr/lib/modules/7.3.7-arch1-1/pkgbase'

vm_ok() {
  printf '%s\n' "$file_list"
}
t_eq 7.3.7-arch1-1 "$(arch_kernel_version linux)" "kernel_version reads the installed package's file list"
t_eq 7.3.7-arch1-1 "$(arch_repo_version linux)" "repo_version reads the file list of the local repository's package"
vm_ok() {
  printf '%s' "$1"
}
t_eq "printf '[root]\\nsnapshot = True\\n' >/etc/snap-pac.ini" "$(arch_snap_pac_on)" "snap_pac_on writes the root section enabled"
t_done
