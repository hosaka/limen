# limen M2: Snapshot Entries Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make snapper snapshots bootable from the Limine menu: `sync` renders the snapshots block from
records and a content-addressed store on the ESP, `capture`/`eliminate` and the snapper plugin keep them in step
with snapper, pruning and a space reserve keep the ESP safe, and a snapshot boot is detected and protected.

**Architecture:** As in M1, every mutating command reads state, plans the result as plain data with pure
functions, then executes the plan or prints it. New pure modules parse `/proc/self/mountinfo` and snapper's
`info.xml`, format and parse records, rewrite the kernel command line, and plan the snapshots block (pruning,
space guard, gc, rendering). New I/O sits in `store.zig` (hashing, verified copies, store and record
directories) and in `state.zig`. The initramfs generator joins the kernel layout as a second seam.

**Tech Stack:** Zig 0.17.1, standard library only; bash for the VM scenarios.

**Spec:** `docs/SPEC.md`, milestone M2 (section 14) and sections 5.3, 5.5, 6.2, 8, 9.2–9.4, 10–12. Step 0's
findings about snapper's plugin calls are in Task 1 and Task 11 and go into the spec in Task 16.

## Global Constraints

- Zig **0.17.1**. The std source at `/usr/lib/zig/0.17/lib/zig/std/` wins over docs and memory; never use master
  docs or snippets from 0.11 to 0.15. The API table in spec section 4.1 is verified.
- No `zig fetch` dependencies, no C libraries, no libc.
- Nothing distribution-specific in `src/` (the `no-distro-names` hook greps `Void|VOID|xbps`). Fixtures in
  `testdata/` and files in `dist/<distribution>/` may name Void.
- limen never runs snapper, btrfs or any other program (invariant 12.1.7), and never calls D-Bus.
- Store files: `<esp>/limen/store/<first 32 hex of the BLAKE2b-512 digest>`. Records: `<esp>/limen/records/<N>`
  (N in decimal, no leading zeros), exactly:

  ```
  limen 1
  kernel <version>
  vmlinuz <128 lowercase hex>
  initramfs <128 lowercase hex>
  ```

- Store paths in limine.conf: `boot():/limen/store/<32 hex>#<128 hex>`. Live kernel paths never get a suffix.
- Execution order (invariant 12.1.3): store copies and record writes, then EFI binaries, then `limine.conf.old`
  and limine.conf, then record deletions, store deletions and leftover temporary files.
- Every file limen writes on the ESP goes through an atomic write (temporary file in the same directory, `sync`,
  rename, directory sync). Store copies are verified (spec 8.4 step 3) before their rename.
- Exit codes: 0 ok or nothing to do, 1 error, 2 usage or configuration error. `kernel-hook` and `snapper-plugin`
  map "does not apply" to 0. Messages start with `limen: `, name the file and say whether anything changed.
- Mutating commands hold `/run/limen.lock` (60 s) from reading state to the end of execution and append one line
  to `/var/log/limen.log` (spec 9.3); `log.append` is only safe under the lock.
- Comments explain only a non-obvious *why*; Conventional Commits; a user-facing change gets a release note
  with `changie new --kind Added --body "…"` in the same commit (`AGENTS.md`).
- Work on the branch `m2-snapshot-entries`; every commit passes the pre-commit hooks (`just lint`), never
  `--no-verify`.

## Decisions this plan adds to the spec

The user reviews these with the plan.

- **Snapshot support needs a live root.** `Context.live` holds `/proc/self/mountinfo` and `/proc/cmdline`;
  `main` fills it only when `--root` resolves to `/`. Golden tests inject it, which is the "internal entry point
  that takes the state directly" of spec section 13.
- **The snapshots markers are the opt-in.** snapper is not required: without the `# BEGIN/END limen snapshots`
  pair, `sync` and `kernel-hook` manage the kernels block only and leave records and the store alone, with no
  error, even when snapshot support is active. This replaces spec 6.2's "required when snapshot support is
  active" (Task 16 updates the spec). `capture` without the pair fails with a message that shows the two lines
  to add; the plugin exits 0. No code upgrades an M1 limine.conf: its user adds the pair by hand.
- **Inactive is not off.** With `snapshots = off` the snapshots block is rendered empty. When support is
  inactive for another reason (another `--root`, `snapshots_dir` not on btrfs or on another filesystem than `/`),
  the block is copied through unchanged and records and store are left alone, so a kernel installed into a
  chroot (`xbps-install -r`) cannot wipe the live system's snapshot entries.
- **Snapshot mode** is the `subvol=` of the last `rootflags=` in `/proc/cmdline` matching
  `<prefix>/<N>/snapshot`, or `/` being an `overlay` mount (then N is unknown). Either one makes `sync`,
  `capture`, `eliminate` and `init` refuse.
- **Records that cannot be rendered.** A record whose snapshot's `info.xml` is invalid stays (no entry, warning).
  A record whose store file is missing is dropped with the reason "store file missing", so limine.conf never
  references a missing file; `capture N` makes a new one. A malformed record fails the run (spec 5.3).
- **Capture refuses what pruning would undo.** A capture whose snapshot `max_entries` or the reserve would drop in
  the same run fails with a message and changes nothing.
- **`eliminate N` without a record** is exit 1 interactively; the plugin's delete path never fails on it.
- **`skip_types` applies at capture time only**; existing records of a skipped type stay until pruned.
- **`list`'s first line** becomes `booted   normal (kernel <ver>)` or `booted   snapshot <N> (kernel <ver>)`
  (spec section 10).
- **Golden tests rerun every time:** the test run step gets `has_side_effects = true`, because editing a `.case`
  file does not invalidate zig's cache (M1 carry-over).
- **Reserve `auto`** counts every `vmlinuz-*` and `initramfs-*.img` in the ESP root, including an initramfs
  without a vmlinuz (spec 8.5, M1 carry-over).

## Review Focus

1. **A store file deleted or damaged by hand.** limine.conf must never reference a missing store file: the record
   is dropped ("store file missing") and the run reports it. Pinned in Task 9 (`snapshots-store-missing.case`).
2. **A long or odd description.** Multibyte UTF-8 past 60 characters is cut at a code point, control characters
   and newlines become spaces, and nothing breaks the entry. Pinned in Task 7.
