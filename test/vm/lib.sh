#!/bin/bash
# Sourced; the caller sets IMAGE_DIR (a built image) and RUN_DIR (this run's directory).
# Every function reports failure through its status rather than relying on set -e, which is off inside
# command substitutions and in callers that test the status.
set -euo pipefail

vm_repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
# shellcheck source=test/vm/log.sh
. "$vm_repo/test/vm/log.sh"

assert_eq() {
  [ "$1" != "$2" ] || return 0
  if [[ $1$2 == *$'\n'* ]]; then
    diff -u --label expected --label actual <(printf '%s\n' "$1") <(printf '%s\n' "$2") >&2 || true
    fail "$3 differs, see the diff above"
    return
  fi
  fail "$3: expected '$1', got '$2'"
}

assert_contains() {
  [[ $1 == *"$2"* ]] || fail "$3: '$2' not found in '$1'"
}

assert_files_eq() {
  diff -u "$1" "$2" >&2 || fail "$3: $2 differs from $1"
}

# after_init <cmdline>: limine.conf as limen init leaves it on an image with a /.snapshots, from stdin.
after_init() {
  local text before
  read_all text || return
  # With a newline in front, the first line too starts after a newline.
  text=$'\n'$text
  [[ $text == *$'\n/'* ]] || {
    fail "no entry to insert the limen lines above"
    return
  }
  before=${text%%$'\n'/*}$'\n'
  local lead=${before#$'\n'}
  # Like init, no blank line is added after one already there. Lines of only spaces are not counted as blank.
  [[ $before == $'\n' || $before == *$'\n\n' ]] || lead+=$'\n'
  printf '%s%s\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n%s' "$lead" "\${CMDLINE}=$1" "${text#"$before"}"
}

# read_all <variable> [<file>]: the file or stdin with all its trailing newlines, which $(…) would drop.
read_all() {
  local read_all_text
  read_all_text=$(
    cat "${@:2}" || exit
    printf .
  ) || return
  printf -v "$1" '%s' "${read_all_text%.}"
}

# snapshot_entry <number>: the lines of the snapshot's entry in limine.conf, none if it has no entry.
snapshot_entry() {
  local text
  text=$(vm_ok "cat /boot/EFI/limine/limine.conf") || return
  awk -v title="//$1  " '
    index($0, title) == 1 { found = 1; print; next }
    found && /^(\/|# END limen snapshots$)/ { exit }
    found { print }' <<<"$text"
}

# mount_field <mountinfo> <mount point> <field>: the field of the topmost mount at the mount point, counted from the
# start of the line or, when negative, from the end of the line.
mount_field() {
  awk -v point="$2" -v field="$3" '$5 == point { line = $0; n = field > 0 ? field : NF + 1 + field }
    END { if (line != "") { $0 = line; print $n } }' <<<"$1"
}

# The end of the guest's console as text: the firmware and Limine draw their screens with escape sequences and
# padding, which bury their messages, such as Limine's panic on a hash mismatch.
console_tail() {
  sed 's/\x1b\[[0-9;?=]*[A-Za-z]//g' "$RUN_DIR/serial.log" | LC_ALL=C tr -cd '[:print:]\n' | tr -s ' ' | tail -c 1000
}

vm_image_dir() {
  local hash
  hash=$("$vm_repo/test/vm/hash.sh" "$1") || return
  echo "${VM_OUT:-$vm_repo/out/vm}/$1-$hash"
}

vm_image_ready() {
  [ -f "$1/manifest" ]
}

# vm_prune_images <image> <hash>: keeps one image per distribution by removing the other recipes' images, work
# directories and locks. A recipe whose lock is held is being built or fetched, so it is left alone.
vm_prune_images() {
  local image=$1 current=$2 out=${VM_OUT:-$vm_repo/out/vm} path hash lock_file lock=
  local -A hashes=()
  for path in "$out/$image"-*; do
    hash=${path##*/"$image"-}
    hash=${hash%%.*}
    # Other images may start with this image's name, like void-extra, but a hash never has a dash.
    [[ $hash =~ ^[0-9a-f]+$ ]] && hashes[$hash]=1
  done
  for hash in "${!hashes[@]}"; do
    [ "$hash" != "$current" ] || continue
    lock=
    lock_file=$out/$image-$hash.lock
    if [ -e "$lock_file" ]; then
      if ! { exec {lock}<"$lock_file"; } 2>/dev/null; then
        warning "could not open $lock_file, leaving $out/$image-$hash"
        continue
      fi
      if ! flock -n "$lock"; then
        info "$out/$image-$hash is in use, leaving it"
        exec {lock}>&-
        continue
      fi
    fi
    for path in "$out/$image-$hash" "$out/$image-$hash.tmp" "$lock_file"; do
      [ -e "$path" ] || continue
      if rm -rf --one-file-system "$path" 2>/dev/null; then
        info "removed $path"
      else
        warning "could not remove $path, delete it by hand"
      fi
    done
    [ -z "$lock" ] || exec {lock}>&-
  done
}

