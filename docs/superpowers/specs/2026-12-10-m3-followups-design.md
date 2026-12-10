# M3 follow-ups: design

The reviews of M3 left four things outside that plan. The user asked for them on one follow-up branch.

## 1. A file renamed into place on FAT survives a power cut

**Why.** Every file limen writes on the ESP goes through a temporary file, a sync, a rename and a sync of the
directory: limine.conf, limine.conf.old, `BOOTX64.EFI`, records, store files, and since M3 the kernel files
restore-kernels copies. The kernel's vfat code (v6.18, `fs/fat/namei_vfat.c`) does not finish the rename on disk:

- for a new name, `vfat_rename` creates the entry with `vfat_add_entry(new_dir, …, 0, &ts, &sinfo)`, so start
  cluster 0 and size 0, and the moved inode's real start cluster and size reach that entry only through
  `vfat_sync_ipos`, which without `dirsync` is `mark_inode_dirty(inode)`;
- for an existing name, the old entry is reused (`new_i_pos = MSDOS_I(new_inode)->i_pos`) and keeps the old file's
  start cluster and size until the same writeback, while the old file's clusters are freed when its inode is evicted.

A directory fsync writes the directory's entry blocks, not the moved file's inode. So after limen's sequence a power
cut before writeback (about 30 seconds) leaves the published file empty, or pointing at the freed clusters of the
file it replaced. For `BOOTX64.EFI` that is an unbootable machine.

**Fix.** After the rename, sync the published file once more, through a handle on the same inode (the one still
open from writing it). Its write-inode puts the start cluster and size into the entry at its new place. Both write
paths get it: `esp.writeAndRename` (and so `writeAtomic`) and `store.copyVerifiedTo`. The sync before the rename
stays: the data must be on the device before a name points at it.

**Proof.** A VM scenario that cuts the power (`echo b > /proc/sysrq-trigger`, an immediate reboot without
writeback) right after limen rewrote limine.conf, and checks after the reboot that limine.conf and limine.conf.old
hold what limen wrote. It must fail on the code before the fix and pass after it.

## 2. Warnings about snapshot metadata come in snapshot order

**Why.** `readSnapshots` warns while it walks `.snapshots` in directory order, so the warnings' order depends on
the file system. The unit test that pins two warnings fails when the tree sits on tmpfs.

**Fix.** Read the snapshot directories in ascending number order. The warnings follow that order everywhere, and the
test holds on any file system.

## 3. A stale `subvolid=` in fstab after a rollback

**Why.** Installers like genfstab write `subvol=/@,subvolid=256` for `/`. The rollback gives `@` a new id. Whether
the boot's remount of `/` (or a later `mount -a`) then fails is not settled: the btrfs docs only say that mismatched
`subvol=` and `subvolid=` fail a mount.

**Fix.** Settle it in the VM first: an fstab whose `/` line has the real `subvolid=`, a manual swap of `@` as in the
rollback, a reboot, then check that `/` is read-write and `mount -a` succeeds. If it breaks, the README's rollback
section (and SPEC 17.5) says to drop `subvolid=` from the `/` line of `/etc/fstab` before the rollback. If it does
not break, nothing changes and the finding is recorded.

**Result.** It does not break. btrfs 6.18 ignores `subvol=` and `subvolid=` on a remount, the initramfs mounts `/`
from `rootflags=`, and `mount -a` skips `/`, so a stale `subvolid=` in fstab breaks nothing on that boot path. A
fresh mount with the stale pair does fail.

## 4. The rollback section's warning comes before the commands

**Why.** The paragraph "`@.broken` must not exist yet, stop at the first failing command" sits after the command
block, so a person following along reads it only after `mv` has run.

**Fix.** Move it above the block. The block stays as it is.

## Left out

Two parked items stay parked: a sync of the file or a directory that fails right after a landed rename is reported
as "nothing was changed", and the skipped warning during restore-kernels says "no modules for X", which reads wrong only under
`--root`.