3. **A manual `capture` of an old snapshot** that `max_entries` or the reserve would drop at once fails with a
   message and changes nothing. Pinned in Task 10.
4. **Kernel entries only on a system that has `/.snapshots` on btrfs** (no snapper, or no wish for snapshot
   entries; no snapshots pair in limine.conf): `sync` and `kernel-hook` work as in M1 and touch no records or
   store; `capture` names the missing lines; the plugin exits 0. Pinned in Tasks 9, 10 and 11.
5. **A `snapshots_dir` holding things that are not snapshots** (`lost+found`, `4.tmp`, a number without
   `info.xml`, an `info.xml` whose `num` differs from its directory): ignored or warned about, never an entry
   with a wrong path. Pinned in Task 8.

## File structure

| File | Responsibility |
|---|---|
| `src/mountinfo.zig` (new) | Parse mountinfo, find the mount of a path, the btrfs path of a directory (pure) |
| `src/time.zig` (new) | snapper's UTC dates to Unix seconds, Unix seconds to local `YYYY-MM-DD HH:MM` (pure) |
| `src/snapper.zig` (new) | `info.xml` extraction (pure) |
| `src/record.zig` (new) | Record parsing and formatting (pure) |
| `src/cmdline.zig` (new) | Tokenizing, `rootflags` rewrite, the snapshot command line, `subvol=` lookup (pure) |
| `src/initramfs.zig`, `src/initramfs/dracut.zig` (new) | Initramfs generator seam: overlay parameters (pure) |
| `src/snapshots.zig` (new) | Snapshot environment (support, booted), pruning, space guard, gc, block rendering (pure) |
| `src/store.zig` (new) | BLAKE2b-512 hashing, verified copies, store and records directories (I/O) |
| `src/snapshot_commands.zig` (new) | `capture`, `eliminate`, `snapper-plugin` |
| `src/layout.zig`, `src/layout/versioned.zig` | Modules marker and the largest-files lookup move into the seam |
| `src/state.zig`, `src/plan.zig`, `src/execute.zig`, `src/commands.zig`, `src/list.zig`, `src/init.zig`, `src/cli.zig`, `src/main.zig`, `src/esp.zig`, `src/reserve.zig`, `src/reason.zig` | Extended |
| `src/sync_cases_test.zig`, `testdata/sync/*.case`, `testdata/tz/Asia-Tokyo`, `testdata/hash/limen.txt` | Golden cases and fixtures |
| `dist/snapper/plugins/50-limen`, `dist/dracut/limen.conf` (new) | Integration files |
| `test/vm/void/build.sh`, `test/vm/void/lib.sh`, `test/vm/void/scenarios/snapshot-*.sh` | Image with snapper; acceptance |
| `README.md`, `docs/SPEC.md`, `docs/superpowers/specs/2026-12-08-limen-init-design.md` | Documentation |

---

### Task 1: snapper in the Void test image

**Files:**
- Modify: `test/vm/void/build.sh`, `test/vm/void/fixtures/` (new snapper config fixture), `test/vm/README.md`
- Test: `test/vm/tests/build_test.sh`, `test/vm/selftest.sh`

**Interfaces:**
- Produces: an image with snapper, dbus and a snapper config `root` for `/`, ready for the scenarios of Tasks 14
  and 15. The image does not contain limen's dracut snippet or plugin: the scenarios install `dist/` like a user.

Step 0 (2026-12-09, in a throwaway VM from image `6670addb397d`) found that this setup works with the existing
`@snapshots` mounted at `/.snapshots`, without `snapper create-config` (which refuses an existing `/.snapshots`):
`xbps-install snapper dbus`; the runit service `dbus` enabled (dbus activates `snapperd` on demand, so the
`snapperd` service stays off); `/etc/snapper/configs/root` copied from
`/usr/share/snapper/config-templates/default` with `SUBVOLUME="/"` and `ALLOW_USERS="tester"`;
`SNAPPER_CONFIGS="root"` in `/etc/conf.d/snapper`. `/usr/lib/snapper/plugins/` does not exist after the install.

- [ ] **Step 1: Extend the test** in `test/vm/tests/build_test.sh` (follow how it checks the existing package
  list and services) so that it expects `snapper` and `dbus` in the base install and `dbus` among the enabled
  services.
- [ ] **Step 2: Run** `test/vm/tests/build_test.sh` — Expected: FAIL on the new expectations.
- [ ] **Step 3: Implement** in `build.sh`: add `snapper dbus` to the `installing the base system` line; enable
  `dbus` next to `sshd` and `dhcpcd`; in a new step `configuring snapper`, copy the template inside the chroot
  and set the three values with `sed`, failing if any of them is not set afterwards. Add the image's snapper facts
  to `test/vm/README.md` (guest facts).

- [ ] **Step 4: Run `test/vm/selftest.sh`** — Expected: `selftest: ok`; `test/vm/hash.sh void` prints a new hash.
- [ ] **Step 5: Commit** `test: add snapper and dbus to the Void test image`.
- [ ] **Step 6: Human checkpoint.** The image needs root to build: ask the user to run `just vm build void`
  (or to let CI build it). Tasks 2–13 don't need it; Tasks 14 and 15 do.

### Task 2: Reading mountinfo

**Files:**
- Create: `src/mountinfo.zig`
- Modify: `src/main.zig` (test imports)

**Interfaces:**
- Produces:
  - `pub const Mount = struct { dev: []const u8, root: []const u8, mount_point: []const u8, fstype: []const u8 }`
  - `pub fn parse(arena: Allocator, text: []const u8) Allocator.Error![]const Mount`: fields 3 (`major:minor`),
    4 and 5 (octal escapes `\NNN` decoded), and the field after ` - `; lines without them are skipped.
  - `pub fn containing(mounts: []const Mount, path: []const u8) ?Mount`: the mount whose mount point is the
    longest component-wise prefix of `path`; for equal mount points the later line wins (it is on top).
  - `pub fn subvolumePath(arena: Allocator, mount: Mount, path: []const u8) Allocator.Error![]const u8`:
    `mount.root` plus the rest of `path` below the mount point, without a doubled or trailing `/`.

