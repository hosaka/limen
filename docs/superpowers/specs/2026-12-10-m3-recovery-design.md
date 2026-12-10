# Recovery (M3): design

## Intent

A bad update went through: a kernel, a driver or a config change. The user boots a snapshot entry, sees that the
snapshot works, and wants it to become the system again. The rollback procedure in appendix 17.5 of the spec does
the root by hand: it moves `@` aside and makes a writable copy of the snapshot the new `@`. The boot side is limen's
part. The restored root has the snapshot's kernel modules, while the ESP root has the newer kernels and the kernel
entries point at them. Without a fix there, the default entry boots a kernel that the restored root has no modules
for, or a kernel that has since been removed.

M3 delivers three things (spec section 14):
- `limen restore-kernels N` (spec 8.9);
- the `rootflags` warning (spec 7);
- the rollback procedure in the README, tested end to end in the Void test VM with a scratch snapshot.

It is for the user on their own machine, and for README readers who weigh limen against the other limine-* tools.

## Goals

- `restore-kernels N` copies snapshot N's stored vmlinuz and initramfs back to the ESP root and renders the kernels
  block against N's modules. It runs in a snapshot boot, where it is normally used, and also in a normal boot and
  with `--root`.
- `restore-kernels` refuses when `${CMDLINE}` does not name the root subvolume by path, because the rollback would
  then not boot the restored root.
- `sync`, `kernel-hook` and `init` warn when `${CMDLINE}` does not name the root subvolume by path while `/` is
  btrfs.
- The README gets a rollback section that works on any distribution, with Void's commands as the example.
- A VM scenario runs the whole procedure: snapshot, kernel change, snapshot boot, swap, `restore-kernels`, reboot.
- The new pure planning code has a fuzz test. Spec M2.5 says: "From M3 on, new pure code comes with its fuzz test."

## Non-goals

- Automating the subvolume swap. That is `limen rollback N` in spec section 15, and limen never runs btrfs
  (invariant 12.1.7).
- Other restore methods: rsync, snapper rollback.
- Restoring the EFI binary. In a snapshot boot, `/usr/share/limine` holds the snapshot's older limine.
- Touching the snapshots block, the store, the records or leftover temporary files. `restore-kernels` copies the
  snapshots block through unchanged.

## Anti-goals

- A restore after which limine.conf names a missing file, or a half-copied kernel lies under its final name.
- A restore that overwrites a different kernel file without `--force`.
- A rollback whose next boot mounts the old root, or fails to mount it, because of a stale subvolume id.
- The warning in the snapper plugin's runs. They are hourly, nobody sees their output, and it would fill the log.

## Approaches

1. **A planning function of its own, run by the shared runner (picked).** A new pure function plans the restore:
   the copies into the ESP root and the new limine.conf. It reuses kernel discovery, the kernels block rendering
   and the block replacement. The command runs through `commands.runLocked`, which gains an opt-in to run in a
   snapshot boot. Locking, the log line, `--dry-run`, the root check and `limine.conf.old` come from the runner.
2. **A restore mode inside `planSync`.** It reuses more, but sync also updates the EFI binary, plans the snapshots
   block and deletes from the store, and a restore must do none of these. That puts many switches into one
   function.
3. **A standalone command with its own open, lock and log code.** It duplicates the parts that sync already gets
   right, such as the order of the snapshot-boot refusal and the root check.

The user left the choice to me, and I took approach 1.

## Decisions

The user decided:
- **The name stays `restore-kernels`.** A bare `restore` promises the whole rollback. Upstream's
  `limine-snapper-restore` does the whole rollback, and the README's readers know it. A `restore` would also sit
  next to a later `rollback` that differs only in scope.
- **The reserve does not apply to `restore-kernels`.** The copies only have to fit in the free space. In a snapshot
  boot, `eliminate` is refused, so limen itself could not free space. Getting the system back matters more than
  room for the next kernel install. The first `sync` after the reboot drops the oldest snapshot entries until the
  reserve holds again (spec 8.5, step 6). Invariant 12.1.5 gets this exception.
