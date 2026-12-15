# Rolling back

This page covers `limen rollback`, which makes a snapshot the system again, and what the system needs for it. Setup of each distribution is in the [README](../README.md#setup).

When the system is broken but a snapshot entry from before the breakage boots and works, `limen rollback` makes that snapshot the system again. In one run it replaces the root subvolume with a writable copy of snapshot N, keeps the old root next to it as `<root>.old` (`@.old` for a root of `@`) and restores N's kernel and initramfs to the ESP root, so that the normal entry boots a kernel the new root has modules for. It works from a normal boot and from a snapshot boot of any snapshot.

## What it needs

- `${CMDLINE}` naming the root subvolume by its own path in `rootflags=subvol=`, for example `rootflags=subvol=/@`, not through a symlink. The copy of the snapshot is a new subvolume with a new id, and the snapshot's initramfs may have the old root's id built in, which only a path on the command line overrides. `rollback` refuses without it, and `sync` warns about it. Through a symlink, limen takes every boot for the time between a rollback and its reboot, in which `sync` refuses. limen could only see the symlink by mounting the top level of the file system on every run.
- The snapshots in a subvolume of their own outside the root, such as `@snapshots` mounted at `/.snapshots` next to `@`, as in the example under [Snapshots](snapshots.md#how-entries-are-made). With snapper's default layout, `/.snapshots` is nested in the root subvolume, and the swap would move every snapshot into `@.old` with the old root. See below to move it.
- On a system with systemd, plain directories at `/var/lib/machines` and `/var/lib/portables`. See below to replace them.
- Active snapshot support, the same as for [snapshot entries](snapshots.md#what-an-entry-needs).

## Moving a nested /.snapshots

To move a nested `/.snapshots` into a top-level `@snapshots` once, run this while no package manager or snapper is running. It mounts the btrfs top level, moves the directory, and derives the new `/etc/fstab` line from the one for `/`, with `subvol=/@snapshots` and without the `subvolid=` of `@`. It assumes the root subvolume is `@`, and stops at the first command that fails:

```sh
sudo mount -o subvolid=5 "UUID=$(findmnt -no UUID /)" /mnt &&
  sudo mv /mnt/@/.snapshots /mnt/@snapshots &&
  sudo mkdir /.snapshots &&
  awk '$2 == "/" { n = split($4, o, ","); opts = ""; for (i = 1; i <= n; i++) if (o[i] !~ /^subvol(id)?=/) opts = opts o[i] ","; print $1, "/.snapshots", $3, opts "subvol=/@snapshots 0 0" }' /etc/fstab | sudo tee -a /etc/fstab &&
  sudo systemctl daemon-reload &&
  sudo mount /.snapshots &&
  sudo umount /mnt
```

If `mount /.snapshots` fails, remove the line just added at the end of `/etc/fstab` before you reboot, or the next boot stops in emergency mode.

## Replacing systemd's nested subvolumes

At its first boot systemd makes `/var/lib/machines` and `/var/lib/portables` as subvolumes nested in the root. A snapshot does not contain them, so a rollback leaves them in `@.old`, and `--finish` refuses to delete `@.old` until they are moved. Unless you keep `systemd-nspawn` containers or portable services in them, both are empty. Replace them once, and systemd leaves the directories alone:

```sh
sudo btrfs subvolume delete /var/lib/machines /var/lib/portables
sudo mkdir -m 0700 /var/lib/machines /var/lib/portables
```

## Rolling back

From a normal boot, name the snapshot:

```sh
sudo limen rollback 12
```

In the boot of snapshot 12's entry, leave the number out and limen rolls back to the snapshot it booted:

```sh
sudo limen rollback
```

Before it changes anything, limen shows the plan and asks `[y/N]`. Answer `n` and nothing is changed. Scripts have no terminal to answer on, so they pass `--yes`. To see the new limine.conf as well, without being asked, add `--dry-run`:

```sh
sudo limen rollback --dry-run 12
```

Then reboot into the entry limen names.

## Finishing or undoing

Once you have checked the rolled-back system, run

```sh
sudo limen rollback --finish
```

which deletes the old root and the kernel files the rolled-back root has no modules for. Without `--finish`, the old root and those kernel files stay.

If the rolled-back system does not work, `sudo limen rollback --undo` puts the old root back and renders the kernel entries for it. It runs in the rolled-back system, in a snapshot boot, or before the reboot. After an undo in the rolled-back system or a snapshot boot, reboot into the entry limen names. An undo before the reboot needs none, as the old root is still the running system. Then run `sudo limen rollback --finish`, which now deletes the copy of the snapshot, together with whatever was changed in the rolled-back system since the rollback.

## Things to know

- Until the reboot, `sync` and the kernel hook refuse, because the running system is still the old root. Kernel updates wait for the reboot.
- Changes made between the rollback and the reboot stay in `@.old`.
- Subvolumes nested in the root, such as container storage, are not part of a snapshot. They stay in `@.old`, and `rollback` warns about each one. `--finish` refuses until they are moved or deleted.
- `--finish` also refuses while the old root is the btrfs default subvolume. The message names the `btrfs subvolume set-default` command that fixes it.
- With `remember_last_entry` or `default_entry` in limine.conf, Limine may boot snapshot N's entry again after the reboot, which looks like a failed rollback. Pick the entry limen named on that reboot.
- The rollback needs room on the ESP only for N's two kernel files, the reserve does not apply to it. So a later `sync` may drop the oldest snapshot entries to get back above the reserve.
- limen lives in the root subvolume, so after the reboot the limen that runs is the one snapshot N had. When N is older than `rollback`, update limen before `--finish`.
- If the power fails during a rollback, see [Troubleshooting](troubleshooting.md#the-power-failed-during-a-rollback).

## Rolling back by hand

A rollback done by hand is finished in snapshot N's entry with `limen restore-kernels <N>`, which does the kernel side of `rollback`.