- [ ] **Step 1: Write the failing tests** in `src/mountinfo.zig`, using the three target lines of spec 8.2:
  - `test "parses the target system's lines"`: line 1 → `dev "0:26"`, `root "/@"`, `mount_point "/"`, `fstype "btrfs"`;
    line 2 → `fstype "vfat"`, `mount_point "/boot"`.
  - `test "decodes octal escapes"`: mount point `/mnt/my\040disk\134x` → `/mnt/my disk\x`.
  - `test "flat layout"`: `subvolumePath(containing(m, "/.snapshots"), "/.snapshots")` = `"/@snapshots"`.
  - `test "nested layout"`: only the `/` line → `"/@/.snapshots"`.
  - `test "prefixes are compared by component"`: mounts `/` and `/.snap` → `containing("/.snapshots")` is `/`.
  - `test "the later of two mounts on one point wins"`.
  - `test "a snapshot boot's overlay root"`:
    `40 1 0:40 / / rw,relatime - overlay LiveOS_rootfs rw,lowerdir=/run/rootfsbase,upperdir=/run/overlayfs/root,workdir=/run/overlayfs/work`
    → `fstype "overlay"`.
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL (`mountinfo.zig` symbols missing).
- [ ] **Step 3: Implement** the three functions.
- [ ] **Step 4: Run** `zig build test` — Expected: PASS.
- [ ] **Step 5: Commit** `feat: read mountinfo`.

### Task 3: Snapshot metadata and records

**Files:**
- Create: `src/time.zig`, `src/snapper.zig`, `src/record.zig`
- Modify: `src/main.zig` (test imports)

**Interfaces:**
- Produces:
  - `time.parseUtc(text: []const u8) ?i64`: `YYYY-MM-DD HH:MM:SS` (UTC) to Unix seconds; null for anything else,
    including impossible dates.
  - `snapper.Kind = enum { single, pre, post }`,
    `snapper.Info = struct { num: u32, kind: Kind, date: i64, description: ?[]const u8, pre_num: ?u32 }`,
    `snapper.parseInfo(arena: Allocator, text: []const u8) Allocator.Error!?Info`: top-level elements only
    (anything inside `<userdata>` is ignored), entities `&amp; &lt; &gt; &quot; &apos;` and `&#N;`/`&#xN;`
    decoded; null when `num`, `type` or `date` is missing or invalid; an empty description is null.
  - `record.Digest = [128]u8` (lowercase hex), `record.Record = struct { kernel: []const u8, vmlinuz: Digest, initramfs: Digest }`,
    `record.parse(text: []const u8) error{ UnknownFormat, Malformed }!Record`,
    `record.format(w: *std.Io.Writer, r: Record) std.Io.Writer.Error!void`.

- [ ] **Step 1: Write the failing tests**:
  - `test "UTC dates"`: `"1970-01-01 00:00:00"` → 0; `"2026-02-07 13:55:10"` → 1770472510;
    `"2028-02-29 00:00:00"` valid; `"2026-02-29 00:00:00"`, `"2026-13-01 00:00:00"`, `"2026-02-07"`,
    `"2026-02-07T13:55:10"` → null.
  - `test "the spec's info.xml"` (spec 8.3) → `num 2`, `.single`, `date 1770472510`, description `"Stable v1.0.0"`.
  - `test "entities"`: `a &amp; b &lt;c&gt; &quot;d&quot; &apos;e&apos; &#65;&#x42;` → `a & b <c> "d" 'e' AB`.
  - `test "post snapshots"`: `<type>post</type>` with `<pre_num>3</pre_num>` → `.post`, `pre_num 3`.
  - `test "userdata is ignored"`: `<userdata><key>num</key><value>9</value></userdata>` before `<num>2</num>`
    and a `<description>` inside userdata change nothing.
  - `test "invalid metadata"`: no `<num>`, `<num>x</num>`, no `<date>`, `<type>other</type>` → null.
  - `test "records round-trip"` and `test "records are strict"`: `limen 2` → `UnknownFormat`; a missing line,
    an extra line, uppercase hex, a 127-character digest, CRLF line ends and an empty kernel → `Malformed`.
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement** the three modules (`time.zig` holds only `parseUtc` for now).
- [ ] **Step 4: Run** `zig build test` — Expected: PASS.
- [ ] **Step 5: Commit** `feat: read snapper metadata and limen records`.

### Task 4: The snapshot command line

**Files:**
- Create: `src/cmdline.zig`, `src/initramfs.zig`, `src/initramfs/dracut.zig`
- Modify: `src/main.zig` (test imports)

**Interfaces:**
- Produces:
  - `cmdline.tokenize(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8`: split on spaces,
    double-quoted parts stay in their token (quotes kept).
  - `cmdline.snapshotCmdline(arena: Allocator, base: []const u8, subvol: []const u8, overlay: []const []const u8, append: []const u8) Allocator.Error![]const u8`
    (spec 8.6 steps 1–3).
  - `cmdline.rootflagsSubvol(text: []const u8) ?[]const u8`: the last `subvol=` of the last `rootflags=` token.
  - `initramfs.overlayParams() []const []const u8`, the seam's only `switch`-free selector for now, returning
    `dracut.overlay_params` (`&.{"rd.overlay=1"}`).

- [ ] **Step 1: Write the failing tests** (`S` = `/@snapshots/4/snapshot`, overlay `{"rd.overlay=1"}`, append ""):
  - `test "the spec's example"`: `root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@ rw loglevel=4`
    → `root=UUID=c3045f5e-0676-408b-a5f5-293f7803b1d8 rootflags=subvol=/@snapshots/4/snapshot rw loglevel=4 rd.overlay=1`.
  - `test "other rootflags options stay"`: `rootflags=rw,noatime,subvolid=256,subvol=/@,subvol=@ quiet`
    → `rootflags=rw,noatime,subvol=S quiet rd.overlay=1`.
  - `test "no rootflags"`: `root=UUID=x rw` → `root=UUID=x rw rootflags=subvol=S rd.overlay=1`.
  - `test "only the last rootflags changes"`: `rootflags=a rootflags=b,subvol=/@` → `rootflags=a rootflags=b,subvol=S rd.overlay=1`.
  - `test "quoted values are one token"`: `acpi_osi="Windows 2020" rootflags=subvol=/@` keeps `acpi_osi="Windows 2020"`.
  - `test "present tokens are not added twice"`: base containing `rd.overlay=1 quiet`, append `quiet splash` →
    one `rd.overlay=1`, one `quiet`, then `splash`.
  - `test "subvol lookup"`: `… rootflags=rw,subvol=/@snapshots/4/snapshot rd.overlay=1` → `/@snapshots/4/snapshot`;
    no `rootflags=` → null.
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement**. Never emit `subvolid=` (spec 8.6).
- [ ] **Step 4: Run** `zig build test` — Expected: PASS.
- [ ] **Step 5: Commit** `feat: compute the snapshot command line`.

