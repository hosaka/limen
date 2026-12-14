#!/bin/bash
set -euo pipefail

# A throwaway image that checks the README's CachyOS steps once. It is deleted before the branch is merged and stays
# out of CI. It reproduces what CachyOS's installer leaves on a disk with its defaults, Limine on btrfs: the installer
# is https://github.com/CachyOS/cachyos-calamares, branch cachyos, at the commit below of 2026-11-24, and the paths in
# that repository are named where the recipe follows them.
installer=2462d7a6124a1989d0d9747f67a0e97376e18f3d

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
hash=$("$recipe/../hash.sh" cachyos)
image=$out/cachyos-$hash
work=$image.tmp
mnt=$work/mnt
bootstrap=$work/root.x86_64
ovmf=${OVMF_DIR:-/usr/share/edk2/x64}
mirror=${ARCH_MIRROR_URL:-https://geo.mirror.pkgbuild.com}
mirror=${mirror%/}
tarball=archlinux-bootstrap-x86_64.tar.zst
# CachyOS's repository setup script, cachyos-repo.sh in https://mirror.cachyos.org/cachyos-repo.tar.xz, trusts the
# key F3B607488DB35A47 from keyserver.ubuntu.com and installs cachyos-keyring and cachyos-mirrorlist from
# https://mirror.cachyos.org/repo/x86_64/cachyos. This is that key's whole fingerprint, as cachyos-keyring's
# cachyos-trusted lists it. The key comes over HTTPS from the same keyserver, rather than through gpg's dirmngr in
# the chroot.
cachyos_key=882DCFE48E2051D48E2562ABF3B607488DB35A47
cachyos_key_url="https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x$cachyos_key"
# cachyos-mirrorlist 27-1 lists cdn77.cachyos.org first and has the script's mirror.cachyos.org commented out, "disabled
# due Netcup issues", so pacman gets both until it has that list.
cachyos_setup_mirrors=(https://cdn77.cachyos.org/repo https://mirror.cachyos.org/repo)
# src/modules/mount/mount.conf: the subvolumes with their mount points, the options of btrfs on a disk that is no NVMe,
# and those of the ESP.
subvolumes=(@:/ @home:/home @root:/root @srv:/srv @cache:/var/cache @tmp:/var/tmp @log:/var/log)
btrfs_options=defaults,noatime,compress=zstd
esp_options=defaults,umask=0077
# src/modules/initcpiocfg, main.py and initcpiocfg.conf: the systemd hooks less kms, with no fsck on btrfs and no
# plymouth, which the image lacks.
hooks='HOOKS=(base systemd autodetect microcode modconf block keyboard sd-vconsole filesystems)'

if [ -f "$image/manifest" ]; then
  info "$given_out/cachyos-$hash is already built"
  exit 0
fi

for tool in truncate sfdisk losetup mknod blkid mount umount mountpoint chroot timeout flock unshare mkfs.vfat \
  mkfs.btrfs btrfs curl sha256sum zstd tar cmp ssh-keygen qemu-system-x86_64 qemu-img; do
  command -v "$tool" >/dev/null || error "$tool is required"
done
[ -w /dev/kvm ] || error "/dev/kvm is not writable"
for firmware in OVMF_CODE.4m.fd OVMF_VARS.4m.fd; do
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

# @ first, as the other subvolumes are mounted inside it.
mount_image() {
  local entry point
  for entry in "${subvolumes[@]}"; do
    point=$mnt${entry#*:}
    point=${point%/}
    mkdir -p "$point"
    mount -t btrfs -o "$btrfs_options,subvol=/${entry%%:*}" "${loop}p2" "$point"
  done
  mkdir -p "$mnt/boot"
  mount -t vfat -o "$esp_options" "${loop}p1" "$mnt/boot"
}

# mount_system <root>: /dev, /proc and /sys for the commands in a chroot at <root>, none of which can change the
# host. systemd's pacman hook runs systemd-tmpfiles --create even in a chroot, and its tmpfiles.d sets the modes and
# groups of device nodes such as /dev/kvm, so /dev is a tmpfs with device nodes of its own. A `w` line in any
# package's tmpfiles.d would write to /sys or /proc/sys, so both are read-only. The host's EFI variables would be
# reachable through /sys, as the older sysfs vars directory or through an efivarfs mounted there: all of
# /sys/firmware/efi is covered, so that no hook, however it is configured, can change the host's boot entries.
# limine-mkinitcpio-hook's pacman hook runs limine-install, which tries to add a firmware entry.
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

# The bootstrap's pacman works on the image, which the bootstrap sees at /mnt, as pacstrap does. snap-pac's hooks
# would take snapshots of the image while it is built.
bootstrap_pacman() {
  SNAP_PAC_SKIP=y chroot "$bootstrap" pacman --root /mnt --noconfirm "$@"
}

# download <file> <url>
download() {
  curl --fail --silent --show-error --location --output "$1" "$2" || error "downloading $2 failed"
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
flock -n "$lock" || error "another build or fetch of cachyos-$hash is running"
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
truncate -s 12G "$work/disk.raw"
# src/modules/partition/partition.conf: the ESP that Limine gets, 4096 MiB, then the root.
sfdisk --quiet "$work/disk.raw" <<'EOF'
label: gpt
size=4GiB, type=U
type=L
EOF
attach
mkfs.vfat -F 32 "${loop}p1"
mkfs.btrfs -q "${loop}p2"
mount -t btrfs "${loop}p2" "$mnt"
for entry in "${subvolumes[@]}"; do
  btrfs subvolume create "$mnt/${entry%%:*}"
done
# pacman leaves the modes of directories that exist, and /var/tmp is the subvolume @tmp.
chmod 1777 "$mnt/@tmp"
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

step "adding CachyOS's repository to the bootstrap"
download "$bootstrap/tmp/cachyos.asc" "$cachyos_key_url"
chroot "$bootstrap" pacman-key --add /tmp/cachyos.asc || error "pacman-key could not import the key from $cachyos_key_url"
# Signing by the whole fingerprint fails for any other key the keyserver might have sent.
chroot "$bootstrap" pacman-key --lsign-key "$cachyos_key" ||
  error "the key from $cachyos_key_url is not $cachyos_key, the one cachyos-repo.sh trusts"
# The CachyOS repositories go above Arch's, so their packages win, as on CachyOS.
# shellcheck disable=SC2016 # pacman expands them
printf 'Server = %s/$arch/$repo\n' "${cachyos_setup_mirrors[@]}" >"$bootstrap/etc/pacman.d/cachyos-setup-mirrorlist"
awk '$0 == "[core]" { print "[cachyos]"; print "Include = /etc/pacman.d/cachyos-setup-mirrorlist"; print "" } { print }' \
  "$bootstrap/etc/pacman.conf" >"$work/pacman.conf"
mv "$work/pacman.conf" "$bootstrap/etc/pacman.conf"
grep -qx '\[cachyos\]' "$bootstrap/etc/pacman.conf" || error "the bootstrap's pacman.conf has no [core] to put [cachyos] above"
# The bootstrap's keyring is as old as its tarball, up to a month. pacman fetches the keys it lacks, pacman-key
# --verify does not.
chroot "$bootstrap" pacman -Sy --needed --noconfirm archlinux-keyring cachyos-keyring cachyos-mirrorlist ||
  error "installing the keyrings and cachyos-mirrorlist in the bootstrap failed"
[ -f "$bootstrap/etc/pacman.d/cachyos-mirrorlist" ] ||
  error "cachyos-mirrorlist did not install /etc/pacman.d/cachyos-mirrorlist"
# From here on the build uses the mirror list the image gets.
sed -i 's|^Include = /etc/pacman.d/cachyos-setup-mirrorlist$|Include = /etc/pacman.d/cachyos-mirrorlist|' \
  "$bootstrap/etc/pacman.conf"
grep -qx 'Include = /etc/pacman.d/cachyos-mirrorlist' "$bootstrap/etc/pacman.conf" ||
  error "the bootstrap's pacman.conf does not include /etc/pacman.d/cachyos-mirrorlist"
mkdir -p "$mnt/var/lib/pacman" "$mnt/var/cache/pacman/pkg" "$mnt/var/log"

step "installing the base system"
# src/modules/pacstrap/main.py and pacstrap.conf: the installer's packages for Limine on btrfs that take part in
# booting, snapshots and pacman, with cachyos-hooks, which gives /etc/os-release CachyOS's PRETTY_NAME, the title
# of limen's entries. The kernels and limine-mkinitcpio-hook come later, in the installer's order.
bootstrap_pacman -Sy base cachyos-keyring cachyos-mirrorlist cachyos-hooks mkinitcpio limine btrfs-progs dosfstools \
  efibootmgr openssh snapper snap-pac btrfs-assistant limine-snapper-sync || error "installing the base system failed"
grep -qx 'PRETTY_NAME="CachyOS"' "$mnt/etc/os-release" ||
  error "cachyos-hooks did not give /etc/os-release CachyOS's PRETTY_NAME, which the scenarios expect"
install -m 644 "$recipe/fixtures/pacman.conf" "$mnt/etc/pacman.conf"

step "configuring the system"
# src/modules/fstab/main.py: subvol= in front of mount.conf's options, in its columns.
{
  for entry in "${subvolumes[@]}"; do
    printf '%-41s %-14s %-7s %-10s 0 0\n' "UUID=$root_uuid" "${entry#*:}" btrfs "subvol=/${entry%%:*},$btrfs_options"
  done
  printf '%-41s %-14s %-7s %-10s 0 2\n' "UUID=$esp_uuid" /boot vfat "$esp_options"
} >"$mnt/etc/fstab"
# mkinitcpio's sd-vconsole hook reads it.
echo KEYMAP=us >"$mnt/etc/vconsole.conf"
ln -sf /usr/share/zoneinfo/UTC "$mnt/etc/localtime"
echo limen-vm >"$mnt/etc/hostname"
# Without a machine ID, systemd takes a boot for the first one, where systemd-firstboot waits for answers on the
# console. The installer's limine.conf names it too.
chroot "$mnt" systemd-machine-id-setup
machine_id=$(cat "$mnt/etc/machine-id")
sed -i "s/^HOOKS=.*/$hooks/" "$mnt/etc/mkinitcpio.conf"
grep -qxF "$hooks" "$mnt/etc/mkinitcpio.conf" || error "/etc/mkinitcpio.conf does not set $hooks"
# autodetect in the chroot sees the build host's hardware, so the VM's drivers are named. The first boot removes
# this and rebuilds the initramfs with what autodetect finds in the VM.
mkdir -p "$mnt/etc/mkinitcpio.conf.d"
echo 'MODULES=(virtio_blk virtio_pci btrfs)' >"$mnt/etc/mkinitcpio.conf.d/10-limen-vm.conf"

step "installing the kernels"
# The installer's own mkinitcpio hook during its pacstrap (src/scripts/mkinitcpio-install-calamares) writes the
# presets and /boot/vmlinuz-<pkgbase>, and its initcpio module then builds /boot/initramfs-<pkgbase>.img, which
# Arch's hook does here. Their packages stay in pacman's cache, for reinstalls without the network.
bootstrap_pacman -S linux-cachyos linux-cachyos-lts || error "installing linux-cachyos and linux-cachyos-lts failed"
for file in vmlinuz-linux-cachyos initramfs-linux-cachyos.img vmlinuz-linux-cachyos-lts initramfs-linux-cachyos-lts.img; do
  [ -f "$mnt/boot/$file" ] || error "mkinitcpio's hook wrote no /boot/$file"
done
modules=$(grep -lx linux-cachyos "$mnt"/usr/lib/modules/*/pkgbase) ||
  error "no /usr/lib/modules/*/pkgbase in the image names linux-cachyos"
modules=${modules%/pkgbase}
kernel=${modules##*/}

step "setting up Limine and snapper as the installer does"
# src/modules/bootloader/main.py, update_limine_config: limine-entry-tool's settings, with the parameters of
# get_kernel_params for a btrfs root without encryption, plymouth or swap, and the VM's console.
mkdir -p "$mnt/etc/default"
cat >"$mnt/etc/default/limine" <<EOF
ESP_PATH="/boot"
KERNEL_CMDLINE[default]+="quiet nowatchdog rw rootflags=subvol=/@ root=UUID=$root_uuid console=ttyS0,115200"
BOOT_ORDER="*, *lts, *fallback, Snapshots"
EOF
# The same function's first limine.conf, without the theme, whose wallpaper is on the ISO. serial: yes is the
# harness's, so that a failed scenario's console log shows Limine's screen.
cat >"$mnt/boot/limine.conf" <<EOF
timeout: 5
default_entry: 2
remember_last_entry: yes
serial: yes

comment: machine-id=$machine_id
/+CachyOS
EOF
# src/scripts/bootloader-post-setup, in its order. The installer's pacstrap installs limine-entry-tool, which the
# script then swaps for limine-mkinitcpio-hook, a package that ships it and conflicts with it, so the image gets the
# hook package alone. Its pacman hook runs limine-install, whose firmware entry fails in the chroot.
sed -i 's/TARGET_OS_NAME=".*"/TARGET_OS_NAME="CachyOS"/' "$mnt/etc/limine-snapper-sync.conf"
bootstrap_pacman -S cachyos-snapper-support || error "installing cachyos-snapper-support failed"
[ -f "$mnt/etc/snapper/configs/root" ] || error "cachyos-snapper-support's install script created no snapper config root"
chroot "$mnt" systemctl enable limine-snapper-sync.service
bootstrap_pacman -S limine-mkinitcpio-hook || error "installing limine-mkinitcpio-hook failed"
cat >"$mnt/etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf" <<'EOF'
# This hook is necessary for the proper loading of Limine snapshots.
# Please do not touch unless you know what you are doing.
HOOKS+=(sd-btrfs-overlayfs)
EOF
# The first boot runs it again, with the VM's devices and EFI variables, which the chroot lacks.
chroot "$mnt" limine-update || warning "limine-update failed in the chroot, the first boot runs it again"

step "taking the installation snapshot"
# src/scripts/btrfs-installation-snapshot. limine-snapper-sync's snapper plugin starts its sync with systemd-run,
# which fails without systemd, and snapper may then fail although it took the snapshot.
chroot "$mnt" snapper --no-dbus -c root create --print-number --description "Fresh CachyOS Installation" \
  --userdata "important=yes" || warning "snapper failed, probably in limine-snapper-sync's plugin, checking the snapshot"
snapshots=$(chroot "$mnt" snapper --no-dbus -c root --csvout list --columns number,description) ||
  error "snapper could not list the snapshots of the config root"
installation_snapshot=$(awk -F , '$2 == "Fresh CachyOS Installation" { print $1 }' <<<"$snapshots")
[[ $installation_snapshot =~ ^[0-9]+$ ]] || error "snapper took no single installation snapshot: $snapshots"
mkdir -p "$mnt/etc/cachyos"
echo "$installation_snapshot" >"$mnt/etc/cachyos/installation-snapshot"

step "keeping the packages for reinstalls"
# pacman --root keeps its downloads in the bootstrap's cache.
for name in linux-cachyos linux-cachyos-lts limine; do
  package=$name-$(installed_version "$name")-x86_64.pkg.tar.zst
  # pacman downloads a cached package again when its signature is not cached next to it.
  for file in "$package" "$package.sig"; do
    if [ ! -f "$mnt/var/cache/pacman/pkg/$file" ]; then
      [ -f "$bootstrap/var/cache/pacman/pkg/$file" ] || error "pacman's cache has no $file"
      cp "$bootstrap/var/cache/pacman/pkg/$file" "$mnt/var/cache/pacman/pkg/"
    fi
  done
done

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
cp "$mnt/boot/vmlinuz-linux-cachyos" "$work/vmlinuz"
cp "$mnt/boot/initramfs-linux-cachyos.img" "$work/initramfs.img"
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
  -machine q35 -accel kvm -cpu host -smp 2 -m 2048 \
  -drive "if=pflash,format=raw,readonly=on,file=$ovmf/OVMF_CODE.4m.fd" \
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
if grep -q 'limen-firstboot: limine-install failed' "$work/firstboot.log"; then
  warning "limine-install failed at the first boot and efibootmgr added the firmware entry, see firstboot.log in the image"
fi

step "checking the first boot's Limine setup"
attach
mount_image
rm "$mnt/etc/systemd/system/multi-user.target.wants/limen-firstboot.service" \
  "$mnt/etc/systemd/system/limen-firstboot.service" "$mnt/usr/local/bin/limen-firstboot"
for path in EFI/limine/limine_x64.efi EFI/BOOT/BOOTX64.EFI; do
  cmp -s "$mnt/usr/share/limine/BOOTX64.EFI" "$mnt/boot/$path" || error "/boot/$path is not the image's Limine"
done
grep -q linux-cachyos "$mnt/boot/limine.conf" || error "limine-entry-tool wrote no entry for linux-cachyos"
# The scenarios start from this file, which limine-entry-tool wrote and which no earlier test has shown.
info "/boot/limine.conf after the first boot:"
sed 's/^/    /' "$mnt/boot/limine.conf" >&2
linux_cachyos=$(installed_version linux-cachyos)
linux_cachyos_lts=$(installed_version linux-cachyos-lts)
limine=$(installed_version limine)
# limine-mkinitcpio-hook ships limine-entry-tool, so its version stands for both.
limine_mkinitcpio_hook=$(installed_version limine-mkinitcpio-hook)
limine_snapper_sync=$(installed_version limine-snapper-sync)
mkinitcpio=$(installed_version mkinitcpio)
snapper=$(installed_version snapper)
snap_pac=$(installed_version snap-pac)
detach

step "compressing the disk"
qemu-img convert -c -O qcow2 "$work/disk.raw" "$work/disk.qcow2"
rm "$work/disk.raw"
rmdir "$mnt"
# firstboot.log stays: it is the only record of what limine-install and limine-update did on a booted system.
rm "$work/vmlinuz" "$work/initramfs.img"
rm -f "$work/qemu.pid"
edk2=$(xbps-query -p pkgver edk2-ovmf 2>/dev/null) || true
cat >"$work/manifest" <<EOF
image=cachyos
recipe=$hash
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
installer=$installer
kernel=$kernel
linux_cachyos=$linux_cachyos
linux_cachyos_lts=$linux_cachyos_lts
limine=$limine
limine_mkinitcpio_hook=$limine_mkinitcpio_hook
limine_snapper_sync=$limine_snapper_sync
mkinitcpio=$mkinitcpio
snapper=$snapper
snap_pac=$snap_pac
installation_snapshot=$installation_snapshot
edk2=${edk2:-unknown}
EOF
rm -rf --one-file-system "$image"
mv -T "$work" "$image"
if [ -n "$owner" ]; then
  step "handing $image to $owner"
  chown -R "$owner_uid:$owner_gid" "$image"
fi
vm_prune_images cachyos "$hash"
success "built $image"