- **`restore-kernels` refuses when the last `rootflags` of the macro's value has no `subvol=`.** A
  `rootflags=subvolid=…` counts as missing, because the id goes stale after the swap in the same way. The
  restored initramfs has the old root's subvolume id built in, and after the swap that id is `@.broken`.
- **`--force` keeps its meaning from spec 8.9.** A different file with the same name is overwritten only with
  `--force`. When the snapshot's kernel version is still on the ESP, its initramfs has often been rebuilt since,
  so the error message says to re-run with `--force`.

My calls:
- **`restore-kernels` takes exactly one snapshot number.** More than one is a usage error. A rollback is to one
  snapshot.
- **It runs in any boot.** In a snapshot boot of N, of another snapshot M, in a normal boot, and with `--root` (for
  example from a rescue system with the snapshots subvolume mounted under the root). It acts on N's files and not
  on the booted system. In a normal boot, the next kernel hook or `sync` renders the kernels block against the live
  root's modules again. The README documents only the snapshot-boot route of appendix 17.5.
- **The refusal checks the macro on any file system.** The command only makes sense on btrfs anyway, and it does
  not need the live mount table, so it works the same with `--root`.
- **What "names the root subvolume by path" means.** The last `rootflags` of the macro's value has a non-empty
  `subvol=` and no `subvolid=` at all. A `subvolid=` next to `subvol=` counts as a failure too, a form common in
  hand-written command lines because `/proc/mounts` shows it. After the swap that id is `@.broken`, and btrfs
  refuses a mount whose `subvol=` and `subvolid=` disagree, so the first boot would fail to mount `/`. An empty
  `subvol=` mounts the default subvolume. This one test in `cmdline.zig` is the condition of both the refusal and
  the warning. The message says which fix applies: add `subvol=`, or remove `subvolid=`.
- **The warning asks for `subvol=` by path.** Spec section 7 currently accepts `subvolid=` as well. A `subvolid=`
  goes stale after a rollback just as the baked one does, so the warning names it too. Section 7 is updated.
- **The warning shows in `sync`, `kernel-hook` and `init`, on stderr only.** It is not in the log line, not in
  `list`, and not in the snapper plugin. It needs the live mount table to tell whether `/` is btrfs, so with
  `--root` it is left out. It shows with `--dry-run` too.
- **The warning suggests the fix with the real path.** The root mount's subvolume path is in mountinfo (`/@` on the
  target system), so the message can say what to add, for example `add rootflags=subvol=/@`. The warning always
  has that path: `sync`, `kernel-hook` and `init` refuse in a snapshot boot before they would warn, and with
  `--root` the warning is left out.
- **The refusal in `restore-kernels` names the real path only in a normal boot on btrfs.** In a snapshot boot, `/`
  is the overlay, and its lower layer is the read-only snapshot, which is the wrong path to suggest. With `--root`,
  mountinfo is not read. In both cases the message uses a placeholder: `rootflags=subvol=<root subvolume>`. limen
  reads no fstab for this.
- **The README procedure starts with a dry run.** `sudo limen --dry-run restore-kernels N` comes before `@` is moved
  aside, so the refusal and the `--force` case show up while nothing has been touched yet. The refusal itself
  changes nothing either, so a user who meets it halfway can fix `${CMDLINE}` by hand and run the command again.
- **`init` warns on the value it writes**, whether that is `--cmdline` or the running command line, under the same
  condition. It does not add `rootflags` itself.
- **N's modules are read from `<root>/<snapshots_dir>/N/snapshot/usr/lib/modules`**, as capture reads them, with
  `modules.builtin` as the marker. When that directory is missing, the command fails and names the path. One case
  where this happens is the nested layout in a snapshot boot, where `/.snapshots` lies inside the overlay. The
  README says the procedure expects the snapshots in their own subvolume, as appendix 17.6 sets up.
- **The record must fit the snapshot.** When N has no modules for the record's kernel, the record belongs to an
  older snapshot whose number snapper reused (spec 8.5, step 2). The command fails and changes nothing.