### Task 5: The layout seam answers for any root

M1 left the modules check in `state.zig` (carry-over); capture needs it for a snapshot root, and the reserve needs
the largest files including an initramfs without a vmlinuz.

**Files:**
- Modify: `src/layout.zig`, `src/layout/versioned.zig`, `src/state.zig`, `src/reserve.zig`, `src/list.zig`,
  `src/commands.zig`

**Interfaces:**
- Produces:
  - `layout.modulesMarker(arena: Allocator, version: []const u8) Allocator.Error![]const u8`
    (`usr/lib/modules/<ver>/modules.builtin` for `versioned`), and `layout.Input.module_dirs` becomes
    `layout.Input.versions_with_modules: []const []const u8`; `state` checks the marker the seam names.
  - `layout.Sizes = struct { vmlinuz: u64, initramfs: u64 }`, `layout.largestFiles(input: Input) Sizes` over every
    kernel and initramfs file name in the ESP root.
  - `reserve.bytes(r: config.Reserve, largest: layout.Sizes) u64`.
  - `layout.newestCapturable(kernels: []const Kernel, versions_with_modules: []const []const u8) ?Kernel`: the
    newest kernel that has an initramfs and whose version is in the list (spec 8.4 step 2).

- [ ] **Step 1: Write the failing tests**: `test "an initramfs without a vmlinuz counts for the reserve"`
  (`initramfs-6.12.1_1.img` of 120 MiB, no `vmlinuz-6.12.1_1`, `vmlinuz-6.18.67_1` 15 MiB → `.auto` = 270 MiB);
  `test "capture picks the newest kernel the snapshot has modules for"` (kernels 6.18.67_1 and 6.12.68_1, the
  snapshot has modules for 6.12.68_1 only → 6.12.68_1; none → null; a kernel without initramfs is never picked).
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement**; move the modules marker out of `state.zig`, keep every existing test passing.
- [ ] **Step 4: Run** `zig build test` — Expected: PASS, all M1 golden cases unchanged.
- [ ] **Step 5: Commit** `refactor: ask the layout seam for module markers and file sizes`.

### Task 6: The store

**Files:**
- Create: `src/store.zig`, `testdata/hash/limen.txt` (content `limen\n`)
- Modify: `src/esp.zig`, `src/reason.zig`, `src/main.zig` (test imports)

**Interfaces:**
- Produces:
  - `store.limen_dir = "limen"`, `store.store_dir = "limen/store"`, `store.records_dir = "limen/records"` (ESP-relative).
  - `store.hashFile(io: Io, dir: Dir, name: []const u8) !record.Digest`: streaming `Blake2b512`, lowercase hex.
  - `store.copyVerified(io: Io, src: Dir, src_name: []const u8, store: Dir, expected: record.Digest) !u64`:
    copy to an atomic temporary file in `store` while hashing, `sync`, read the copy back and hash it, rename to
    the 32-hex prefix only when the three digests match; otherwise `error.SourceChanged` or `error.CopyCorrupt`
    and no file is left behind. Returns the bytes written. Files are streamed, never loaded whole (~116 MiB).
  - `store.StoreFile = struct { name: []const u8, size: u64 }`, `store.Listing = struct { files: []const StoreFile, temporary: []const []const u8 }`,
    `store.listStore(io, arena, esp: Dir) !Listing`: names of exactly 32 lowercase hex are files, others temporary.
  - `store.Stored = struct { num: u32, record: record.Record }`, `store.Records = struct { records: []const Stored, temporary: []const []const u8 }`,
    `store.readRecords(io: Io, arena: Allocator, esp: Dir, malformed: *u32) !store.Records`: decimal names are
    records, others temporary; a malformed record returns `record.parse`'s error with its number in `malformed`,
    and `state` turns that into a `ReadFailure` naming `<esp>/limen/records/<N>`.
  - `store.writeRecord(io, esp: Dir, num: u32, r: record.Record) !void` through the atomic write.
  - `esp.space` maps errnos to `error.AccessDenied`, `error.FileSystem`, `error.Unexpected` and `reason()` gains
    them and `SymLinkLoop` (M1 carry-over).

- [ ] **Step 1: Write the failing tests**:
  - `test "digests match b2sum"`: `testdata/hash/limen.txt` →
    `b7637f1b42d3e2c7930fa2b7d6ef54e516e127c6b54df1bbabc92b9e4428973f52afa1cb98902f8687d14542999f5cefa84016df2d762728d30c601a76f2ec59`.
  - `test "a verified copy lands under its prefix"`: store holds `b7637f1b42d3e2c7930fa2b7d6ef54e5` with the source's bytes, nothing else.
  - `test "a source that changed leaves nothing behind"`: a wrong `expected` → `error.SourceChanged`, the store directory is empty.
  - `test "listing separates temporary files"`: `0123…` (32 hex), `tmpAbCd`, `0123` → one file, two temporary.
  - `test "records round-trip on disk"` and `test "a malformed record reports its number"` (`malformed` is 4).
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement**.
- [ ] **Step 4: Run** `zig build test` — Expected: PASS.
- [ ] **Step 5: Commit** `feat: keep kernels and initramfs files in a verified store`.

### Task 7: Planning and rendering the snapshots block

**Files:**
- Create: `src/snapshots.zig`, `testdata/tz/Asia-Tokyo` (copy of `/usr/share/zoneinfo/Asia/Tokyo`)
- Modify: `src/time.zig`, `src/main.zig` (test imports)

