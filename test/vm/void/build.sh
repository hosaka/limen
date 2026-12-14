#!/bin/bash
set -euo pipefail

# Bump to rebuild the image with newer packages: the recipe hash covers this file.
revision=1

recipe=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=test/vm/lib.sh
. "$recipe/../lib.sh"
if [ "$(id -u)" -ne 0 ]; then
  # A tool that runs the script without making it root would otherwise send it round forever.
  [ -z "${LIMEN_BUILD_ELEVATED:-}" ] || error "the privilege tool did not run build.sh as root"
  if [ -n "${VM_SUDO:-}" ]; then
    elevate=$VM_SUDO
  elif command -v sudo >/dev/null; then
    elevate=sudo
  elif command -v doas >/dev/null && [ -f /etc/doas.conf ]; then
    elevate=doas
  else
    error "must run as root, and neither sudo nor doas is available"
  fi
  # doas drops the environment and sudo may, so the settings travel as arguments; empty means unset.
  exec "$elevate" env XBPS_MIRROR_URL="${XBPS_MIRROR_URL:-}" VM_OUT="${VM_OUT:-}" OVMF_DIR="${OVMF_DIR:-}" \
    LIMEN_BUILD_ELEVATED=1 "$BASH" "$recipe/build.sh" "$@"
fi
repo=$(cd "$recipe/../../.." && pwd)
given_out=${VM_OUT:-$repo/out/vm}
# xbps takes relative -C and -c paths as relative to the image root
out=$(realpath -m "$given_out")
hash=$("$recipe/../hash.sh" void)
image=$out/void-$hash
work=$image.tmp
mnt=$work/mnt
conf=$work/xbps.d
cache=$work/cache
local_repo=$mnt/opt/limen-test/repo
ovmf=${OVMF_DIR:-/usr/share/edk2/x64}
mirror=${XBPS_MIRROR_URL:-https://repo-default.voidlinux.org}
btrfs_options=rw,noatime,compress=zstd:3,space_cache=v2

if [ -f "$image/manifest" ]; then
  info "$given_out/void-$hash is already built"
  exit 0
fi

for tool in truncate sfdisk losetup mknod blkid mount umount mountpoint chroot timeout flock unshare mkfs.vfat \
  mkfs.btrfs btrfs xbps-install xbps-query xbps-rindex ssh-keygen qemu-system-x86_64 qemu-img; do
  command -v "$tool" >/dev/null || error "$tool is required"
done
[ -w /dev/kvm ] || error "/dev/kvm is not writable"
for firmware in OVMF_CODE.secure.4m.fd OVMF_VARS.4m.fd; do
  [ -f "$ovmf/$firmware" ] || error "no $firmware in $ovmf, install edk2-ovmf or set OVMF_DIR"
done
# The mounts of a private mount namespace go away with the build however it ends, SIGKILL included, so the binds
# of the host's /dev, /proc and /sys never stay behind under out/ for an rm -rf to recurse into.
[ -n "${LIMEN_BUILD_NS:-}" ] || LIMEN_BUILD_NS=1 exec unshare --mount --propagation private -- "$BASH" "$recipe/build.sh" "$@"
if mountpoint -q "$mnt"; then
  error "$mnt is still mounted by an earlier build, unmount it first"
fi
# Through doas or sudo the image goes to the user who asked for it: run.sh runs as that user and reads its key.
owner=${DOAS_USER:-${SUDO_USER:-}}
[ "$owner" != root ] || owner=
if [ -n "$owner" ]; then
  owner_uid=$(id -u "$owner") || error "no user $owner, named by DOAS_USER or SUDO_USER"
  owner_gid=$(id -g "$owner")
fi

export XBPS_ARCH=x86_64
loop=
made_nodes=()
current_step=

step() {
  current_step=$1
  info "$1"
}

cleanup() {
  local status=$? pid
  # A second Ctrl-C must not cut the cleanup short and leave the loop device attached.
  trap '' INT TERM
  set +e
  # A pid can be reused once its QEMU is gone: only a process started with this build's pid file counts.
  if pid=$(cat "$work/qemu.pid" 2>/dev/null) && grep -qaF "$work/qemu.pid" "/proc/$pid/cmdline" 2>/dev/null; then
    kill "$pid"
  fi
  if [ -n "$loop" ]; then
    if mountpoint -q "$mnt"; then
      umount -R "$mnt" || warning "could not unmount $mnt, unmount it before the next build"
    fi
    losetup -d "$loop"
  fi
  rm -f "${made_nodes[@]}"
  if [ "$status" -ne 0 ]; then
    fail "failed while $current_step" || true
    if [ -d "$work" ]; then
      warning "kept $work"
    fi
    exit 1
  fi
}

# Containers have no udev: the partition nodes may never appear, but sysfs has their numbers. A node that
# exists must match them, as loop partitions share their major number with NVMe partitions.
attach() {
  loop=$(losetup --find --show --partscan "$work/disk.raw")
  local name=${loop#/dev/} n dev
  for n in 1 2 3; do
    for _ in {1..50}; do
      [ -b "${loop}p$n" ] && break
      sleep 0.1
    done
    dev=$(cat "/sys/block/$name/${name}p$n/dev") || error "$loop has no partition $n"
    if [ ! -e "${loop}p$n" ]; then
      mknod "${loop}p$n" b "${dev%:*}" "${dev#*:}"
      made_nodes+=("${loop}p$n")
    fi
    [ "$(stat -c %Hr:%Lr "${loop}p$n")" = "$dev" ] || error "${loop}p$n is not partition $n of $loop"
  done
}

detach() {
  umount -R "$mnt"
  losetup -d "$loop"
  loop=
  rm -f "${made_nodes[@]}"
  made_nodes=()
}

mount_image() {
  mount -t btrfs -o "$btrfs_options,subvol=/@" "${loop}p2" "$mnt"
  mkdir -p "$mnt/boot" "$mnt/home" "$mnt/.snapshots" "$mnt/var/log"
  mount -t btrfs -o "$btrfs_options,subvol=/@home" "${loop}p2" "$mnt/home"
  mount -t btrfs -o "$btrfs_options,subvol=/@snapshots" "${loop}p2" "$mnt/.snapshots"
  mount -t btrfs -o "$btrfs_options,subvol=/@varlog" "${loop}p2" "$mnt/var/log"
  mount -t vfat "${loop}p1" "$mnt/boot"
}

xbps_install() {
  xbps-install -S -y -r "$mnt" -C "$conf" "$@"
}

if [ -n "$owner" ]; then
  missing=()
  dir=$out
  while [ ! -d "$dir" ]; do
    missing=("$dir" "${missing[@]}")
    dir=$(dirname "$dir")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    install -d -o "$owner_uid" -g "$owner_gid" "${missing[@]}"
  fi
fi
mkdir -p "$out"
exec {lock}>"$image.lock"
[ -z "$owner" ] || chown "$owner_uid:$owner_gid" "$image.lock"
flock -n "$lock" || error "another build or fetch of void-$hash is running"
header "building $image (recipe revision $revision)"
rm -rf --one-file-system "$work"
mkdir -p "$mnt"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

step "partitioning the disk"
truncate -s 8G "$work/disk.raw"
sfdisk --quiet "$work/disk.raw" <<'EOF'
label: gpt
size=1GiB, type=U
size=7104MiB, type=L
type=U
EOF
attach
mkfs.vfat -F 32 -n ESP "${loop}p1"
mkfs.btrfs -q -L void "${loop}p2"
# The scan scenario uses it as another system's ESP.
mkfs.vfat -n STANDIN "${loop}p3"
mount -t btrfs "${loop}p2" "$mnt"
for subvolume in @ @home @snapshots @varlog; do
  btrfs subvolume create "$mnt/$subvolume"
done
umount "$mnt"
mount_image
root_uuid=$(blkid -p -s UUID -o value "${loop}p2")
esp_uuid=$(blkid -p -s UUID -o value "${loop}p1")

step "configuring xbps"
mkdir -p "$conf" "$mnt/etc/xbps.d" "$mnt/var/db/xbps/keys"
# Named like the file of the xbps package, so that it replaces the official repository once xbps is in the image
echo "repository=${mirror%/}/current" >"$conf/00-repository-main.conf"
cp "$recipe/fixtures/xbps.conf" "$conf/10-limen-image.conf"
cp "$recipe/fixtures/xbps.conf" "$mnt/etc/xbps.d/10-limen-image.conf"
cp /var/db/xbps/keys/* "$mnt/var/db/xbps/keys/"

step "installing the base system"
xbps_install -c "$cache" base-system limine dracut btrfs-progs efibootmgr openssh util-linux snapper dbus sbctl

step "preparing the boot files"
# cp, not install: the ESP is FAT, which refuses chmod
mkdir -p "$mnt/boot/EFI/limine"
cp "$mnt/usr/share/limine/BOOTX64.EFI" "$mnt/boot/EFI/limine/"
# Host-only detection in the chroot would see the build host's devices; the first boot switches to host-only.
mkdir -p "$mnt/etc/dracut.conf.d"
cat >"$mnt/etc/dracut.conf.d/10-limen-vm.conf" <<'EOF'
hostonly="no"
drivers="virtio_blk virtio_pci btrfs vfat"
EOF
cat >"$mnt/etc/fstab" <<EOF
UUID=$root_uuid / btrfs $btrfs_options,subvol=/@ 0 0
UUID=$root_uuid /home btrfs $btrfs_options,subvol=/@home 0 0
UUID=$root_uuid /.snapshots btrfs $btrfs_options,subvol=/@snapshots 0 0
UUID=$root_uuid /var/log btrfs $btrfs_options,subvol=/@varlog 0 0
UUID=$esp_uuid /boot vfat defaults 0 2
EOF
echo limen-vm >"$mnt/etc/hostname"

step "installing the kernel"
for fs in dev proc sys; do
  mkdir -p "$mnt/$fs"
  mount --rbind "/$fs" "$mnt/$fs"
  mount --make-rslave "$mnt/$fs"
done
# The host's EFI variables are reachable through /sys, as efivarfs or as the older sysfs vars directory: cover
# all of /sys/firmware/efi, so that no kernel hook in the image, however it is configured, can change the host's
# boot entries. The image's copy of the efivarfs mount is unmounted first, which leaves the host's in place,
# because under the cover umount -R could no longer reach it.
efi=$mnt/sys/firmware/efi
if [ -d "$efi" ]; then
  if mountpoint -q "$efi/efivars"; then
    umount "$efi/efivars"
  fi
  mount -t tmpfs -o ro tmpfs "$efi"
fi
xbps_install -c "$cache" linux6.18
mapfile -t kernels < <(find "$mnt/boot" -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n')
[ "${#kernels[@]}" -eq 1 ] || error "expected one vmlinuz-* in /boot of the image, found ${#kernels[@]}"
kernel=${kernels[0]#vmlinuz-}
[ -f "$mnt/boot/initramfs-$kernel.img" ] || error "dracut wrote no /boot/initramfs-$kernel.img"
sed -e "s/@ROOT_UUID@/$root_uuid/g" -e "s/@KERNEL@/$kernel/g" "$recipe/fixtures/limine.conf.in" \
  >"$mnt/boot/EFI/limine/limine.conf"

step "building the local repository"
mkdir -p "$local_repo"
xbps_install -c "$local_repo" --download-only linux6.12
xbps-rindex -a "$local_repo"/*.xbps
second_kernel=$(xbps-query -i --repository="$local_repo" -p pkgver linux6.12) || true
[ -n "$second_kernel" ] || error "linux6.12 is not in the local repository $local_repo"
second_kernel=${second_kernel#linux6.12-}

step "setting up access"
chroot "$mnt" useradd -m -u 1000 -U tester
# * rather than !: sshd takes ! for a locked account and refuses even a key
chroot "$mnt" usermod -p '*' root
chroot "$mnt" usermod -p '*' tester
ssh-keygen -q -t ed25519 -N '' -C limen-vm -f "$work/id_ed25519"
install -d -m 700 "$mnt/root/.ssh" "$mnt/home/tester/.ssh"
install -m 600 "$work/id_ed25519.pub" "$mnt/root/.ssh/authorized_keys"
install -m 600 "$work/id_ed25519.pub" "$mnt/home/tester/.ssh/authorized_keys"
chroot "$mnt" chown -R tester:tester /home/tester/.ssh
chroot "$mnt" ssh-keygen -A
read -r key_type key _ <"$mnt/etc/ssh/ssh_host_ed25519_key.pub"
echo "limen-vm $key_type $key" >"$work/known_hosts"
for service in sshd dhcpcd dbus; do
  [ -d "$mnt/etc/sv/$service" ] || error "the image has no service $service"
  ln -s "/etc/sv/$service" "$mnt/etc/runit/runsvdir/default/"
done

step "configuring snapper"
# create-config refuses the /.snapshots that already is the @snapshots subvolume, so the config comes from the template.
# dbus starts snapperd on demand, which is why only dbus is enabled as a service.
mkdir -p "$mnt/etc/snapper/configs" "$mnt/etc/conf.d"
chroot "$mnt" cp /usr/share/snapper/config-templates/default /etc/snapper/configs/root
sed -i -e 's|^SUBVOLUME=.*|SUBVOLUME="/"|' -e 's|^ALLOW_USERS=.*|ALLOW_USERS="tester"|' "$mnt/etc/snapper/configs/root"
echo 'SNAPPER_CONFIGS="root"' >"$mnt/etc/conf.d/snapper"
grep -qxF 'SUBVOLUME="/"' "$mnt/etc/snapper/configs/root" || error "the snapper config does not set SUBVOLUME"
grep -qxF 'ALLOW_USERS="tester"' "$mnt/etc/snapper/configs/root" || error "the snapper config does not set ALLOW_USERS"
grep -qxF 'SNAPPER_CONFIGS="root"' "$mnt/etc/conf.d/snapper" || error "/etc/conf.d/snapper does not set SNAPPER_CONFIGS"

step "booting the image once"
install -D -m 755 "$recipe/firstboot/run" "$mnt/etc/sv/limen-firstboot/run"
ln -s /etc/sv/limen-firstboot "$mnt/etc/runit/runsvdir/default/"
cp "$mnt/boot/vmlinuz-$kernel" "$work/vmlinuz"
cp "$mnt/boot/initramfs-$kernel.img" "$work/initramfs.img"
detach
cp "$ovmf/OVMF_VARS.4m.fd" "$work/ovmf-vars.fd"
qemu_status=0
# --foreground leaves QEMU in the terminal's process group, so that Ctrl-C stops it. dracut honors rd.emergency only
# with rd.shell=0, otherwise it opens a shell on ttyS0 that gets no input from -serial file:. rd.retry=30 cuts the
# default 180 s wait for a root that never appears, and panic=10 with -no-reboot ends a kernel panic. Together a failed
# boot powers off within about a minute instead of at the timeout.
timeout --foreground 900 qemu-system-x86_64 \
  -machine q35,smm=on -accel kvm -cpu host -smp 2 -m 2048 \
  -global driver=cfi.pflash01,property=secure,value=on \
  -drive "if=pflash,format=raw,readonly=on,file=$ovmf/OVMF_CODE.secure.4m.fd" \
  -drive "if=pflash,format=raw,file=$work/ovmf-vars.fd" \
  -drive "if=virtio,format=raw,file=$work/disk.raw" \
  -kernel "$work/vmlinuz" -initrd "$work/initramfs.img" \
  -append "root=UUID=$root_uuid rootflags=subvol=@ rw console=ttyS0,115200 rd.shell=0 rd.emergency=poweroff rd.retry=30 panic=10" \
  -nic none -display none -no-reboot -pidfile "$work/qemu.pid" \
  -serial "file:$work/firstboot.log" || qemu_status=$?
[ "$qemu_status" -ne 124 ] || error "the first boot did not power off within 900 seconds, see $work/firstboot.log"
[ "$qemu_status" -eq 0 ] || error "QEMU failed during the first boot (exit $qemu_status), see $work/firstboot.log"
grep -q 'limen-firstboot: done' "$work/firstboot.log" ||
  error "the first boot did not finish, see $work/firstboot.log"

step "removing the first-boot service"
attach
mount_image
rm "$mnt/etc/runit/runsvdir/default/limen-firstboot"
rm -r "$mnt/etc/sv/limen-firstboot"
kernel=$(xbps-query -r "$mnt" -p pkgver linux6.18)
kernel=${kernel#linux6.18-}
limine=$(xbps-query -r "$mnt" -p pkgver limine)
initramfs_bytes=$(stat -c %s "$mnt/boot/initramfs-$kernel.img")
detach

step "compressing the disk"
qemu-img convert -c -O qcow2 "$work/disk.raw" "$work/disk.qcow2"
rm "$work/disk.raw"
rmdir "$mnt"
rm -r "$conf" "$cache"
rm "$work/vmlinuz" "$work/initramfs.img" "$work/firstboot.log"
rm -f "$work/qemu.pid"
edk2=$(xbps-query -p pkgver edk2-ovmf 2>/dev/null) || true
cat >"$work/manifest" <<EOF
image=void
recipe=$hash
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
kernel=$kernel
second_kernel=$second_kernel
limine=$limine
edk2=${edk2:-unknown}
initramfs_bytes=$initramfs_bytes
EOF
rm -rf --one-file-system "$image"
mv -T "$work" "$image"
if [ -n "$owner" ]; then
  step "handing $image to $owner"
  chown -R "$owner_uid:$owner_gid" "$image"
fi
vm_prune_images void "$hash"
success "built $image"