vm_port() {
  cat "$RUN_DIR/port"
}

# The keepalives end a command within a minute of the guest going silent, which ConnectTimeout does not cover.
vm_ssh_options() {
  VM_SSH_OPTIONS=(-F none -i "$IMAGE_DIR/id_ed25519" -o IdentitiesOnly=yes -o IdentityAgent=none
    -o "UserKnownHostsFile=$IMAGE_DIR/known_hosts" -o HostKeyAlias=limen-vm -o StrictHostKeyChecking=yes
    -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=10 -o ServerAliveCountMax=6 -o LogLevel=ERROR)
}

# vm_ssh <user> <command>
vm_ssh() {
  local port
  port=$(vm_port) || return
  vm_ssh_options
  ssh "${VM_SSH_OPTIONS[@]}" -p "$port" "$1@127.0.0.1" "$2" </dev/null
}

# vm_probe <command>: for polls and power commands, which race the guest coming up or going away. A connection
# the guest drops holds ssh until the keepalives give up, too long for a poll. The status of a power command says
# nothing either way.
vm_probe() {
  local port
  port=$(vm_port) || return
  vm_ssh_options
  timeout --foreground 15 ssh "${VM_SSH_OPTIONS[@]}" -p "$port" root@127.0.0.1 "$1" </dev/null
}

# A pid can be reused once its QEMU is gone: only a process started with this run's pid file counts.
vm_is_qemu() {
  grep -qaF "$RUN_DIR/qemu.pid" "/proc/$1/cmdline" 2>/dev/null
}

vm_qemu_pid() {
  local pid
  pid=$(cat "$RUN_DIR/qemu.pid" 2>/dev/null) || return
  vm_is_qemu "$pid" || return
  echo "$pid"
}