- **The store files must be there and must match.** A missing store file fails the run before anything changes.
  The copy verifies the digest while copying, as the store copy does, so a damaged store file fails the copy and
  never reaches its final name.
- **A file counts as identical when its BLAKE2b-512 digest equals the record's.** The reader hashes the existing
  `vmlinuz-<ver>` and `initramfs-<ver>.img` in the ESP root, if they are present.
- **The space check counts the bytes to copy against the free space.** An overwrite with `--force` still needs room
  for the new file before the rename frees the old one.
- **The order of execution is copies, then limine.conf.** Nothing is deleted. Copies land atomically: written under
  a temporary name, synced, read back and hashed, then renamed and the directory synced, like the store copy. This
  keeps invariant 12.1.3.
- **The temporary file of a copy lives in `<esp>/limen/store/`**, and the final rename moves it into the ESP root.
  Both lie on the ESP's one file system, so the rename is atomic, and both directories are synced after it. A copy
  interrupted by a power cut leaves a temporary file in the store, which the store listing already treats as a
  leftover: the next run that renders the snapshots block deletes it (invariant 12.1.10). A temporary file in the
  ESP root would be about 100 MiB that nothing removes, at the moment the ESP is short of space. Invariants 9 and 10
  need no new wording.
- **Kernel discovery sees the ESP root as it will be after the copies.** The listing gets the two restored files
  added, and the versions with modules are N's. Kernels on the ESP that N has modules for stay as older entries.
  The others are skipped, and `-v` names them, as in sync.
- **A run that changes nothing reports that and exits 0.** That covers both files identical and the kernels block
  already matching N.

## restore-kernels

What it reads, under the lock:
- limine.conf: its text, and the macro's value from the `${<cmdline_macro>}=` line.
- `<esp>/limen/records/N`. When it is missing, the command fails: snapshot N has no stored kernel.
- The store listing, to see that both files of the record are there.
- N's kernel versions with modules (see "My calls").
- The ESP root listing, as sync reads it, and the digests of the record kernel's two files when they are present.
- The ESP's free space.

What the planning function checks and decides, in this order:
1. limine.conf parses, as for sync. Its problems fail the run in the same way.
2. The macro's value names the root subvolume by path. Otherwise the run is refused.
3. The record's kernel has modules in N.
4. Both store files exist.
5. For each of the two files: absent means copy, identical means skip, and different means fail unless `--force`,
   which copies over it.
6. The bytes to copy fit in the free space.
7. The kernels block is rendered from discovery over the ESP root after the copies and N's versions, and replaces
   the current block. The snapshots block and everything outside the blocks stay byte for byte. When the text is
   unchanged, limine.conf is not written (invariant 12.1.1).

Every refusal and failure says that nothing was changed, as spec 12.2 asks. A failure during the copies says
which files were already restored and that limine.conf was not changed.

A sketch of the output. The builder settles the wording, in the style of section 10:

```
$ sudo limen restore-kernels 12
limen: restored /boot/vmlinuz-6.18.60_1 and /boot/initramfs-6.18.60_1.img from snapshot 12
limen: kernel 6.18.60_1 is the default, no older kernels
limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old
```

```
$ sudo limen restore-kernels 12
limen: /boot/initramfs-6.18.60_1.img differs from snapshot 12's, re-run with --force to replace it, nothing was changed
```

The log line is `restore-kernels: <outcome>`, like the other commands. `--dry-run` prints the planned copies and
the new limine.conf and needs no root.

## The rootflags warning

The warning fires when the macro's value does not name the root subvolume by path (see "My calls") while the live
`/` is btrfs. A sketch:

```
limen: warning: ${CMDLINE} in /boot/EFI/limine/limine.conf does not name the root subvolume, add rootflags=subvol=/@ so that a rollback boots the restored root (see the README)
```

The refusal in `restore-kernels` uses the same test and names the same fix.

## README

