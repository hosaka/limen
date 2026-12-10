# M3 Follow-ups Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make files renamed into place on FAT survive a power cut, make the snapshot metadata warnings come in a
fixed order, settle whether a stale `subvolid=` in fstab breaks a rollback, and put the rollback section's warning
before its commands.

**Architecture:** Both write paths (`esp.writeAndRename`, `store.copyVerifiedTo`) sync the published file again
after the rename, proven by a new VM scenario that cuts the power right after limen writes. `readSnapshots` reads
snapshot directories in number order. The fstab question is settled by a throwaway VM experiment, and the README
changes follow from it.

**Tech Stack:** Zig 0.17.1 (std only), the QEMU VM harness under `test/vm/`, Void Linux guest.

**Spec:** docs/superpowers/specs/2026-12-10-m3-followups-design.md

## Global Constraints

- Conventional Commits. Commit with `git -c commit.gpgsign=false commit`, never `--no-verify`. End every commit
  message with:
  ```
  Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
  Claude-Session: https://claude.ai/code/session_01539KfyN8wnd5uvXXboUUAL
  ```
  (a Sonnet implementer writes `Claude Sonnet 5.5` in the first line).
- Comments only where the why is not obvious from the code, in English, describing the present. Docs use few
  semicolons, commas or full stops instead.
- No distribution names (`Void`, `VOID`, `xbps`) in `src/`.
- Tool output says "as root", never sudo. README examples may use sudo. No migration help.
- Tests are named by behaviour.
- Never run limen or the scenario commands on this machine, only in the VM through the harness.
- A user-facing change gets a changie note (`changie new --kind <Kind> --body "..."`), committed with it.

## Review Focus

1. The sync after the rename goes through a handle on the published inode, never a fresh open of the name that a
   concurrent writer could have replaced, and a failure of that sync is reported as a failed write.
2. In `copyVerifiedTo`, the file handle stays open across the cross-directory rename without `deinit` closing it
   twice or deleting the published file.
3. The power-cut scenario fails on the code before the fix. A scenario that passes either way proves nothing.
4. The power cut is immediate: the guest must not sync or unmount between limen's exit and the reboot.
5. The README procedure still reads in the order a person runs it.

---

### Task 1: A file renamed into place on FAT survives a power cut

**Files:**
- Create: `test/vm/void/scenarios/power-cut.sh`.
- Modify: `test/vm/lib.sh` (a power-cut helper), `test/vm/README.md` (the scenario list).
- Modify: `src/esp.zig` (`writeAndRename`), `src/store.zig` (`copyVerifiedTo`).
- Modify: `docs/SPEC.md`: the "Atomic replace" and "Directory sync" rows of the std table (about lines 240-241), and
  every place that describes the write sequence (grep for `sync` near `rename`, e.g. §8.9 about line 813 and the
  store copy about line 606).
- Create: one changie fragment, kind Fixed.

**Interfaces:**
- Produces in `test/vm/lib.sh`: `vm_power_cut <remote command>` runs the command and then
  `echo b > /proc/sysrq-trigger` in one remote shell, so nothing syncs in between, and waits for a new
  `/proc/sys/kernel/random/boot_id` as `vm_reboot` does. It fails when the command itself fails.

- [ ] **Step 1: Write the scenario.** `power-cut.sh`, using the existing scenarios' setup helpers:
  1. Bring the VM to a state where limen manages limine.conf (as `kernel-hook.sh` or `first-use.sh` do).
  2. Empty limine.conf's kernels block by hand (keep the two marker lines), keep that text as `edited`, and run
     `sync` so it is on disk.
  3. `vm_power_cut "limen sync"`.
  4. After the boot, assert that limine.conf holds the kernels block limen renders (`void_expected_block` or the
     helper the other scenarios use), that `limine.conf.old` equals `edited`, and that `limen sync` exits 0 with its
     last line ending in `unchanged`.

  The hand-edited limine.conf still boots (the fixture's hand-written entry), so a lost write shows up as a failed
  assertion, not a hung boot. If `limen capture` can be driven by hand for an existing snapshot without snapper
  writing its own files in the same moment, add a second power cut that covers a store copy and a record. Otherwise
  say so in the report.

- [ ] **Step 2: Run it on the current code.** `just vm test void power-cut`. Expected: FAIL, limine.conf still
  holds `edited` (or is damaged) and `limine.conf.old` is empty or missing. Copy the failing output into the report.
  If it passes, stop and report: the scenario does not reach the gap and needs a different mechanism.

- [ ] **Step 3: Sync the published file after the rename.**
  - `esp.writeAndRename`: keep the temporary file's handle open across the rename (do the rename with `Dir.rename`
    in the same directory, as `copyVerifiedTo` does across directories, since `File.Atomic.replace` closes the file
    first), set `file_exists = false` once it landed, then `sync` that handle. `deinit` closes it.
  - `store.copyVerifiedTo`: the same, the handle stays open across the rename and is synced after it, before the
    directory syncs.
  - One comment at each place, the why: on FAT the rename leaves the moved file's start cluster and size in its
    inode until that inode is written, and a directory sync does not write it.

