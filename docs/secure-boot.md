# Secure Boot

This page covers keeping limen's entries bootable with Secure Boot on, with [sbctl](https://github.com/Foxboron/sbctl). Setup of each distribution is in the [README](../README.md#setup).

With Secure Boot on, the firmware starts Limine only when its binary is signed with a key the firmware trusts. A hash of limine.conf enrolled in that binary then makes Limine check limine.conf against it, and every file it loads against the hash in its path. limen keeps such a setup booting when you set `secure_boot = yes` in `/etc/limen.conf`. At every change to limine.conf it enrolls the new hash in the binaries you enrolled and signs them again with [sbctl](https://github.com/Foxboron/sbctl), also when it updates them from the limine package. The kernel entries boot copies of the kernels and initramfs images in limen's store, with their hashes, as snapshot entries do. A binary you left plain stays plain. The switch is off by default, and limen then never runs sbctl.

To set it up, do steps 1 to 3 in one boot. Some firmware turns Secure Boot on as soon as step 1 enrolls your keys, and would then refuse a Limine that is not signed yet.

1. Make your own Secure Boot keys and enroll them in the firmware with sbctl, as [sbctl's README](https://github.com/Foxboron/sbctl) describes. Keep Microsoft's certificates (`sbctl enroll-keys -m`), which firmware such as a graphics card's option ROM may need. Windows with BitLocker may ask for its recovery key once the firmware's keys change, so have it at hand.
2. For each Limine binary that should boot with Secure Boot, put a fresh copy of the packaged binary in its place, enroll the hash of limine.conf in it, then sign it. Enrolling changes bytes that a signature covers, so it needs a binary that is not signed yet and comes before signing. The copy goes through a new file and a rename, so that a power cut never leaves half a boot loader. For Limine at `EFI/limine/BOOTX64.EFI` with limine.conf next to it:

   ```sh
   sudo cp /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/BOOTX64.EFI.new
   sudo mv /boot/EFI/limine/BOOTX64.EFI.new /boot/EFI/limine/BOOTX64.EFI
   sudo limine enroll-config /boot/EFI/limine/BOOTX64.EFI "$(sudo b2sum /boot/EFI/limine/limine.conf | cut -d ' ' -f 1)"
   sudo sbctl sign -s /boot/EFI/limine/BOOTX64.EFI
   ```

   With CachyOS's layout, copy the same `/usr/share/limine/BOOTX64.EFI` to `/boot/EFI/limine/limine_x64.efi`, and enroll the hash of `/boot/limine.conf` in it.
3. Set `secure_boot = yes` in `/etc/limen.conf` and run `sudo limen sync`. It moves the kernel entries to the store copies, enrolls the new limine.conf and signs the binaries again.
4. Reboot with Secure Boot turned on in the firmware.

From then on, every limen command, kernel hook and snapshot that changes limine.conf enrolls and signs the binaries again. Things to know:

- An initramfs rebuilt by a package without a kernel update, such as a graphics driver's, is booted from the next `limen sync` on, which a snapshot or a kernel update also runs. Until then the kernel's entry boots the initramfs from before the rebuild. With snap-pac and [snapshot entries](snapshots.md), the snapshot after each pacman transaction picks the rebuild up.
- After editing limine.conf by hand, run `sudo limen sync`, which enrolls the edited file. Without it, Limine stops at the next boot on the checksum of limine.conf.
- Under Secure Boot, Limine refuses to load a file whose path in limine.conf has no hash, except what entries with the `efi` protocol load, which the firmware checks. The entries `limen scan` prints need none, and `limen verify` warns about the paths outside limen's blocks that lack one.
- The kernel copies take as much room on the ESP as the kernels themselves, and they come before snapshot entries when limen keeps the [reserve](snapshots.md#which-snapshots-keep-an-entry).
- sbctl keeps its keys in `/var/lib/sbctl`, which rolls back with the root. After a rollback to a snapshot from before the setup, limen refuses every change that needs signing, so keep a copy of the keys outside the root.