vm_free_port() {
  local port
  for _ in {1..50}; do
    port=$((10000 + RANDOM % 20000))
    if ! (: <"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      echo "$port"
      return
    fi
  done
  fail "found no free local port"
}

vm_start() {
  local ovmf=${OVMF_DIR:-/usr/share/edk2/x64} port
  qemu-img create -q -f qcow2 -F qcow2 -b "$IMAGE_DIR/disk.qcow2" "$RUN_DIR/disk.qcow2" || return
  cp "$IMAGE_DIR/ovmf-vars.fd" "$RUN_DIR/ovmf-vars.fd" || return
  # QEMU binds the port only after vm_free_port found it free, and a VM started in between can take it.
  for attempt in 1 2 3; do
    port=$(vm_free_port) || return
    echo "$port" >"$RUN_DIR/port"
    if qemu-system-x86_64 \
      -machine q35,smm=on -accel kvm -cpu host -smp 1 -m 2048 \
      -global driver=cfi.pflash01,property=secure,value=on \
      -drive "if=pflash,format=raw,readonly=on,file=$ovmf/OVMF_CODE.secure.4m.fd" \
      -drive "if=pflash,format=raw,file=$RUN_DIR/ovmf-vars.fd" \
      -drive "if=virtio,format=qcow2,file=$RUN_DIR/disk.qcow2" \
      -nic "user,model=virtio-net-pci,restrict=on,hostfwd=tcp:127.0.0.1:$port-:22" \
      -serial "file:$RUN_DIR/serial.log" -display "${VM_DISPLAY:-none}" \
      -daemonize -pidfile "$RUN_DIR/qemu.pid"; then
      return
    fi
    if [ "$attempt" -lt 3 ]; then
      warning "QEMU did not start, trying again in case another program took port $port"
    fi
  done
  fail "QEMU did not start in 3 attempts"
}

vm_wait_ssh() {
  local timeout=${1:-180}
  local deadline=$((SECONDS + timeout))
  until vm_probe true >/dev/null 2>&1; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      fail "no ssh on port $(vm_port) after $timeout s"
      return
    fi
    sleep 1
  done
}

# vm_run [--as <user>] <command>
vm_run() {
  local user=root
  if [ "${1-}" = --as ]; then
    user=$2
    shift 2
  fi
  VM_STATUS=0
  vm_ssh "$user" "$1" >"$RUN_DIR/ssh.out" 2>"$RUN_DIR/ssh.err" || VM_STATUS=$?
  read_all VM_STDOUT "$RUN_DIR/ssh.out" || return
  read_all VM_STDERR "$RUN_DIR/ssh.err" || return
  VM_STDOUT=${VM_STDOUT%$'\n'}
  VM_STDERR=${VM_STDERR%$'\n'}
  if [ "$VM_STATUS" -eq 255 ]; then
    fail "could not reach the guest over ssh to run '$1': $VM_STDERR"
  fi
}

# vm_ok [--as <user>] <command>
vm_ok() {
  vm_run "$@" || return
  if [ "$VM_STATUS" -ne 0 ]; then
    fail "'${*: -1}' exited with $VM_STATUS: $VM_STDERR"
    return
  fi
  [ -z "$VM_STDOUT" ] || printf '%s\n' "$VM_STDOUT"
}

vm_copy_in() {
  local port
  port=$(vm_port) || return
  vm_ssh_options
  scp -r "${VM_SSH_OPTIONS[@]}" -P "$port" "$1" "root@127.0.0.1:$2"
}

vm_copy_out() {
  local port
  port=$(vm_port) || return
  vm_ssh_options
  scp -r "${VM_SSH_OPTIONS[@]}" -P "$port" "root@127.0.0.1:$1" "$2"
}

# vm_wait_boot <old boot id>
vm_wait_boot() {
  local new deadline=$((SECONDS + 180))
  until new=$(vm_probe "cat /proc/sys/kernel/random/boot_id" 2>/dev/null) && [ "$new" != "$1" ]; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      fail "the guest did not come back within 180 s of the reboot"
      return
    fi
    sleep 2
  done
}

vm_reboot() {
  local old
  old=$(vm_ok "cat /proc/sys/kernel/random/boot_id") || return
  vm_probe reboot >/dev/null 2>&1 || true
  vm_wait_boot "$old"
}

# vm_reboot_into_halt <text> <what>: reboots into a boot that halts with the text on the console, such as Limine's
# panic, and ends the VM. The halted guest has no ssh and cannot power off, so this reads the console instead and
# stops QEMU itself. <what> names the halt in the failure.
vm_reboot_into_halt() {
  local deadline=$((SECONDS + 120)) pid
  vm_probe reboot >/dev/null 2>&1 || true
  until grep -qF "$1" <<<"$(console_tail)"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      fail "no $2 within 120 s of the reboot, the console ends with:"$'\n'"$(console_tail)"
      return
    fi
    sleep 2
  done
  pid=$(vm_qemu_pid) || return
  kill "$pid"
  for _ in {1..30}; do
    vm_is_qemu "$pid" || return 0
    sleep 1
  done
  ! vm_is_qemu "$pid" || kill -9 "$pid"
}

# vm_power_cut <command>: runs the command and, once it succeeded, resets the guest through sysrq in the same
# shell, so that nothing writes the page cache back in between. The reset drops the connection, which ssh reports
# as 255, so any other status means the command failed and the guest was not reset.
vm_power_cut() {
  local old status=0 errors
  old=$(vm_ok "cat /proc/sys/kernel/random/boot_id") || return
  vm_ssh root "{ $1; } || exit; echo b >/proc/sysrq-trigger" >"$RUN_DIR/ssh.out" 2>"$RUN_DIR/ssh.err" || status=$?
  if [ "$status" -ne 255 ]; then
    read_all errors "$RUN_DIR/ssh.err" || return
    fail "'$1' exited with $status, the guest was not reset: ${errors%$'\n'}"
    return
  fi
  vm_wait_boot "$old"
}

vm_stop() {
  local pid
  pid=$(vm_qemu_pid) || return 0
  vm_probe poweroff >/dev/null 2>&1 || true
  for _ in {1..60}; do
    vm_is_qemu "$pid" || return 0
    sleep 1
  done
  warning "the guest did not power off within 60 s, killing QEMU"
  kill "$pid" 2>/dev/null || true
  for _ in {1..10}; do
    vm_is_qemu "$pid" || return 0
    sleep 1
  done
}

# vm_secure_boot_setup: from the firmware's setup mode, makes and enrolls Secure Boot keys, then turns
# secure_boot on. Secure Boot is on from the next boot.
vm_secure_boot_setup() {
  vm_ok "sbctl create-keys && sbctl enroll-keys -m" || return
  vm_secure_boot_switch_on
}

# vm_secure_boot_switch_on: sets Limine and limen up for the keys sbctl enrolled, as docs/secure-boot.md says.
vm_secure_boot_switch_on() {
  local conf=/boot/EFI/limine/limine.conf binary=/boot/EFI/limine/BOOTX64.EFI synced listed
  # Enrolling changes bytes that a signature covers, so it starts from the packaged binary, which has none, and the
  # binary is signed after it.
  vm_ok "cp /usr/share/limine/BOOTX64.EFI $binary.new && mv $binary.new $binary &&
    limine enroll-config $binary \$(b2sum $conf | cut -d ' ' -f 1) &&
    sbctl sign -s $binary" || return
  vm_ok "touch /etc/limen.conf && sed -i '/^secure_boot *=/d' /etc/limen.conf &&
    echo 'secure_boot = yes' >>/etc/limen.conf" || return
  synced=$(vm_ok "limen sync") || return
  assert_contains "$synced" "limen: enrolled limine.conf in $binary and signed it" \
    "the output of limen sync after turning secure_boot on" || return
  # sbctl's own hooks sign again only the files in its database, which sbctl sign -s adds the binary to.
  listed=$(vm_ok "sbctl list-files 2>&1") || return
  assert_contains "$listed" "$binary" "the files in sbctl's database after turning secure_boot on"
}

# vm_efi_variable <name>: the last byte of the EFI global variable, which holds the value of SecureBoot and
# SetupMode after the four bytes of the variable's attributes.
vm_efi_variable() {
  local bytes values
  bytes=$(vm_ok "od -An -v -tu1 /sys/firmware/efi/efivars/$1-8be4df61-93ca-11d2-aa0d-00e098032b8c") || return
  read -ra values <<<"${bytes//$'\n'/ }"
  [ "${#values[@]}" -gt 0 ] || fail "the EFI variable $1 is empty" || return
  echo "${values[-1]}"
}

# Limine enforces Secure Boot only outside setup mode, so SecureBoot alone does not say it is active.
vm_secure_boot_active() {
  local secure_boot setup_mode
  secure_boot=$(vm_efi_variable SecureBoot) || return
  setup_mode=$(vm_efi_variable SetupMode) || return
  [ "$secure_boot" = 1 ] && [ "$setup_mode" = 0 ] ||
    fail "Secure Boot is not active: SecureBoot is $secure_boot and SetupMode is $setup_mode"
}

# vm_reboot_secure_boot <when>: reboots, and checks that the firmware enforces Secure Boot in the new boot. <when>
# names the boot in the failure, as in "after the kernel hook".
vm_reboot_secure_boot() {
  vm_reboot || fail "no boot $1, the console ends with:"$'\n'"$(console_tail)" || return
  vm_secure_boot_active
}

# vm_enrolled_hash <binary>: the hash enrolled in a Limine binary on the guest, the 128 bytes after the first
# ++CONFIG_B2SUM_SIGNATURE++.
vm_enrolled_hash() {
  vm_ok "offset=\$(LC_ALL=C grep -aboF '++CONFIG_B2SUM_SIGNATURE++' $1 | head -n 1 | cut -d : -f 1) &&
    [ -n \"\$offset\" ] && dd if=$1 bs=1 skip=\$((offset + 26)) count=128 status=none"
}

# The lines of limen's kernels block in limine.conf.
vm_kernels_block() {
  local text
  text=$(vm_ok "cat /boot/EFI/limine/limine.conf") || return
  sed -n '/^# BEGIN limen kernels$/,/^# END limen kernels$/p' <<<"$text"
}

# vm_path_digest <option>: the hash suffix of the option's first path in the entry lines on stdin, as in
# `module_path: boot():/limen/store/<name>#<digest>`, or nothing for a path without one.
vm_path_digest() {
  awk -v option="$1:" '$1 == option { at = index($2, "#"); if (at) print substr($2, at + 1); exit }'
}