**Interfaces:**
- Consumes: `snapper.Info`, `record.Record`, `store.StoreFile`, `store.Stored`, `cmdline.snapshotCmdline`, `limine_conf.sanitizeLine`.
- Produces:
  - `time.formatLocal(w: *std.Io.Writer, unix: i64, tz: ?*const std.tz.Tz) std.Io.Writer.Error!void`:
    `2026-12-08 11:37`, or `2026-12-08 02:37 UTC` without a time zone.
  - `snapshots.Snapshot = struct { num: u32, info: ?snapper.Info, versions_with_modules: []const []const u8 }`
    (`info` null: invalid metadata; the directory has an `info.xml`).
  - `snapshots.NewFile = struct { digest: record.Digest, size: u64 }`,
    `snapshots.Capture = struct { num: u32, record: record.Record, new_files: []const NewFile }`.
  - `snapshots.Input = struct { snapshots: []const Snapshot, records: []const store.Stored, store: []const store.StoreFile, captures: []const Capture, max_entries: u32, reserve: u64, free: u64, title: []const u8, macro_value: []const u8, subvol_prefix: []const u8, overlay: []const []const u8, append: []const u8, tz: ?*const std.tz.Tz }`.
  - `snapshots.DropReason = enum { snapshot_deleted, store_file_missing, max_entries, reserve }`,
    `snapshots.Drop = struct { num: u32, reason: DropReason }`.
  - `snapshots.Planned = struct { kept: []const store.Stored, drops: []const Drop, delete_store: []const []const u8, new_bytes: u64, freed_bytes: u64, unrendered: []const u32, entries: []const u8 }`.
  - `snapshots.Outcome = union(enum) { ok: Planned, capture_refused: struct { num: u32, reason: DropReason, missing: u64 } }`.
  - `snapshots.plan(arena: Allocator, input: Input) Allocator.Error!Outcome`, spec 8.5 in order: deleted
    snapshots, then missing store files, then `max_entries` (lowest numbers first), then the reserve
    (`free − new_bytes + bytes of store files no kept record references`, dropping the lowest number while below
    `reserve`). Captures count as records. `entries` is the block's content (spec 8.7), empty without records.
- Rendering (spec 8.7): a directory `/<title> snapshots` with `    comment: read-only root with a RAM overlay, changes are lost at reboot`,
  then per kept record, newest first, `//<N>  <local date>  <description or type>`,
  `    comment: snapper snapshot <N> (<type>), kernel <version>`, `    protocol: linux`, the two store paths and
  `    cmdline: <snapshotCmdline(macro_value, "<subvol_prefix>/<N>/snapshot", …)>`. The description is sanitized
  like titles and cut to 60 characters (code points, never inside one).

- [ ] **Step 1: Write the failing tests** (Tokyo from `testdata/tz/Asia-Tokyo`):
  - `test "local time"`: 1796697420 → `2026-12-08 11:37`; without a zone → `2026-12-08 02:37 UTC`.
  - `test "the spec's block"`: one record for snapshot 4 (`single`, date 1796697420, "before nvidia update",
    kernel 6.18.67_1), macro value and prefix of the target system → exactly the block of spec 8.7 (with real digests).
  - `test "no records render nothing"`.
  - `test "deleted snapshots are dropped and their files collected"`: a file shared with a kept record stays.
  - `test "a missing store file drops its record"`.
  - `test "max_entries drops the oldest"`: records 1, 2, 3, `max_entries 2` → drop 1; `0` → no limit.
  - `test "the reserve drops the oldest until it holds"`: free 100 MiB, reserve 262 MiB, records 1–4 each with
    two unique 50 MiB files → drops 1 and 2.
  - `test "a capture the reserve would drop is refused"` → `capture_refused` with `.reserve` and the missing bytes.
  - `test "a capture older than max_entries is refused"`.
  - `test "invalid metadata keeps the record without an entry"` → `unrendered = {N}`, no drop.
  - `test "descriptions are cut at a code point"`: 59 ASCII characters then `é` and more → ends with `é`;
    a description with `\n` and `\t` → spaces.
  - `test "no description shows the type"`.
  - `test "planning twice is stable"`: feeding `kept` back yields no drops and no deletions (invariant 12.1.8).
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement**.
- [ ] **Step 4: Run** `zig build test` — Expected: PASS.
- [ ] **Step 5: Commit** `feat: plan and render the snapshots block`.

### Task 8: Reading snapshot state

**Files:**
- Modify: `src/state.zig`, `src/snapshots.zig`, `src/commands.zig` (`Context`), `src/main.zig`, `src/esp.zig`

**Interfaces:**
- Produces:
  - `snapshots.Live = struct { mountinfo: []const u8, cmdline: []const u8 }`; `commands.Context` gains
    `live: ?snapshots.Live = null` and `space_override: ?esp.Space = null` (tests only); `main` fills `live` from
    `/proc/self/mountinfo` and `/proc/cmdline` when the resolved root is `/`.
  - `snapshots.Environment = struct { support: Support, booted: Booted }`,
    `snapshots.Support = union(enum) { active: struct { subvol_prefix: []const u8 }, off, inactive: Inactive }`,
    `snapshots.Inactive = enum { not_live_root, not_btrfs, other_filesystem }`,
    `snapshots.Booted = union(enum) { normal, snapshot: ?u32 }`,
    `snapshots.environment(arena: Allocator, config: Config, live: ?Live) Allocator.Error!Environment`
    (spec 8.1 and 8.8; the same-filesystem check is skipped in a snapshot boot).
  - `state.readSnapshots(io, arena, target: Target, config: Config, with_modules: bool, warn: *std.Io.Writer, failure: *ReadFailure) ![]const snapshots.Snapshot`:
    numeric directories of `<root>/<snapshots_dir>` that have an `info.xml`; a directory whose `info.xml` has
    another `num` is invalid with a warning; with `with_modules`, the versions whose modules marker exists in
    `<N>/snapshot` (an unreadable modules directory counts as none).
  - `state.readTimeZone(io, arena, root: Dir) ?std.tz.Tz` from `<root>/etc/localtime`; any failure → null.
  - `esp.findLimineConf` failures name the candidate path (M1 carry-over).

