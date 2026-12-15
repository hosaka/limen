# btrfs and snapper

This page suggests a btrfs layout and a snapper setup that suit limen, for people who want snapshot entries and rollback. Setup of each distribution is in the [README](../README.md#setup).

limen works without any of this. Kernel entries need no snapshots, and snapshot entries only need what [Snapshots](snapshots.md#what-an-entry-needs) lists. The layout below avoids the extra steps that [rolling back](rollback.md) otherwise needs.

## A layout that suits limen

- `@` is the root, mounted at `/` and named on the boot line by `rootflags=subvol=/@`.
- `@snapshots` is a top-level sibling of `@`, mounted at `/.snapshots`.
- `@home` and `@varlog` are top-level siblings too, so root snapshots and rollbacks never touch user data or logs.
- Each container runtime in use gets a top-level sibling of their own: `/var/lib/docker`, `/var/lib/incus` and `/var/lib/containers` for rootful podman. Rootless podman already lives in `@home`.

Three rules go with it:

- Never nest subvolumes in `@`. A rollback leaves every subvolume nested in the root behind in `@.old`.
- Leave the default subvolume at 5, so do not run `btrfs subvolume set-default @`. `--finish` refuses to delete the old root while it is the default subvolume.
- Keep the package database inside `@`, so it rolls back together with the files it describes.

If a system already has snapper's nested `/.snapshots` or systemd's nested `/var/lib/machines` and `/var/lib/portables`, see [Moving a nested /.snapshots](rollback.md#moving-a-nested-snapshots) and [Replacing systemd's nested subvolumes](rollback.md#replacing-systemds-nested-subvolumes).

## Containers and rollback

Docker's btrfs driver and an Incus btrfs pool make a subvolume per layer or instance. Inside `@`, those subvolumes stay in `@.old` after a rollback. `limen rollback` warns once per subvolume, and `--finish` refuses to delete `@.old` until they are moved. A top-level sibling for the runtime avoids this.

With Docker's overlay2 driver inside `@`, container volumes roll back with the root. Data written after the snapshot is gone, and it goes for good when `--finish` deletes the old root.

A runtime kept outside `@` does not roll back its data, but its binaries do. After a rollback across an upgrade, expect to upgrade the runtime again. Incus, for one, refuses a database that is newer than its binary.

## snapper rollback

`snapper rollback` makes a snapshot the system by running `set-default`, while the boot line names `@`. It does not work with this layout. Use `limen rollback`.

## An example snapper setup

limen works with any snapper setup, but the setup decides which snapshots limen sees. This example suits the layout above.

- **Only the `root` config.** With `/home` and `/var/log` in subvolumes of their own, root snapshots never touch user data or logs.
- **Pre and post snapshots around updates.** On Void, xbps has no transaction hooks, so snapper wraps the update command:

  ```sh
  sudo snapper -c root create --command 'xbps-install -Su' --cleanup-algorithm number --description 'xbps-install -Su'
  ```

  On Arch and CachyOS, `snap-pac` does this for every pacman transaction.

  The `pre` snapshot is the one to boot when an update breaks the system. Its entry keeps the kernel from before the update in limen's store, even after the update removes it from `/boot`. A `post` snapshot is the system right after the update and adds little as a boot entry, so `/etc/limen.conf` sets:

  ```ini
  skip_types = post
  ```

  `EMPTY_PRE_POST_CLEANUP=yes` removes the pairs from updates that changed nothing.
- **A daily timeline:**

  ```sh
  sudo snapper -c root set-config TIMELINE_CREATE=yes TIMELINE_LIMIT_HOURLY=0 TIMELINE_LIMIT_DAILY=7 NUMBER_LIMIT=10
  ```

  On Void, `/etc/cron.hourly/snapper` creates a snapshot every hour and runs the cleanups, so a cron daemon must be running. On Arch and CachyOS, enable `snapper-timeline.timer` and `snapper-cleanup.timer` for the same. The cleanup deletes the previous hour's snapshot unless it is the first of its day. limen sees one capture and one eliminate per hour. That is two `limine.conf` writes per hour while the kernel store stays unchanged, which is cheap and quiet.
- **Manual snapshots** before risky changes. With no cleanup algorithm they stay until deleted by hand:

  ```sh
  sudo snapper -c root create -d 'before ...'
  ```

With `max_entries = 10`, the menu then shows the 10 newest of about 8 timeline snapshots and up to 5 pre-update snapshots. Under snapper's defaults the first timeline snapshot of each month and year also stays, so the timeline count grows past 8 over time.
