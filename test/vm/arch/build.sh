#!/bin/bash
set -euo pipefail

# Bump to rebuild the image with newer packages: the recipe hash covers this file.
revision=3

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
  exec "$elevate" env ARCH_MIRROR_URL="${ARCH_MIRROR_URL:-}" VM_OUT="${VM_OUT:-}" OVMF_DIR="${OVMF_DIR:-}" \
    LIMEN_BUILD_ELEVATED=1 "$BASH" "$recipe/build.sh" "$@"
fi
# Whatever the caller's umask, the image's directories and files get the usual modes: pacman's download user must
# traverse the directories, and systemd-networkd, which is not root, reads its configuration.
umask 022
repo=$(cd "$recipe/../../.." && pwd)
given_out=${VM_OUT:-$repo/out/vm}
# Absolute and without symlinks, as /proc/<pid>/root names the roots of the processes in the chroots.
out=$(realpath -m "$given_out")
hash=$("$recipe/../hash.sh" arch)
image=$out/arch-$hash
work=$image.tmp
mnt=$work/mnt
bootstrap=$work/root.x86_64
repo_path=/opt/limen-test/repo
local_repo=$mnt$repo_path
ovmf=${OVMF_DIR:-/usr/share/edk2/x64}
mirror=${ARCH_MIRROR_URL:-https://geo.mirror.pkgbuild.com}
mirror=${mirror%/}
archive=https://archive.archlinux.org/packages/l/linux
tarball=archlinux-bootstrap-x86_64.tar.zst
btrfs_options=rw,noatime,compress=zstd:3,space_cache=v2

if [ -f "$image/manifest" ]; then
  info "$given_out/arch-$hash is already built"
  exit 0
fi

for tool in truncate sfdisk losetup mknod blkid mount umount mountpoint chroot timeout flock unshare mkfs.vfat \
  mkfs.btrfs btrfs curl sha256sum zstd tar ssh-keygen qemu-system-x86_64 qemu-img; do
  command -v "$tool" >/dev/null || error "$tool is required"
done
[ -w /dev/kvm ] || error "/dev/kvm is not writable"
for firmware in OVMF_CODE.secure.4m.fd OVMF_VARS.4m.fd; do
  [ -f "$ovmf/$firmware" ] || error "no $firmware in $ovmf, install edk2-ovmf or set OVMF_DIR"
done
# The mounts of a private mount namespace go away with the build however it ends, SIGKILL included, so the chroots'
# /dev, /proc and /sys never stay behind under out/ for an rm -rf to recurse into.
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

loop=
made_nodes=()
current_step=

step() {
  current_step=$1
  info "$1"
}

# The processes whose root lies in the work directory. A daemon that a command in a chroot leaves behind, such as
# the gpg-agent of pacman-key, keeps the chroot's mounts busy and the mount namespace alive.
chroot_pids() {
  local link root
  for link in /proc/[0-9]*/root; do
    root=$(readlink "$link" 2>/dev/null) || continue
    case $root in
      "$work" | "$work"/*)
        link=${link#/proc/}
        echo "${link%/root}"
        ;;
    esac
  done
}

stop_chroot_processes() {
  local pids
  mapfile -t pids < <(chroot_pids)
  [ "${#pids[@]}" -gt 0 ] || return 0
  kill "${pids[@]}" 2>/dev/null || true
  for _ in {1..50}; do
    [ -n "$(chroot_pids)" ] || return 0
    sleep 0.1
  done
  warning "processes in the bootstrap or the image did not stop: $(chroot_pids | tr '\n' ' ')"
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
  stop_chroot_processes
  # The bootstrap holds copies of the image's mounts, which keep the loop device busy.
  if mountpoint -q "$bootstrap"; then
    umount -R "$bootstrap" || warning "could not unmount $bootstrap, unmount it before the next build"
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
  for n in 1 2; do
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
  stop_chroot_processes
  umount -R "$mnt"
  losetup -d "$loop"
  loop=
  rm -f "${made_nodes[@]}"
  made_nodes=()
}

mount_image() {
  mount -t btrfs -o "$btrfs_options,subvol=/@" "${loop}p2" "$mnt"
  mkdir -p "$mnt/boot" "$mnt/.snapshots"
  mount -t btrfs -o "$btrfs_options,subvol=/@snapshots" "${loop}p2" "$mnt/.snapshots"
  mount -t vfat "${loop}p1" "$mnt/boot"
}

# mount_system <root>: /dev, /proc and /sys for the commands in a chroot at <root>, none of which can change the
# host. systemd's pacman hook runs systemd-tmpfiles --create even in a chroot, and its tmpfiles.d sets the modes and
# groups of device nodes such as /dev/kvm, so /dev is a tmpfs with device nodes of its own. A `w` line in any
# package's tmpfiles.d would write to /sys or /proc/sys, so both are read-only. The host's EFI variables would be
# reachable through /sys, as the older sysfs vars directory or through an efivarfs mounted there: all of
# /sys/firmware/efi is covered, so that no hook, however it is configured, can change the host's boot entries.
mount_system() {
  local node name major minor efi=$1/sys/firmware/efi
  # The modes of the filesystem package: pacman sees the mounts in their place and leaves the directories as they are.
  install -d -m 755 "$1/dev"
  install -d -m 555 "$1/proc" "$1/sys"
  mount -t tmpfs -o mode=755,nosuid dev "$1/dev"
  for node in null:1:3 zero:1:5 full:1:7 random:1:8 urandom:1:9 tty:5:0; do
    IFS=: read -r name major minor <<<"$node"
    mknod -m 666 "$1/dev/$name" c "$major" "$minor"
  done
  mkdir -m 755 "$1/dev/pts" "$1/dev/shm"
  mount -t devpts -o newinstance,ptmxmode=0666,mode=0620 devpts "$1/dev/pts"
  ln -s pts/ptmx "$1/dev/ptmx"
  mount -t tmpfs -o mode=1777,nosuid,nodev shm "$1/dev/shm"
  ln -s /proc/self/fd "$1/dev/fd"
  ln -s /proc/self/fd/0 "$1/dev/stdin"
  ln -s /proc/self/fd/1 "$1/dev/stdout"
  ln -s /proc/self/fd/2 "$1/dev/stderr"
  mount -t proc -o nosuid,nodev,noexec proc "$1/proc"
  mount --bind "$1/proc/sys" "$1/proc/sys"
  mount -o remount,bind,ro "$1/proc/sys"
  mount -t sysfs -o ro,nosuid,nodev,noexec sysfs "$1/sys"
  if [ -d "$efi" ]; then
    mount -t tmpfs -o ro tmpfs "$efi"
  fi
}

# The bootstrap's pacman works on the image, which the bootstrap sees at /mnt, as pacstrap does.
bootstrap_pacman() {
  chroot "$bootstrap" pacman --root /mnt --noconfirm "$@"
}

# download <file> <url>
download() {
  curl --fail --silent --show-error --location --output "$1" "$2" || error "downloading $2 failed"
}

# fetch_package <url> <directory in the image>: downloads a package and its signature and checks the signature
# against the bootstrap's keyring.
fetch_package() {
  local name=${1##*/} output
  download "$2/$name" "$1"
  download "$2/$name.sig" "$1.sig"
  if ! output=$(chroot "$bootstrap" pacman-key --verify "/mnt${2#"$mnt"}/$name.sig" 2>&1); then
    printf '%s\n' "$output" >&2
    error "the signature of $name does not verify against the Arch Linux keyring"
  fi
}