- [ ] **Step 1: Write the failing tests**:
  - `snapshots.environment`: flat target layout → active with `/@snapshots`; nested → `/@/.snapshots`;
    `snapshots_dir` on ext4 → `not_btrfs`; on another btrfs device than `/` → `other_filesystem`;
    `snapshots = off` → `off`; `live` null → `not_live_root`; the cmdline
    `root=UUID=x rootflags=subvol=/@snapshots/4/snapshot rw rd.overlay=1` with an overlay `/` → active and
    `snapshot 4`; an overlay `/` with a normal cmdline → `snapshot null`.
  - `test "readSnapshots skips what is not a snapshot"`: a tree with `lost+found/`, `4.tmp/info.xml`, `5/` (no
    info.xml), `6/info.xml` with `<num>7</num>` and a valid `3/info.xml` → snapshot 3 valid, 6 invalid, one warning.
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement**.
- [ ] **Step 4: Run** `zig build test` — Expected: PASS.
- [ ] **Step 5: Commit** `feat: read snapshots, records and the snapshot environment`.

### Task 9: sync renders the snapshots block

**Files:**
- Modify: `src/plan.zig`, `src/execute.zig`, `src/commands.zig`, `src/limine_conf.zig`, `src/sync_cases_test.zig`, `build.zig`
- Create: `testdata/sync/snapshots-*.case`, `testdata/sync/error-snapshot-*.case`

**Interfaces:**
- Consumes: Tasks 6–8.
- Produces:
  - `limine_conf.replaceSnapshotsBlock(gpa, text, parsed, entries) Allocator.Error![]u8`; `plan.Problem` gains
    `snapshot_boot: ?u32`.
  - `plan.Snapshots = union(enum) { copy, empty, active: snapshots.Input }` (`copy`: support inactive or no
    snapshots pair, block and records untouched; `empty`: `snapshots = off`, block rendered empty; `active`: planned), `plan.SyncInput.snapshots: plan.Snapshots`, and the plan's new lists:
    `store_copies` (source dir, name, digest), `record_writes`, `record_deletes`, `store_deletes`,
    `temporary_deletes`, `drops`; `execute` runs them in the order of the Global Constraints.
  - stdout after a sync with support active, each part only when non-zero:
    `limen: <n> snapshot entr(y|ies), dropped <k> (<reasons>), removed <m> unreferenced store files (<size>)`,
    before it one line per drop: `limen: dropped the entry of snapshot <N>: <reason>` with the reasons
    `snapshot deleted`, `store file missing`, `more than max_entries`, `below the space reserve`.
  - The log outcome gains `, <n> snapshot entries` and `, dropped <N>, <N>` (spec 9.3).
  - Golden case sections: `--- mountinfo` and `--- cmdline` (set `Context.live`), `--- space` (`<free> <total>`
    in bytes, sets `space_override`), `--- command` (the command line after `limen`, default `sync`).

- [ ] **Step 1: Extend the harness and write the failing cases**: `snapshots-several`, `snapshots-prune-max-entries`,
  `snapshots-prune-reserve`, `snapshots-deleted-gc`, `snapshots-store-missing`, `snapshots-off-renders-empty`,
  `snapshots-inactive-copied-through`, `snapshots-temporary-files-removed`, `snapshots-no-block-kernels-only`
  (support active, records and store present, no pair: kernels synced, exit 0, records and store untouched),
  `error-snapshot-boot` (exit 1, "booted into snapshot 4"), `error-snapshot-malformed-record`.
  Store file contents in the tree are short texts; compute their digests with `b2sum` when writing the case.
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement**: snapshot mode makes `sync` exit 1 and `kernel-hook` exit 0 with
  `limen: warning: booted into snapshot <N>, the ESP was not changed`; `build.zig` sets `has_side_effects` on
  the test run step. `--verbose` also prints the reserve computation and why each snapshot without a record has
  none.
- [ ] **Step 4: Run** `zig build test` — Expected: PASS, M1 cases unchanged; a second run of every case plans nothing.
- [ ] **Step 5: Release note and commit**: `changie new --kind Added --body "Snapshot entries: limine.conf's snapshots block lists the snapshots limen has captured, booting each read-only with a RAM overlay"`;
  `feat: render the snapshots block`.

### Task 10: capture and eliminate

**Files:**
- Create: `src/snapshot_commands.zig`, `testdata/sync/capture-*.case`, `testdata/sync/eliminate-*.case`
- Modify: `src/cli.zig`, `src/main.zig`, `src/commands.zig` (share the read/plan/execute path with sync)

**Interfaces:**
- Produces: `cli.Command` gains `capture` and `eliminate` (Task 11 adds `snapper_plugin`); `cli.Options` gains `force: bool` and
  `numbers: []const u32` (`capture`/`eliminate` need at least one decimal `u32`; `--force` elsewhere is a usage
  error, exit 2). `snapshot_commands.capture(ctx, numbers, force) Exit`, `snapshot_commands.eliminate(ctx, numbers) Exit`.
- Messages (exit 1 unless noted, all ending `, nothing was changed` where nothing was):
  `snapshot support is not active (<reason>)`, `snapshot <N> does not exist in <snapshots_dir>`,
  `<snapshots_dir>/<N>/info.xml is not valid`, `snapshot <N> is a <type> snapshot, which skip_types leaves out`,
  `snapshot <N> has no modules for a kernel on the ESP that has an initramfs`,
  `not enough space on <esp> for snapshot <N>: <size> short of the reserve of <size>`,
  `snapshot <N> is older than the newest <max_entries>`, `snapshot <N> has no entry` (eliminate),
  `<limine.conf> has no snapshots block: add the lines '# BEGIN limen snapshots' and '# END limen snapshots'`,
  and exit 0: `snapshot <N> already has an entry (--force captures it again), nothing was changed`.
  Success: `limen: captured snapshot <N> (kernel <ver>, <bytes> new bytes)`, then the sync lines.
  Log: `captured <N> (kernel <ver>, <bytes> new bytes)` (spec 9.3).

- [ ] **Step 1: Write the failing tests**: CLI parse tests for the new commands and `--force`; cases
  `capture-new`, `capture-shared-files` (0 new bytes), `capture-force`, `capture-already`, `capture-skip-type`,
  `capture-no-modules`, `capture-refused-reserve`, `capture-refused-max-entries`, `capture-inactive`,
  `capture-no-block`,
  `eliminate`, `eliminate-no-entry`. `capture-new` asserts the store file's bytes equal the source's.
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement**; hash the sources before planning, copy them again in `execute` (spec 8.4 step 3).
  With `--dry-run`, print the planned store copies, record writes and the new limine.conf, take no lock and
  change nothing (hashing still reads the sources).