- [ ] **Step 4: Run** `zig build test`, then `just vm test void power-cut store-corruption rollback`. Expected: all
  PASS.

- [ ] **Step 5: Docs and release note.**
  - SPEC: the std table rows and the write-sequence descriptions say the file is synced again after the rename, and
    why.
  - `test/vm/README.md`: a `power-cut` bullet in the scenario list, in the style of the others.
  - `changie new --kind Fixed --body "On FAT, a power cut within about 30 seconds of limen writing limine.conf, BOOTX64.EFI, a record or a stored kernel could leave that file empty or pointing at freed space. limen now syncs each file again after renaming it into place."`

- [ ] **Step 6: Verify and commit.** `just test` and `just lint` pass.
  ```bash
  git add src test/vm docs/SPEC.md .changes/unreleased
  git -c commit.gpgsign=false commit -m "fix: sync a file again after renaming it into place, so FAT keeps it across a power cut"
  ```

---

### Task 2: Warnings about snapshot metadata come in snapshot order

**Files:**
- Modify: `src/state.zig` (`readSnapshots`, about line 227).

- [ ] **Step 1: Show the failure.** Copy the checkout to a directory on tmpfs (`findmnt -T /tmp` shows whether
  `/tmp` is tmpfs) and run `zig build test` there. Expected: the test "an info.xml that is a directory or larger
  than 64 KiB is ignored with a warning" fails on the order of its two warnings. Note it in the report.

- [ ] **Step 2: Read in number order.** `readSnapshots` collects the numbered directory names first, sorts them
  ascending, then reads each one's `info.xml`. Its warnings then come in snapshot order on every file system. Keep
  the existing behaviour otherwise (which names count as snapshots, the final sort of `found`).

- [ ] **Step 3: Run** `zig build test` in the checkout and again in the tmpfs copy. Expected: PASS in both.

- [ ] **Step 4: Commit.** No release note: only the order of warnings changes.
  ```bash
  git add src/state.zig
  git -c commit.gpgsign=false commit -m "fix: warn about snapshot metadata in snapshot order"
  ```

---

### Task 3: The rollback section, fstab and order

**Files:**
- Modify: `README.md` ("Rolling back to a snapshot").
- Modify: `docs/SPEC.md` appendix 17.5, only if step 2 finds a break.
- Modify: `test/vm/void/scenarios/rollback.sh`, only if step 2 finds a break.

- [ ] **Step 1: The experiment.** A throwaway scenario, deleted before the commit (`test/vm/void/scenarios/
  fstab-subvolid.sh`), in the VM:
  1. Note `btrfs inspect-internal rootid /` and add `,subvolid=<that id>` to the options of the `/` line of
     `/etc/fstab`, as genfstab writes it. Reboot and check that this boot is normal (control).
  2. Mount the top level (`-o subvolid=5`) on `/mnt`, `btrfs subvolume snapshot /mnt/@ /mnt/@new`,
     `mv /mnt/@ /mnt/@.old`, `mv /mnt/@new /mnt/@`, unmount, reboot. The command line names `subvol=/@`, so this
     boots the new `@` with a new id, whose fstab still names the old id.
  3. Record: whether the guest comes back, `findmnt -no OPTIONS /`, whether `touch /rw-check` works, the exit status
     and stderr of `mount -a`, and any remount error in `dmesg` or the boot log.

- [ ] **Step 2: Act on the result.**
  - If `/` is read-only, the remount or `mount -a` fails: the README's "It needs:" list gets an item saying the `/`
    line of `/etc/fstab` must not carry `subvolid=` (the rollback gives `@` a new id), with the fix (drop the
    option, keep `subvol=/@`). SPEC 17.5 mirrors it. `rollback.sh` asserts after the rollback reboot that `/` is
    mounted read-write.
  - If nothing breaks, change no file for this item and record the result in the report.

- [ ] **Step 3: Move the warning.** In the README section, the paragraph that begins "`/mnt/@.broken` must not exist
  yet" moves above the command block, after the sentence that introduces the commands. Reword its first words only
  as far as the new position needs. The command block stays as it is.

- [ ] **Step 4: Verify and commit.** Delete the experiment scenario. `just test` and `just lint` pass. If
  `rollback.sh` changed, `just vm test void rollback` passes.
  ```bash
  git add README.md docs/SPEC.md test/vm
  git -c commit.gpgsign=false commit -m "docs: warn before the rollback commands, not after them"
  ```
  (If step 2 found a break, the commit is `docs: say that a rollback needs fstab's / line without subvolid=, and warn before the commands`.)