# installed_version <package>: the version of a package installed in the image, from pacman's database.
installed_version() {
  local entries=("$mnt/var/lib/pacman/local/$1"-[0-9]*)
  [ -d "${entries[0]}" ] || error "$1 is not installed in the image"
  echo "${entries[0]#"$mnt/var/lib/pacman/local/$1-"}"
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
flock -n "$lock" || error "another build or fetch of arch-$hash is running"
header "building $image (recipe revision $revision)"
rm -rf --one-file-system "$work"
mkdir -p "$mnt"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

step "fetching the bootstrap"
download "$work/sha256sums.txt" "$mirror/iso/latest/sha256sums.txt"
download "$work/$tarball" "$mirror/iso/latest/$tarball"
awk -v name="$tarball" '$2 == name' "$work/sha256sums.txt" >"$work/$tarball.sha256"
[ -s "$work/$tarball.sha256" ] || error "$mirror/iso/latest/sha256sums.txt has no checksum for $tarball"
(cd "$work" && sha256sum --check --quiet "$tarball.sha256") ||
  error "$tarball does not match its checksum in $mirror/iso/latest/sha256sums.txt"
zstd --decompress --stdout --quiet "$work/$tarball" | tar -xpf - --numeric-owner -C "$work" ||
  error "unpacking $tarball failed"
[ -x "$bootstrap/usr/bin/pacman" ] || error "$tarball has no root.x86_64/usr/bin/pacman"
rm "$work/$tarball" "$work/$tarball.sha256" "$work/sha256sums.txt"

step "partitioning the disk"
truncate -s 8G "$work/disk.raw"
sfdisk --quiet "$work/disk.raw" <<'EOF'
label: gpt
size=1GiB, type=U
type=L
EOF
attach
mkfs.vfat -F 32 -n ESP "${loop}p1"
mkfs.btrfs -q -L arch "${loop}p2"
mount -t btrfs "${loop}p2" "$mnt"
btrfs subvolume create "$mnt/@"
btrfs subvolume create "$mnt/@snapshots"
umount "$mnt"
mount_image
root_uuid=$(blkid -p -s UUID -o value "${loop}p2")
esp_uuid=$(blkid -p -s UUID -o value "${loop}p1")

step "preparing the bootstrap"
mount_system "$mnt"
# pacman checks the free space on the mount of its cache, so / must be a mount point in the chroot.
mount --bind "$bootstrap" "$bootstrap"
mount_system "$bootstrap"
mkdir -p "$bootstrap/mnt"
mount --rbind "$mnt" "$bootstrap/mnt"
rm -f "$bootstrap/etc/resolv.conf"
cp -L /etc/resolv.conf "$bootstrap/etc/resolv.conf"
echo "Server = $mirror/\$repo/os/\$arch" >"$bootstrap/etc/pacman.d/mirrorlist"
# The sandbox of pacman's downloads needs Landlock, which the build host's kernel may lack.
sed -i '/^\[options\]$/a DisableSandbox' "$bootstrap/etc/pacman.conf"
chroot "$bootstrap" pacman-key --init
chroot "$bootstrap" pacman-key --populate
# The bootstrap's keyring is as old as its tarball, up to a month. pacman fetches the keys it lacks, pacman-key
# --verify does not.
chroot "$bootstrap" pacman -Sy --needed --noconfirm archlinux-keyring
mkdir -p "$mnt/var/lib/pacman" "$mnt/var/cache/pacman/pkg" "$mnt/var/log"

step "installing the base system"
# snap-pac's post hook runs in the transaction that installs it, before any snapper config exists.
SNAP_PAC_SKIP=y bootstrap_pacman -Sy base mkinitcpio limine btrfs-progs openssh efibootmgr dosfstools snapper snap-pac sbctl
# pacman --root keeps its downloads in the bootstrap's cache, and the scenarios reinstall limine and mkinitcpio
# without the network. The digit after the name tells mkinitcpio's package from mkinitcpio-busybox's.
for cached in limine mkinitcpio; do
  packages=("$bootstrap/var/cache/pacman/pkg/$cached"-[0-9]*.pkg.tar.zst)
  [ "${#packages[@]}" -eq 1 ] && [ -f "${packages[0]}" ] ||
    error "expected one $cached package in the bootstrap's cache, found: ${packages[*]}"
  cp "${packages[0]}" "$mnt/var/cache/pacman/pkg/"
done

step "configuring snapper"
# create-config refuses the /.snapshots that already is the @snapshots subvolume, so the config comes from the template.
# snapper's timers stay disabled. snap-pac takes no snapshot until a scenario sets snapshot = True for root in its ini.
mkdir -p "$mnt/etc/snapper/configs" "$mnt/etc/conf.d"
chroot "$mnt" cp /usr/share/snapper/config-templates/default /etc/snapper/configs/root
sed -i -e 's|^SUBVOLUME=.*|SUBVOLUME="/"|' -e 's|^ALLOW_USERS=.*|ALLOW_USERS="tester"|' "$mnt/etc/snapper/configs/root"
echo 'SNAPPER_CONFIGS="root"' >"$mnt/etc/conf.d/snapper"
printf '[root]\nsnapshot = False\n' >"$mnt/etc/snap-pac.ini"
grep -qxF 'SUBVOLUME="/"' "$mnt/etc/snapper/configs/root" || error "the snapper config does not set SUBVOLUME"
grep -qxF 'ALLOW_USERS="tester"' "$mnt/etc/snapper/configs/root" || error "the snapper config does not set ALLOW_USERS"
grep -qxF 'SNAPPER_CONFIGS="root"' "$mnt/etc/conf.d/snapper" || error "/etc/conf.d/snapper does not set SNAPPER_CONFIGS"

step "preparing the boot files"
# cp, not install: the ESP is FAT, which refuses chmod
mkdir -p "$mnt/boot/EFI/limine"
cp "$mnt/usr/share/limine/BOOTX64.EFI" "$mnt/boot/EFI/limine/"
# autodetect in the chroot sees the build host's hardware, so the VM's drivers are named. The first boot removes
# this and rebuilds the initramfs with what autodetect finds in the VM.
mkdir -p "$mnt/etc/mkinitcpio.conf.d"
echo 'MODULES=(virtio_blk virtio_pci btrfs)' >"$mnt/etc/mkinitcpio.conf.d/10-limen-vm.conf"
# mkinitcpio's sd-vconsole hook reads it.
echo KEYMAP=us >"$mnt/etc/vconsole.conf"
ln -sf /usr/share/zoneinfo/UTC "$mnt/etc/localtime"
cat >"$mnt/etc/fstab" <<EOF
UUID=$root_uuid / btrfs $btrfs_options,subvol=/@ 0 0
UUID=$root_uuid /.snapshots btrfs $btrfs_options,subvol=/@snapshots 0 0
UUID=$esp_uuid /boot vfat defaults 0 2
EOF
echo limen-vm >"$mnt/etc/hostname"
# Without a machine ID, systemd takes a boot for the first one, where systemd-firstboot waits for answers on the
# console.
chroot "$mnt" systemd-machine-id-setup

step "installing the kernel"
# The image runs an older linux than the mirror's, so that the local repository can hold the mirror's for an
# in-place upgrade. Its package stays in pacman's cache, for a reinstall without the network.
current=$(bootstrap_pacman -Sddp --print-format %v linux)
listing=$(curl --fail --silent --show-error --location "$archive/") || error "listing $archive/ failed"
older=
while IFS= read -r version; do
  if [ "$(chroot "$bootstrap" vercmp "$version" "$current")" -lt 0 ]; then
    older=$version
    break
  fi
done < <(grep -oE 'href="linux-[^"/]+-x86_64\.pkg\.tar\.zst"' <<<"$listing" |
  sed -E 's/^href="linux-(.*)-x86_64\.pkg\.tar\.zst"$/\1/' | sort -Vru)
[ -n "$older" ] || error "$archive/ has no linux older than $current, the mirror's"
info "linux $older from the Arch Linux Archive, the mirror has $current"
fetch_package "$archive/linux-$older-x86_64.pkg.tar.zst" "$mnt/var/cache/pacman/pkg"
bootstrap_pacman -U "/mnt/var/cache/pacman/pkg/linux-$older-x86_64.pkg.tar.zst"
for file in vmlinuz-linux initramfs-linux.img; do
  [ -f "$mnt/boot/$file" ] || error "mkinitcpio's hook wrote no /boot/$file"
done
modules=$(grep -lx linux "$mnt"/usr/lib/modules/*/pkgbase) ||
  error "no /usr/lib/modules/*/pkgbase in the image names linux"
modules=${modules%/pkgbase}
kernel=${modules##*/}
sed "s/@ROOT_UUID@/$root_uuid/g" "$recipe/fixtures/limine.conf.in" >"$mnt/boot/EFI/limine/limine.conf"

step "building the local repository"
mkdir -p "$local_repo"
# The targets and the dependencies the image lacks, which is what the scenarios install offline. The cache is the
# empty repository, as pacman prints the path of a cached package instead of its URL.
targets=$(bootstrap_pacman -Sp --cachedir "/mnt$repo_path" --print-format '%n %v %l' linux linux-lts dracut tree)
[ -n "$targets" ] || error "pacman found no packages for the local repository"
repo_files=()
repo_linux=
repo_linux_lts=
repo_dracut=
repo_tree=
while read -r name version url <&3; do
  fetch_package "$url" "$local_repo"
  repo_files+=("/mnt$repo_path/${url##*/}")
  case $name in
    linux) repo_linux=$version ;;
    linux-lts) repo_linux_lts=$version ;;
    dracut) repo_dracut=$version ;;
    tree) repo_tree=$version ;;
  esac