- [ ] **Step 4: Run** `zig build test` — Expected: PASS.
- [ ] **Step 5: Release note and commit**: `changie new --kind Added --body "limen capture and limen eliminate add and remove a snapshot's entry by hand"`;
  `feat: capture and eliminate snapshots`.

### Task 11: The snapper plugin

**Files:**
- Modify: `src/snapshot_commands.zig`, `src/commands.zig`, `src/cli.zig` (help text), `README.md` (`dist/` table)
- Create: `dist/snapper/plugins/50-limen` (mode 755), `dist/dracut/limen.conf`, `testdata/sync/plugin-*.case`
- Test: `test/vm/selftest.sh` (shellcheck covers the new script)

Step 0 found, for snapper 0.13.1 on Void (to be written into the spec in Task 16):
- Every create, modify and delete calls each plugin three times per snapshot, in plugin-name order:
  `<op>-snapshot-pre`, `<op>-snapshot`, `<op>-snapshot-post`, with exactly `<action> / btrfs <N>`, one number per
  call; a range delete or a cleanup is one triple per snapshot. The type, description and pre-number are not
  in the arguments: limen reads `info.xml`.
- Through D-Bus (the normal case, also for uid 1000) `snapperd` runs the plugin as uid 0; with `--no-dbus` the
  snapper client does, also as root. Under `snapperd` the environment has no `PATH`, `HOME` or `USER`, the working
  directory is `/etc/sv/dbus`, the umask is 0027, stdin is `/dev/null`, stdout and stderr are pipes. The mount
  namespace is pid 1's: `/boot` and `/.snapshots` are mounted.
- snapper waits for the plugin (no timeout seen at 40 s). A non-zero exit makes the snapper command exit 1 with
  "Server-side plugin '…' failed." while the snapshot is still created or deleted; the plugin's own output
  never reaches the user (only `/var/log/snapper.log`), so limen's log is where its reason shows.
- At `create-snapshot-post` the `info.xml` has the description and the snapshot is already read-only; at
  `delete-snapshot-post` the snapshot is gone (an empty `/.snapshots/<N>` may remain); at
  `modify-snapshot-post` `info.xml` has the new description.
- `snapperd` serializes D-Bus calls, but a `--no-dbus` client runs alongside it: limen's lock covers that.

**Interfaces:**
- Produces: `cli.Command.snapper_plugin` and `snapshot_commands.snapperPlugin(ctx, args: []const []const u8) Exit`.
  `cli` passes the arguments after `snapper-plugin` through unparsed (as `kernel-hook` does).
- Behaviour (spec 9.2, resolved): with `subvolume` equal to `snapper_subvolume` and `fstype` `btrfs`,
  `create-snapshot-post N` → capture N, `delete-snapshot-post N` → drop N's record if any and sync,
  `modify-snapshot-post N` → sync; every other action, a non-number N, another subvolume or fstype, support not
  active, no snapshots pair, snapshot mode, no ESP or limine.conf, a skipped type and "already has an entry" → exit 0 with no
  output. Real failures (space, I/O, malformed record) → exit 1. Every run that took the lock logs a line with
  the command `snapper-plugin`. The "does not apply" checks run before the needs-root check, here and in
  `kernel-hook` (M1 carry-over).
- `dist/snapper/plugins/50-limen`:

  ```sh
  #!/bin/sh
  # Keeps limine's snapshot entries in sync with snapper.
  for limen in /usr/local/bin/limen /usr/bin/limen; do
    [ -x "$limen" ] && exec "$limen" snapper-plugin "$@"
  done
  exit 0
  ```

- `dist/dracut/limen.conf`: `add_dracutmodules+=" overlayfs "`.

- [ ] **Step 1: Write the failing tests**: cases `plugin-create-post` (captures), `plugin-create-pre-ignored`,
  `plugin-create-mid-ignored`, `plugin-delete-post` (drops the record, gc), `plugin-delete-post-no-record`
  (exit 0), `plugin-modify-post` (new description rendered), `plugin-other-subvolume`, `plugin-no-block` (exit 0), `plugin-skip-type`
  (exit 0, nothing changed), `plugin-snapshot-boot` (exit 0, nothing changed), `plugin-refused-reserve` (exit 1,
  log line with the reason). Each asserts that stdout and stderr hold nothing a user must see for exit 0.
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement**; add the two `dist/` files and their rows in the README's `dist/` table.
- [ ] **Step 4: Run** `zig build test` and `test/vm/selftest.sh` — Expected: PASS, `selftest: ok`.
- [ ] **Step 5: Release note and commit**: `changie new --kind Added --body "A snapper plugin (dist/snapper/plugins/50-limen) adds and removes snapshot entries as snapper creates, changes and deletes snapshots"`;
  `feat: snapper plugin`.

### Task 12: list shows snapshots

**Files:**
- Modify: `src/list.zig`, `src/commands.zig`, `src/cli.zig` (help text)

**Interfaces:**
- Produces: `list.Input` gains `booted: snapshots.Booted`, `store_bytes: u64`, `store_files: usize`,
  `snapshots: ?[]const ListedSnapshot` (null: support not active) with
  `ListedSnapshot = struct { num: u32, info: ?snapper.Info, entry_kernel: ?[]const u8, no_entry_reason: ?[]const u8 }`.
- Output (spec section 10): `booted   normal (kernel <ver>)` or `booted   snapshot <N> (kernel <ver>)`; the esp
  line gains `, store <size> in <n> files`; a `snapshots` section, newest first, columns aligned:
  `  <N>  <local date>  <type>  <description>   kernel <ver>` or `no entry` with a reason in parentheses when
  limen knows one (`no modules for any kernel on the ESP`, `skip_types`, `invalid info.xml`).

- [ ] **Step 1: Write the failing tests** reproducing the spec's example output exactly, a snapshot boot, and
  support inactive (no snapshots section).
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement**; `list` reads modules of each snapshot (`with_modules = true`) and takes no lock.
- [ ] **Step 4: Run** `zig build test` — Expected: PASS; update the VM scenarios that assert `booted   kernel`.
- [ ] **Step 5: Release note and commit**: `changie new --kind Added --body "limen list shows the snapshots, which of them have entries, and the store's size"`;
  `feat: list snapshots`.