- The commands table gets `restore-kernels <N>`, and the `--force` row covers capture and `restore-kernels`.
- A new section, "Rolling back to a snapshot", after "Snapshot entries", covers:
  - when to use it;
  - the requirement on `${CMDLINE}`;
  - a dry run of `restore-kernels` before anything is moved;
  - the steps of appendix 17.5 with placeholders for the device and the subvolume names (`sudo`, as README
    examples may use it);
  - the `--force` case;
  - the reserve note: the next sync may drop old snapshot entries;
  - regenerating the initramfs after the reboot, with Void's `xbps-reconfigure -f linux<series>` as the example;
  - deleting `@.broken` once everything works.

## VM scenario

A new `test/vm/void/scenarios/rollback.sh` runs the README procedure for real. It needs the snapshot's kernel to be
gone from the live system, which is the case `restore-kernels` exists for:

1. Set up snapshot support and write a marker file to `/`. Take snapshot N, which captures the current linux6.18
   kernel V. Change the marker.
2. Make the live system's kernels differ from N's. Install linux6.12 from the local repository, boot its entry,
   remove linux6.18 and purge V, so that the ESP root has no V files and the live root no V modules.
3. Boot N's entry.
4. In the snapshot boot, mount the btrfs top level, move `@` to `@.broken`, snapshot `@snapshots/N/snapshot` to
   `@`, and run `limen restore-kernels N`. Check its output: both files are restored and V is the default.
5. Make the kernels block's first entry the default again and reboot.
6. Check that the kernel is V, that `/` is subvolume `/@` with a new subvolume id, that the marker has N's
   content, that `limen sync` changes nothing, and that `limen list` reads `booted   normal (kernel V)`.
7. Regenerate the initramfs as the README says, reboot, and check that the system boots again.

Unit tests cover identical files, `--force` and the refusals. The builder may also check the `--force` path in the
VM if it is cheap.

## Fuzz test

A `fuzz: …` test for the planning function, per `test/fuzz/README.md`. It draws:
- limine.conf text with the blocks and a macro value with and without `rootflags`;
- ESP root files from a few versions, with or without initramfs;
- a record whose kernel comes from the same versions, and existing digests that equal it or not;
- N's versions with modules;
- free space;
- `--force`.

Rules that must hold for every input:
- The result is a refusal or a plan.
- A plan copies at most the record's two files, under `vmlinuz-<ver>` and `initramfs-<ver>.img`.
- It never copies over a different file without `--force`.
- Every kernel in the new block has modules in N, and the record's kernel is among them.
- The bytes outside the kernels block are unchanged.
- A refusal for the macro happens exactly when the last `rootflags` has no non-empty `subvol=` or has a
  `subvolid=`.

## Spec and docs

- Section 7: the warning asks for `subvol=` by path, and the section says where it shows.
- Section 8.9: the decisions above (identical, absent, different, the refusals, the space rule, one number, any
  boot).
- Section 10: the help text, with `--force` for capture and `restore-kernels`.
- Section 12.1: invariant 5 gets the `restore-kernels` exception.
- Section 14: M3 gets acceptance criteria in the style of M1 and M2, taken from the VM scenario above.
- Appendix 17.5: the `--force` note and a pointer to the README section.
- `cli.help_text` and the README commands table.
- Release notes: two `Added` entries, `restore-kernels` and the warning.

## Left to the builder

- The exact wording of messages, output lines and the log line, within the sketches above.
- How `runLocked` takes the opt-in for a snapshot boot. The snapshot-boot refusal sits in both `runLocked` and
  `planSync`. `restore-kernels` passes through the runner and calls `planSync` with `booted = .normal` and
  `snapshots = .copy`, so the refusal there never applies and the snapshots block stays as it is.
- The planning function's result type, and whether it reuses `plan.Plan` or has its own.
- Generalizing `store.copyVerified` so that a copy staged in the store can be published under a name in the ESP
  root.
- Golden case files or unit tests for the planner.
- The VM mechanics: booting the linux6.12 entry, and putting the default entry back.