done 3<<<"$targets"
for name in linux linux-lts dracut tree; do
  version=repo_${name//-/_}
  [ -n "${!version}" ] || error "pacman put no $name in the local repository"
done
chroot "$bootstrap" repo-add --include-sigs "/mnt$repo_path/limen-test.db.tar.gz" "${repo_files[@]}"
install -m 644 "$recipe/fixtures/pacman-local.conf" "$mnt/opt/limen-test/pacman.conf"

step "removing the bootstrap"
stop_chroot_processes
umount -R "$bootstrap"
rm -rf --one-file-system "$bootstrap"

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
mkdir -p "$mnt/etc/systemd/network"
cat >"$mnt/etc/systemd/network/20-limen-vm.network" <<'EOF'
[Match]
Name=en*

[Network]
DHCP=yes
EOF
chroot "$mnt" systemctl enable sshd.service systemd-networkd.service

step "booting the image once"
install -D -m 755 "$recipe/firstboot/run" "$mnt/usr/local/bin/limen-firstboot"
install -D -m 644 "$recipe/firstboot/limen-firstboot.service" "$mnt/etc/systemd/system/limen-firstboot.service"
chroot "$mnt" systemctl enable limen-firstboot.service
cp "$mnt/boot/vmlinuz-linux" "$work/vmlinuz"
cp "$mnt/boot/initramfs-linux.img" "$work/initramfs.img"
detach
cp "$ovmf/OVMF_VARS.4m.fd" "$work/ovmf-vars.fd"
# systemd stops writing status lines to the console once a getty on it has waited 5 s for the boot to end, and this
# boot lasts until the first-boot service ends. With no getty on the serial console, the log shows how that service
# ended and how far the power-off got.
first_boot_cmdline="root=UUID=$root_uuid rootflags=subvol=/@ rw console=ttyS0,115200 panic=10"
first_boot_cmdline+=" systemd.mask=serial-getty@ttyS0.service"
qemu_status=0
# --foreground leaves QEMU in the terminal's process group, so that Ctrl-C stops it. panic=10 with -no-reboot ends a
# kernel panic. A root that never appears leaves the systemd initramfs in its emergency shell until the timeout.
timeout --foreground 900 qemu-system-x86_64 \
  -machine q35,smm=on -accel kvm -cpu host -smp 2 -m 2048 \
  -global driver=cfi.pflash01,property=secure,value=on \
  -drive "if=pflash,format=raw,readonly=on,file=$ovmf/OVMF_CODE.secure.4m.fd" \
  -drive "if=pflash,format=raw,file=$work/ovmf-vars.fd" \
  -drive "if=virtio,format=raw,file=$work/disk.raw" \
  -kernel "$work/vmlinuz" -initrd "$work/initramfs.img" \
  -append "$first_boot_cmdline" \
  -nic none -display none -no-reboot -pidfile "$work/qemu.pid" \
  -serial "file:$work/firstboot.log" || qemu_status=$?
[ "$qemu_status" -ne 124 ] || error "the first boot did not power off within 900 seconds, see $work/firstboot.log"
[ "$qemu_status" -eq 0 ] || error "QEMU failed during the first boot (exit $qemu_status), see $work/firstboot.log"
grep -q 'limen-firstboot: done' "$work/firstboot.log" ||
  error "the first boot did not finish, see $work/firstboot.log"

step "removing the first-boot service"
attach
mount_image
rm "$mnt/etc/systemd/system/multi-user.target.wants/limen-firstboot.service" \
  "$mnt/etc/systemd/system/limen-firstboot.service" "$mnt/usr/local/bin/limen-firstboot"
mkinitcpio=$(installed_version mkinitcpio)
snapper=$(installed_version snapper)
snap_pac=$(installed_version snap-pac)
limine=$(installed_version limine)
initramfs_bytes=$(stat -c %s "$mnt/boot/initramfs-linux.img")
detach

step "compressing the disk"
qemu-img convert -c -O qcow2 "$work/disk.raw" "$work/disk.qcow2"
rm "$work/disk.raw"
rmdir "$mnt"
rm "$work/vmlinuz" "$work/initramfs.img" "$work/firstboot.log"
rm -f "$work/qemu.pid"
edk2=$(xbps-query -p pkgver edk2-ovmf 2>/dev/null) || true
cat >"$work/manifest" <<EOF
image=arch
recipe=$hash
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
kernel=$kernel
linux=$older
repo_linux=$repo_linux
repo_linux_lts=$repo_linux_lts
repo_dracut=$repo_dracut
repo_tree=$repo_tree
mkinitcpio=$mkinitcpio
snapper=$snapper
snap_pac=$snap_pac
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
vm_prune_images arch "$hash"
success "built $image"
