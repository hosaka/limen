# Troubleshooting

This page covers what to do when something goes wrong, and where limen leaves its traces. Setup is in the [README](../README.md#setup).

## Undoing a limine.conf change

Whenever limine.conf changes, limen first writes the previous version next to it as `limine.conf.old`. To undo a change, copy it back, for example `sudo cp /boot/EFI/limine/limine.conf.old /boot/EFI/limine/limine.conf` (use the directory your limine.conf lives in).

## Where the log is

Every mutating run is appended to `/var/log/limen.log`. With `log = syslog` in `/etc/limen.conf` the line goes to the system logger through `/dev/log` instead, and to the file when nothing receives it there.

## The snapper plugin failed

When the plugin fails, for example because the ESP has no room for a snapshot's kernel and initramfs above the reserve, snapper prints `Server-side plugin '/usr/lib/snapper/plugins/50-limen' failed.` and exits 1, but it still creates or deletes the snapshot.

snapper does not show the plugin's output. The reason is in limen's log (`/var/log/limen.log`, or the system log with `log = syslog`), or in `/var/log/snapper.log` when limen could not start at all, for example because `/etc/limen.conf` is invalid. After fixing the cause, `sudo limen capture <N>` adds a missing entry, and `sudo limen sync` drops the entry of a snapshot that is gone.

## Kernels were changed while booted into a snapshot

limen's message that the ESP was not changed covers only limen's own writes. The kernel package still writes its files to the ESP, and the initramfs generator rebuilds the initramfs there from the snapshot. If it happened, boot the normal entry, then reinstall or reconfigure the kernel package.

## The power failed during a rollback

When the power fails between the swap and the new limine.conf, the normal entry may boot a kernel the new root has no modules for. Boot snapshot N's entry and run `sudo limen restore-kernels --force N`, which finishes the rollback.

## The kernel hook cannot read the snapshots

When `limen kernel-hook` cannot read the snapshot data, it still keeps the kernel entries current, with a warning, and leaves the snapshot entries as they are.

## A removed kernel on Void keeps its entry

On Void, kernel packages are preserved, so `xbps-remove` leaves a kernel's files in place and limen keeps its entry, without the deleted initramfs, until `vkpurge rm <version>` removes them.