### Task 13: init adds the snapshots pair

**Files:**
- Modify: `src/init.zig`, `src/commands.zig`, `docs/superpowers/specs/2026-12-08-limen-init-design.md`

**Interfaces:**
- Produces: `init.prepare` gains `add_snapshots: bool`; `init.Change.added_snapshots: bool`. When `init` adds the
  kernels pair and snapshot support is active, it adds `# BEGIN limen snapshots` and `# END limen snapshots`
  directly below it. A file that already has the kernels pair is set up as before: `init` never adds the
  snapshots pair on its own (no upgrade path; the README shows the two lines). In snapshot mode `init` refuses
  (exit 1): the running command line carries the snapshot's `rootflags` and overlay parameters.

- [ ] **Step 1: Write the failing tests**: a bare file + active support → both pairs, reported; a bare file +
  inactive → kernels pair only; a file with the kernels pair and no snapshots pair + active → "already set up",
  unchanged; snapshot boot → refusal.
- [ ] **Step 2: Run** `zig build test` — Expected: FAIL.
- [ ] **Step 3: Implement**; update the init design doc, and the VM expectations that change because the test
  image has `/.snapshots` on btrfs (`void_after_init` in `test/vm/void/lib.sh`, the `init` output in
  `first-use.sh`); run `just vm test void first-use` (the current image is enough).
- [ ] **Step 4: Run** `zig build test` — Expected: PASS.
- [ ] **Step 5: Commit** `feat: init adds the snapshots block`.

### Task 14: Acceptance: snapshot entries in the VM

**Files:**
- Modify: `test/vm/void/lib.sh`
- Create: `test/vm/void/scenarios/snapshot-entries.sh`, `test/vm/void/scenarios/snapshot-reserve.sh`

**Interfaces:**
- Produces in `test/vm/void/lib.sh`: `void_install_snapshot_support` (installs `dist/dracut/limen.conf`, the
  plugin from `dist/snapper/plugins/50-limen`, the kernel hook, runs `xbps-reconfigure -f linux6.18` so the
  initramfs has `overlayfs`, then `limen init`), `void_snapshot_entry <N>` (prints the entry's lines from limine.conf).

- [ ] **Step 1: Write `snapshot-entries.sh`**: `snapper -c root create -d test` → the plugin captured it
  (limine.conf has `//<N>  … test`, `/boot/limen/records/<N>` exists, two store files, the log line
  `snapper-plugin: captured <N>`); a second snapshot adds no store files; `snapper -c root delete <N>` removes
  its entry, and the store files once both are deleted.
- [ ] **Step 2: Write `snapshot-reserve.sh`**: with `reserve` set so that one capture fits but not two, the
  second capture prunes the first (`below the space reserve`) and `df` on `/boot` never drops below the reserve;
  with a reserve no capture fits, `snapper create` exits 1 with "Server-side plugin
  '/usr/lib/snapper/plugins/50-limen' failed.", the snapshot exists, `/var/log/limen.log` has the reason, and
  limine.conf is unchanged. Use snapper through D-Bus only: `snapperd` caches the snapshot list and goes stale
  after `--no-dbus` changes.
- [ ] **Step 3: Run** `just vm test void snapshot-entries snapshot-reserve` — Expected: `PASS` twice.
- [ ] **Step 4: Commit** `test: snapshot entries in the VM`.

### Task 15: Acceptance: booting a snapshot and a day of snapper

**Files:**
- Create: `test/vm/void/scenarios/snapshot-boot.sh`, `test/vm/void/scenarios/snapshot-day.sh`

- [ ] **Step 1: Write `snapshot-boot.sh`**: capture a snapshot, put `default_entry: <title> snapshots/<entry title>`
  (Limine entry path, CONFIG.md "default_entry") above limen's blocks, `vm_reboot`; then `/` is an `overlay` whose
  lower layer is `/@snapshots/<N>/snapshot` (`/proc/self/mountinfo`), proving Limine accepted the hash suffixes
  and the long lines; `limen sync` exits 1 naming the snapshot, `xbps-reconfigure -f linux6.18` succeeds with
  the hook's warning, `limen list` shows `booted   snapshot <N>`, and the ESP is unchanged (compare
  `find /boot -type f -exec b2sum {} +` before and after).
- [ ] **Step 2: Write `snapshot-day.sh`**: the target's setup (appendix 17.6: `skip_types = post`, pre/post pairs
  with `snapper create --command`, a few timeline snapshots, the number cleanup with `NUMBER_MIN_AGE=0` and a
  small `NUMBER_LIMIT` so that it deletes something) → the menu holds the expected
  entries, `post` snapshots have none, and `/var/log/limen.log` has no `error:` line.
- [ ] **Step 3: Run** `just vm test void` — Expected: every scenario `PASS`.
- [ ] **Step 4: Commit** `test: boot a snapshot and simulate a day of snapper`.

### Task 16: Documentation

**Files:**
- Modify: `README.md`, `docs/SPEC.md`, `dist/limen.conf` (if a comment needs it)

- [ ] **Step 1: README** (for outside users): a "Snapshot entries" section, optional (kernel entries work
  without snapper), opted into with the two marker lines — requirements (btrfs, snapper,
  dracut's `overlayfs` via `dist/dracut/limen.conf`, the plugin), what an entry boots (read-only snapshot, RAM
  overlay, changes lost at reboot), `capture`, `eliminate`, `max_entries`, `reserve`, `skip_types`; the
  `dist/` table gains the plugin and the dracut snippet; the commands table gains the new commands.
- [ ] **Step 2: SPEC**: a new appendix "Step 0: how snapper calls plugins (verified)" with Task 1's and
  Task 11's findings; section 9.2 resolved; section 6.2 makes the snapshots pair optional (the opt-in); this plan's decisions where they refine the spec; 9.4 no longer
  says the dracut and plugin files are future.
- [ ] **Step 3: Run** `just lint` — Expected: every hook passes.
- [ ] **Step 4: Commit** `docs: describe snapshot entries`.
