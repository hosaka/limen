# Secure Boot Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** limen keeps enrolled and signed Limine binaries enrolled and signed behind `secure_boot = yes`, boots the
installed kernels from hashed store copies with the switch on, and with the switch off refuses to break an enrolled or
signed binary.

**Architecture:** Pure code reads each Limine binary's state from its bytes (slot, certificate table) and plans what
every binary becomes for each limine.conf text a run writes (`src/enroll.zig`). The effects stay in `execute.zig`:
every new binary is staged, and signed through a `Signer` seam (sbctl in production, a fake in tests), before the run's
first change. The kernels block names store copies through the same `StoreCopy` path that captures use, and
`snapshots.plan` keeps them alive and counts them first in the space guard.

**Tech Stack:** Zig 0.17.1, std only. `std.process.run` for sbctl. Golden cases in `testdata/sync/`, the QEMU harness
in `test/vm/`.

**Spec:** `docs/superpowers/specs/2026-12-14-secure-boot-design.md`. Section numbers like "design §4" point there,
"SPEC §6.4" points to `docs/SPEC.md`.

## Global Constraints

- The switch is `secure_boot = yes | no` in `/etc/limen.conf`, default `no`.
- With the switch off and no binary enrolled or signed, nothing changes: entries, messages, log lines, ESP files, and
  no program is run. Every existing golden case passes unchanged at the end of every task.
- With the switch off, limen never runs sbctl.
- sbctl is the only program limen runs, only with the switch on, only to sign a Limine binary it rewrites whose copy
  on the ESP is signed, and never with `-s`.
- Enrolled means the 128 bytes after the first `++CONFIG_B2SUM_SIGNATURE++` are not all `0`. Signed means data
  directory entry 4 of the PE optional header has a non-zero size. A hex digit right after the 128 bytes is a wider
  slot.
- The enrolled hash is the lowercase hex BLAKE2b-512 of limine.conf's exact bytes, as `b2sum` prints it.
- Each binary and limine.conf keep their atomic replace and the FAT sync order of SPEC §6.3.
- Invariant 8: a second run with no change plans nothing. A current, enrolled and signed binary is not rewritten.
- No `Void|VOID|xbps|\bArch\b|pacman|CachyOS` under `src/`. sbctl is found by name.
- Tool output says "as root", never sudo.
- New pure code gets fuzz tests (`test "fuzz: ..."`, as `src/efi_binary.zig`'s existing one).
- Comments are minimal and say why. Docs and notes go easy on semicolons.
- Conventional Commits, one or more commits per task, never `--no-verify`. Commit signed by default. When signing
  fails with "No suitable card found" or "No OpenPGP card found", commit with `git -c commit.gpgsign=false commit`.
  Never touch git config.
- `zig build test` and `just lint` pass before every commit.
- The two release notes (`changie new`) are written in Task 11, as the feature only ships whole. This branch is not
  merged before Task 11.

## Review Focus

1. **Signed binaries that are not Limine.** A dual-boot ESP holds Microsoft's signed `bootmgfw.efi` and others. They
   must never be enrolled, signed, refused for or warned about, with the switch on or off. Test: Task 4 and Task 5
   golden cases with a signed `other` binary beside the Limine one.
2. **sbctl failing on the second of two binaries.** Nothing is renamed, no temporary file is left in either EFI
   directory, and the message says nothing was changed. Test: Task 5 golden case `secure-boot-signing-fails-second`.
3. **`--dry-run` with the switch on.** It names what it would enroll and sign, runs no signer and stages no file.
   Test: Task 5 golden case `secure-boot-dry-run` without a `signer` section, so any signer call fails the case.
4. **Hooks with `PATH` unset.** The kernel hook and the snapper plugin may run with an empty or unset `PATH`. sbctl is
   still found in the fixed directories. Test: Task 5 unit test `findSbctl falls back to the usual directories without
   PATH`.
5. **A limine.conf without a final newline, or hand-edited oddly.** The enrolled hash is of the exact bytes limen
   writes, not a normalized text. Test: Task 3 unit test `the slot gets the digest of the exact text`, and Task 5
   golden case `secure-boot-hand-edit` whose limine.conf has no final newline outside limen's blocks.

---

### Task 1: Read a PE image's slot and signature

**Files:**
- Modify: `src/efi_binary.zig`
- Modify: `src/test_support.zig` (`peImage`, new `peImageWith`, `fakeSign`)
- Modify: `src/store.zig` (make the digest of bytes public)
- Test: `src/efi_binary.zig`

**Interfaces:**
- Consumes: `efi_binary.marker`, `efi_binary.limineMachine`, `record.Digest`, `store.Blake2b512`.
- Produces:
  - `efi_binary.slot_len = 128`
  - `efi_binary.Slot = union(enum) { none, plain: usize, enrolled: usize, wider: struct { at: usize, enrolled: bool } }`,
    the `usize` being the offset of the 128 bytes
  - `efi_binary.readSlot(bytes: []const u8) Slot`
  - `efi_binary.slotText(bytes: []const u8, at: usize) *const [slot_len]u8`
  - `efi_binary.withSlot(arena: Allocator, bytes: []const u8, at: usize, digest: *const record.Digest) Allocator.Error![]u8`
  - `efi_binary.CertificateTable = struct { entry_at: usize, checksum_at: usize, offset: u32, size: u32 }`
  - `efi_binary.certificateTable(bytes: []const u8) ?CertificateTable`, null when the optional header or entry 4 is
    missing or out of range
  - `efi_binary.isSigned(bytes: []const u8) bool`
  - `efi_binary.unsignedImage(arena: Allocator, bytes: []const u8) Allocator.Error![]u8`
  - `efi_binary.sameIgnoringSignature(installed: []const u8, wanted: []const u8) bool`
  - `store.digestBytes(bytes: []const u8) record.Digest`
  - `test_support.PeOptions = struct { limine: bool, slot: TestSlot = .plain, signed: bool = false }` with
    `TestSlot = union(enum) { plain, enrolled: []const u8, wider_plain, wider_enrolled: []const u8 }`, where the
    string is the limine.conf text whose digest goes in the slot
  - `test_support.peImageWith(arena, machine: u16, tag: []const u8, options: PeOptions) Allocator.Error![]u8`
  - `test_support.fakeSign(arena, bytes: []const u8) Allocator.Error![]u8`, deterministic

PE layout the code reads (all little endian): `e_lfanew` u32 at 0x3C. At `pe`: `PE\0\0`, machine u16 at pe+4,
`SizeOfOptionalHeader` u16 at pe+20, optional header at `opt = pe+24`. Magic u16 at opt: 0x10b (PE32) or 0x20b (PE32+).
`CheckSum` u32 at opt+64. Data directories at opt+96 (PE32) or opt+112 (PE32+), 8 bytes each, entry 4 at +32:
`VirtualAddress` u32 (a file offset for this entry) and `Size` u32. Every read is bounds-checked against both the file
and `SizeOfOptionalHeader`.

- [ ] **Step 1: Give the test images a real optional header.** `peImage(arena, machine, limine, tag)` keeps its
  signature and calls `peImageWith(arena, machine, tag, .{ .limine = limine })`. `peImageWith` writes a PE32+ header
  with `SizeOfOptionalHeader` 240, 16 data directories and a zero checksum, then the tag, then, for a Limine image, the
  marker followed by the 128 slot bytes (all `0`, or the hex digest of the given text) and a NUL. A wider slot writes
  256 characters. `signed` returns `fakeSign` of the result. `fakeSign` pads with zeros to a multiple of 8, appends
  the bytes `FAKESIG\x00` as the certificate table, sets entry 4 to that offset and size 8, and writes the checksum
  field as `0xC0FFEE00`, so that a comparison that does not ignore the checksum fails. Existing tests and golden cases
  keep passing, as they compare images built the same way.

- [ ] **Step 2: Write the failing tests** in `src/efi_binary.zig`:

```zig
test "a plain Limine image has an unenrolled slot and no signature" // readSlot is .plain, isSigned is false
test "an enrolled slot holds the digest of the enrolled text"       // slotText == store.digestBytes("conf\n")
test "a hex digit after the slot makes it wider"                     // .wider for both wider_plain and wider_enrolled
test "a non-Limine image has no slot"                                // readSlot is .none
test "withSlot changes only the 128 slot bytes"                      // diff of input and output is exactly that range
test "a signed image has a certificate table"                        // isSigned(fakeSign(x)), offset and size as written
test "no certificate table when entry 4 lies past the optional header or the table past the file"
test "unsignedImage drops the table and zeroes entry 4"              // unsignedImage(fakeSign(x)) is x padded to 8, entry 4 zero
test "the comparison ignores signature, padding and checksum"        // sameIgnoringSignature(fakeSign(x), x)
test "the comparison sees a different package and a different slot"  // false for tag "old" vs "new", and for another slot digest
test "the comparison keeps trailing bytes that are not padding"      // x ++ "\x01" vs x is false
test "fuzz: slot and certificate table reading"                      // never panics, any table found lies inside the file
test "fuzz: signature-blind comparison"                              // sameIgnoringSignature(fakeSign(x), x) for any PE x the fuzzer builds
```

- [ ] **Step 3: Run `zig build test`.** Expected: compile errors naming the missing functions.

- [ ] **Step 4: Implement the functions.** `readSlot` takes the first marker. `sameIgnoringSignature(installed,
  wanted)` takes `a` = `installed` cut at its certificate table (whole when unsigned) and `b` = `wanted`, which is
  unsigned. It is true when `a.len >= b.len`, `a.len - b.len < 8`, `a[b.len..]` is all zero, and `a[0..b.len]` equals
  `b` outside the 4 checksum bytes and the 8 bytes of entry 4, both located through `b`'s header. `unsignedImage`
  returns the bytes up to the table with entry 4 zeroed, and a copy of the input when unsigned. `store.digestBytes`
  hashes in memory with the same hex form as `hashFile`.

- [ ] **Step 5: Run `zig build test` and `zig build fuzz`.** Expected: all pass.

- [ ] **Step 6: Commit** `feat: read the config hash slot and the signature of a Limine binary`.

### Task 2: Read every Limine binary on the ESP

**Files:**
- Modify: `src/esp.zig` (Limine's own limine.conf search)
- Modify: `src/plan.zig` (`LimineBinary`, `EfiBinary.signed`)
- Modify: `src/state.zig` (`readLimineBinaries`, `readEfiBinaries` reuses it)
- Test: `src/esp.zig`, `src/state.zig`

**Interfaces:**
- Consumes: Task 1's `readSlot`, `isSigned`, `limineMachine`.
- Produces:
  - `esp.limine_conf_search = [_][]const u8{ "boot/limine/limine.conf", "boot/limine.conf", "limine/limine.conf", "limine.conf" }`,
    tried after `<binary's directory>/limine.conf`
  - `esp.limineReads(io: Io, arena: Allocator, esp: Dir, binary_path: []const u8) !?[]const u8`: the ESP path of the
    first existing file in Limine's order, or null
  - `esp.sameEspPath(a: []const u8, b: []const u8) bool`: ASCII case-insensitive, as FAT is
  - `plan.LimineBinary = struct { path: []const u8, bytes: []const u8, machine: u16, slot: efi_binary.Slot, signed: bool, reads: ?[]const u8 }`
  - `plan.EfiBinary` gains `signed: bool = false` and `enrolled: bool = false`
  - `state.LimineRead = struct { binaries: []const plan.LimineBinary, unreadable: []const plan.Unreadable }`
  - `state.readLimineBinaries(io, arena, target: Target, conf: Conf, from_device: bool, failure: *ReadFailure) !LimineRead`
  - `state.readEfiBinaries` keeps its signature and `EfiRead`, and pairs the binaries of a `LimineRead` instead of
    reading the candidates again. It gains a `limine: LimineRead` parameter in place of its own read.

- [ ] **Step 1: Write the failing tests.**

```zig
// esp.zig
test "Limine reads limine.conf next to its binary first"            // EFI/limine/BOOTX64.EFI with EFI/limine/limine.conf and limine.conf -> "EFI/limine/limine.conf"
test "Limine falls back to the ESP root"                             // EFI/BOOT/BOOTX64.EFI with only limine.conf -> "limine.conf"
test "Limine tries boot/limine before the root"                      // boot/limine/limine.conf and limine.conf -> "boot/limine/limine.conf"
test "no limine.conf anywhere gives null"
test "ESP paths compare without case"                                // sameEspPath("EFI/Limine/limine.conf", "efi/limine/LIMINE.CONF")
// state.zig
test "every Limine binary is read, with or without a packaged one"   // an aa64 binary with only an x64 package is in LimineRead
test "a signed enrolled binary is read as such"                      // slot .enrolled, signed true, reads set
test "binaries that are not Limine are left out"                     // a signed "other" image is not in LimineRead
test "readEfiBinaries marks a signed or enrolled pair"               // EfiBinary.signed / .enrolled from the installed bytes
```

- [ ] **Step 2: Run `zig build test`.** Expected: compile errors.

- [ ] **Step 3: Implement.** `readLimineBinaries` walks the candidates with `findCandidates`, keeps the files for which
  `limineMachine` is non-null, and fills `slot`, `signed` and `reads`. `readSyncInputFor` reads it once and passes it
  to `readEfiBinaries` when `update_efi` is set, so the files are read once per run. Its `unreadable` list is reported
  only where today's is (the `update_efi` path), so no new warning appears on any system. The verify path
  (`from_device = true`) does the same.

- [ ] **Step 4: Run `zig build test`.** Expected: all pass, every golden case unchanged.

- [ ] **Step 5: Commit** `refactor: read every Limine binary's slot, signature and limine.conf`.

### Task 3: The switch and the binaries planner

**Files:**
- Modify: `src/config.zig`, `dist/limen.conf`
- Create: `src/enroll.zig`
- Test: `src/config.zig`, `src/enroll.zig`

**Interfaces:**
- Consumes: `plan.LimineBinary`, `plan.EfiBinary`, `esp.sameEspPath`, Task 1's functions, `store.digestBytes`.
- Produces:
  - `Config.secure_boot: bool = false`
  - `enroll.Input = struct { secure_boot: bool, limine: []const plan.LimineBinary, updates: []const plan.EfiBinary, conf_path: []const u8, current_conf: []const u8, interim_conf: ?[]const u8, final_conf: ?[]const u8 }`.
    `updates` holds the pairs that SPEC §6.4 updates today (empty with `update_efi = no` or outside a normal boot),
    `interim_conf` and `final_conf` are null for a text the run does not write.
  - `enroll.Write = struct { path: []const u8, bytes: []const u8, sign: bool, source: ?[]const u8, enrolled: bool }`.
    `bytes` is unsigned, `source` is the packaged file when the content comes from it.
  - `enroll.Kept = struct { path: []const u8, source: []const u8, reason: enum { signed, enrolled } }`
  - `enroll.Foreign = struct { path: []const u8, reads: ?[]const u8 }`
  - `enroll.Planned = struct { efi_updates: []const plan.EfiBinary = &.{}, interim: []const Write = &.{}, final: []const Write = &.{}, kept: []const Kept = &.{}, foreign: []const Foreign = &.{} }`
  - `enroll.Refusal = union(enum) { enrolled: []const u8, wider_slot: []const u8 }`, each the binary's ESP path
  - `enroll.Outcome = union(enum) { ok: Planned, refused: Refusal }`
  - `enroll.plan(arena: Allocator, input: Input) Allocator.Error!Outcome`

Rules (design §1 to §4):

- A binary "reads limen's limine.conf" when `reads` is non-null and `sameEspPath(reads, conf_path)`.
- **Switch off.** `efi_updates` is `updates` without the pairs that are signed or enrolled, which go to `kept`
  (`signed` wins when both). With `interim_conf` or `final_conf` set and any binary enrolled and reading limen's
  limine.conf, the outcome is `.refused = .{ .enrolled = <first such path> }`. Nothing else, so a plain ESP gives
  `efi_updates == updates` and nothing more. My call beyond the design: an enrolled binary is kept too, as replacing
  it with the plain package would drop the user's enrollment.
- **Switch on.** `efi_updates` is empty. For each binary in `limine`, the content is the paired package's bytes when
  `updates` has its path, otherwise `unsignedImage` of its own bytes. Then per phase: when it is enrolled and reads
  limen's limine.conf, the slot gets `digestBytes` of that phase's text (the interim text for `interim`, the final text
  for `final`, the current text where a phase writes none). A binary goes in a phase when its content or slot differ
  from what is on the ESP before that phase (`sameIgnoringSignature`), with `sign` set when the ESP copy is signed. An
  enrolled binary that reads another file goes to `foreign` and its slot stays. An enrolled binary with a wider slot
  that would be written refuses with `.wider_slot`. A plain binary with a wider slot is handled like any plain one.

- [ ] **Step 1: Write the failing tests.**

```zig
// config.zig: secure_boot parses yes and no, rejects "maybe" with "expected yes or no", defaults to false,
// and the dist/limen.conf round-trip test still matches the defaults.
// enroll.zig
test "switch off: a plain ESP passes the updates through and nothing else"  // Planned{ .efi_updates = updates } exactly
test "switch off: a signed binary is kept with its source"                  // kept[0].reason == .signed, not in efi_updates
test "switch off: an enrolled binary is kept"                               // kept[0].reason == .enrolled
test "switch off: an enrolled binary refuses a limine.conf write"           // .refused.enrolled == path
test "switch off: no limine.conf write, no refusal"                         // final_conf and interim_conf null -> .ok
test "switch off: an enrolled binary reading another file does not refuse"
test "switch on: a changed limine.conf re-enrolls and signs"                // final[0].sign, slot digest of final_conf
test "switch on: nothing changed, nothing written"                          // final and interim empty for a current signed enrolled binary
test "switch on: a package update keeps the slot and the signature"         // bytes = package with slot, sign true, source set
test "switch on: a plain fallback beside an enrolled main stays plain"      // only the main is written
test "switch on: an enrolled binary reading another file is foreign"        // foreign[0].reads
test "switch on: a wider enrolled slot refuses a rewrite"                   // .refused.wider_slot
test "switch on: without updates, enrolled binaries are enrolled from their own bytes" // update_efi = no, snapshot boot
test "switch on: two phases enroll for each text"                           // interim slot = digest(interim), final slot = digest(final)
test "the slot gets the digest of the exact text"                           // final_conf without a final newline
test "fuzz: binaries planner"  // switch off never yields interim or final writes, and a plain ESP gives efi_updates == updates
```

- [ ] **Step 2: Run `zig build test`.** Expected: compile errors.

- [ ] **Step 3: Implement** `Config.secure_boot` (a copy of the `update_efi` arm) and `enroll.plan`. In
  `dist/limen.conf`, after `efi_dir`:

```
# Keep enrolled and signed Limine binaries enrolled and signed, signing with sbctl, and boot the installed kernels
# from hashed copies in limen's store (yes or no). See the README's Secure Boot section.
# secure_boot = no
```

- [ ] **Step 4: Run `zig build test` and `zig build fuzz`.** Expected: all pass.

- [ ] **Step 5: Commit** `feat: plan what each Limine binary becomes for a limine.conf write`.

### Task 4: With the switch off, refuse to break an enrolled or signed binary

**Files:**
- Modify: `src/plan.zig` (`SyncInput`, `Plan`, `Problem`, `planSync`)
- Modify: `src/state.zig` (`readSyncInputFor` fills the new fields)
- Modify: `src/restore.zig` (`KernelsInput`, `planKernels`), the restore and rollback readers that build it
- Modify: `src/init_command.zig` (calls `enroll.plan` before writing)
- Modify: `src/report.zig` (warnings, refusal text)
- Modify: `src/sync_cases_test.zig` (efi line flags)
- Create: `testdata/sync/secure-boot-off-*.case`
- Modify: `docs/SPEC.md` §6.3, §6.4, §11

**Interfaces:**
- Consumes: `enroll.plan` and its types, `state.readLimineBinaries`.
- Produces:
  - `SyncInput` gains `secure_boot: bool = false`, `limine: []const LimineBinary = &.{}`, `conf_path: []const u8 = ""`
  - `Plan` gains `binaries: enroll.Planned = .{}`. `Plan.efi_updates` is set from `binaries.efi_updates`.
  - `Problem` gains `binaries: enroll.Refusal`
  - `restore.KernelsInput` gains `secure_boot: bool`, `limine: []const plan.LimineBinary`, `conf_path: []const u8`
  - `report.warnKept(w: *Io.Writer, target: state.Target, kept: []const enroll.Kept) void`
  - `report.describeRefusal` handles `.binaries`

Exact text:

```
limen: warning: /boot/EFI/limine/limine_x64.efi is signed, so it was not updated from /usr/share/limine/BOOTX64.EFI, set secure_boot = yes in /etc/limen.conf to have limen sign it
limen: warning: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled, so it was not updated from /usr/share/limine/BOOTX64.EFI, set secure_boot = yes in /etc/limen.conf to have limen enroll it again
limen: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled, which this change would break, set secure_boot = yes in /etc/limen.conf, nothing was changed
```

The config path in these messages is `/etc/limen.conf` under `--root` too, as other messages name it.

- [ ] **Step 1: Extend the golden runner's efi lines.** The line becomes `<x64|ia32|aa64> <limine|other> <tag>` plus
  any of `enrolled input` (digest of the case's `limine.conf` section), `enrolled expected` (of the `expected`
  section), `enrolled stale` (of the text `stale\n`), `wider`, `signed`. It builds the image with `peImageWith`. The
  header comment at the top of `sync_cases_test.zig` documents the words.

- [ ] **Step 2: Write the failing golden cases** (each with the full input of a plain sync case such as
  `efi-update.case`, plus the line named):
  - `secure-boot-off-signed-not-updated`: `x64 limine old signed`, packaged `x64 limine new`. stderr is the first
    warning, `expected efi` keeps `x64 limine old signed`, the kernels block is written, exit 0.
  - `secure-boot-off-enrolled-not-updated`: `x64 limine old enrolled input`, limine.conf already current. stderr is
    the second warning, nothing written.
  - `secure-boot-off-enrolled-blocks-write`: `x64 limine new enrolled input`, a stale kernels block. `error` is the
    refusal, `expected` absent, so nothing changes, and the log line ends `error: ...`.
  - `secure-boot-off-enrolled-no-write`: as above with a current block: exit 0, stdout as a no-op sync.
  - `secure-boot-off-enrolled-elsewhere`: the enrolled binary at `EFI/other/BOOTX64.EFI` with only limen's
    `EFI/limine/limine.conf` and a `EFI/other/limine.conf` file: the write goes ahead.
  - `secure-boot-off-windows-untouched`: `EFI/Microsoft/Boot/bootmgfw.efi` as `x64 other ms signed` beside a plain
    Limine binary and a package update: output identical to `efi-update.case`.
  - `secure-boot-off-init-refused`: `command` `init` on an un-initialized limine.conf with an enrolled binary: the
    refusal, nothing changed.
  - `secure-boot-off-plugin-refused`: the snapper plugin capturing with an enrolled binary: exit 0, log line holds
    the refusal, as other plugin refusals do.
  - `secure-boot-off-rollback-refused`: `rollback --undo` in a case whose undo rewrites the kernels block, with an
    enrolled binary: the refusal, nothing changed.

- [ ] **Step 3: Run `zig build test`.** Expected: the new cases fail, all others pass.

- [ ] **Step 4: Implement.** `readSyncInputFor` sets `secure_boot`, `limine` and `conf_path = conf.esp_path`.
  `planSync` calls `enroll.plan` once its texts are known (`interim_conf`, `new_conf`), with `updates = input.efi`,
  and returns `.binaries` for a refusal. `planKernels` passes the same fields, with `updates` empty. `initLocked`
  reads the binaries and calls `enroll.plan` with `final_conf = change.new_text` before the dry-run branch, so a
  dry run reports the refusal too. The kept warnings print where `warnEfiDir` prints (`printInputWarnings`).
  `Plan.binaries.interim` and `.final` are planned here but executed from Task 5 on, and no case sets the switch
  before then.

- [ ] **Step 5: Run `zig build test`.** Expected: all pass, and `git diff --stat testdata/` lists only new files.

- [ ] **Step 6: SPEC.** §6.4 gets a "Signed and enrolled binaries" paragraph with both refusals and the three
  messages. §6.3 says a write is refused while an enrolled binary reads limine.conf. §11 lists `secure_boot`.

- [ ] **Step 7: Commit** `feat: refuse to break an enrolled or signed Limine binary`.

### Task 5: With the switch on, enroll and sign

**Files:**
- Create: `src/sign.zig`
- Modify: `src/context.zig` (`signer`, `path_env`), `src/main.zig` (sets `path_env`)
- Modify: `src/store.zig` (`stageBytes`)
- Modify: `src/execute.zig` (`Prepared`, `prepareBinaries`, publishing per phase)
- Modify: `src/report.zig`, `src/init_command.zig`, `src/rollback_command.zig`, `src/restore_command.zig`
- Modify: `src/sync_cases_test.zig` (`signer` section)
- Create: `testdata/sync/secure-boot-*.case`
- Modify: `docs/SPEC.md` goal 4, §6.3, §6.4, §9, §12.1 invariants 7 and 9

**Interfaces:**
- Consumes: `enroll.Write`, `Plan.binaries`, Task 1's `isSigned` and `sameIgnoringSignature`.
- Produces:
  - `sign.Request = struct { io: Io, arena: Allocator, root: Dir, root_path: []const u8, path_env: ?[]const u8, bytes: []const u8 }`
  - `sign.Signed = union(enum) { ok: []const u8, failed: []const u8 }`, `failed` holding the text for the message
  - `sign.Signer = struct { context: ?*anyopaque = null, signFn: *const fn (context: ?*anyopaque, request: Request) Allocator.Error!Signed = sbctl }`
  - `sign.sbctl(context: ?*anyopaque, request: Request) Allocator.Error!Signed`
  - `sign.findSbctl(io: Io, arena: Allocator, root: Dir, path_env: ?[]const u8) Allocator.Error!?[]const u8`
  - `sign.fallback_dirs = [_][]const u8{ "/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin" }`
  - `Context.signer: sign.Signer = .{}`, `Context.path_env: ?[]const u8 = null`
  - `store.stageBytes(io: Io, dir: Dir, dest_name: []const u8, bytes: []const u8) !store.Staged`
  - `execute.Prepared = struct { interim: []store.Staged, final: []store.Staged, pub fn discard(self: *Prepared, io: Io) void }`
  - `execute.prepareBinaries(io, arena, target: state.Target, p: plan.Plan, signer: sign.Signer, path_env: ?[]const u8, failure: *Failure) error{Failed}!Prepared`
  - `execute.execute(io, arena, target, conf, p, prepared: *Prepared, failure)`: the new parameter

sbctl (design §8): `findSbctl` tries each absolute entry of `PATH`, then `fallback_dirs` when `PATH` is unset or
empty, checking `<dir>/sbctl` under `root`. `sbctl` writes `request.bytes` to `run/limen-sign/unsigned.efi` under
`root` (the directory removed and created again, mode 0700), runs
`<sbctl> sign -o <root_path>/run/limen-sign/signed.efi <root_path>/run/limen-sign/unsigned.efi` with
`std.process.run`, a 60 second timeout and 64 KiB output limits, reads `signed.efi` back and removes the directory.
A missing sbctl gives `.failed = "sbctl was not found"`. A non-zero exit gives the last non-empty line of stderr, or of
stdout when stderr is empty.

`prepareBinaries` builds each `Request` with `root = target.root` and `root_path = target.root_display`, which is
empty whenever signing is allowed. It runs before a command's first change. For each write of both phases it signs
when `sign` is set, checks the result with `isSigned` and `sameIgnoringSignature(result, write.bytes)`, and stages it
with `stageBytes` in the binary's directory. Any failure discards everything staged and fails with nothing changed. With `--root`
(`target.root_display` non-empty) a write that needs signing fails before calling the signer. `execute` publishes the
interim set before the interim limine.conf and the final set before the final one, with `store.publish`. With no
writes, `Prepared` is empty and costs nothing.

Callers: `report.finish` prepares after its dry-run branch and before `execute`. `initLocked` the same.
`rollback_command` prepares in `carryOut`, `carryOutUndo` and `carryOutFinish` before their first change (before
`stageRestores` and the subvolume exchange). `restore_command` before `restoreFiles`.

Exact text:

```
limen: enrolled limine.conf in /boot/EFI/limine/limine_x64.efi and signed it
limen: enrolled limine.conf in /boot/EFI/limine/limine_x64.efi
limen: updated /boot/EFI/limine/limine_x64.efi from /usr/share/limine/BOOTX64.EFI, enrolled limine.conf and signed it
limen: updated /boot/EFI/limine/limine_x64.efi from /usr/share/limine/BOOTX64.EFI and signed it
limen: warning: Limine started from /boot/EFI/other/BOOTX64.EFI reads /boot/EFI/other/limine.conf, so its enrolled hash was left as it is
limen: warning: Limine started from /boot/EFI/other/BOOTX64.EFI finds no limine.conf, so its enrolled hash was left as it is
limen: could not sign /boot/EFI/limine/limine_x64.efi with sbctl: <text>, nothing was changed
limen: sbctl's copy of /boot/EFI/limine/limine_x64.efi is not a signed copy of it, nothing was changed
limen: could not sign /boot/EFI/limine/limine_x64.efi: signing uses the running system's keys, run limen inside the system instead of with --root, nothing was changed
```

A dry run prints the same lines with `would enroll ... and sign it`, `would update ... , enroll limine.conf and sign
it`. A binary written in both phases is reported once, with the final verbs. The log line's `{d} EFI updated` counts
distinct binaries written, so its format does not change.

- [ ] **Step 1: Write the failing unit tests** in `src/sign.zig`:

```zig
test "findSbctl takes the first PATH entry that holds sbctl"
test "findSbctl falls back to the usual directories without PATH"   // path_env null and "" with usr/bin/sbctl under root
test "findSbctl skips relative PATH entries"
test "sbctl signs through a temporary directory and reads the copy back" // a stub script under the tmp root appends "SIG"
test "sbctl failure gives its last error line"                          // stub prints two stderr lines, exits 1
test "no sbctl gives sbctl was not found"
```

The stub is a shell script written into the test's tmp root and made executable, `root_path` the tmp dir's real path.

- [ ] **Step 2: Add the runner's `signer` section.** Each line answers one signing call in order: `ok` (returns
  `test_support.fakeSign` of the bytes) or `fail <text>`. A call with no line left returns `.failed = "unexpected
  signing"`, so a case without the section fails on any signing.

- [ ] **Step 3: Write the failing golden cases** (`config` holds `secure_boot = yes`):
  - `secure-boot-enroll-after-change`: `x64 limine new enrolled input signed`, stale block, `signer` `ok`. `expected
    efi` is `x64 limine new enrolled expected signed`, stdout has `enrolled limine.conf in ... and signed it`.
  - `secure-boot-current`: binary `enrolled input signed`, block current, no `signer`: stdout of a no-op sync.
  - `secure-boot-package-update`: `x64 limine old enrolled input signed`, packaged `x64 limine new`: `expected efi`
    `x64 limine new enrolled expected signed`, the `updated ... enrolled limine.conf and signed it` line.
  - `secure-boot-plain-fallback`: `EFI/BOOT/BOOTX64.EFI` plain beside an enrolled `EFI/limine/limine_x64.efi` with
    limine.conf at the root: the fallback keeps `x64 limine new`.
  - `secure-boot-foreign`: an enrolled `EFI/other/BOOTX64.EFI` reading `EFI/other/limine.conf`: the warning, kept.
  - `secure-boot-signing-fails`: `signer` `fail key not found`: the error line, nothing changed, `remaining` shows no
    temporary file.
  - `secure-boot-signing-fails-second`: two signed enrolled binaries, `signer` `ok` then `fail key not found`: as
    above, and `absent`/`remaining` show no temporary in either EFI directory.
  - `secure-boot-wider-slot`: `enrolled input wider signed`, stale block: the wider-slot refusal (Task 3's
    `.wider_slot`), worded `limen: <path> has a limine.conf hash slot this limen does not support yet, nothing was changed`.
  - `secure-boot-update-efi-no`: `update_efi = no` too, stale block: enrolled again from its own bytes.
  - `secure-boot-dry-run`: `command` `sync --dry-run`, no `signer`: the `would` lines, nothing changed.
  - `secure-boot-root-refuses-signing`: `command` `--root <the case root> sync` with a signed enrolled binary: the
    `--root` refusal.
  - `secure-boot-plain-esp`: switch on, a plain binary and a package update, no `signer`: today's output of
    `efi-update.case`, so no signer runs. Task 6 changes its expected kernels block to the store form.
  - `secure-boot-two-phase`: a case shaped like the existing two-phase capture case, with an enrolled signed binary:
    `expected efi` holds the final enrollment, and the log is as for that case.
  - `secure-boot-hand-edit`: limine.conf without a final newline after a hand-edited line outside the blocks, block
    stale: the enrolled digest is of the exact written bytes.
  - `secure-boot-init`: `command` `init` with an enrolled signed binary: enrolled for the new text.
  - `secure-boot-windows-untouched`: as Task 4's, with the switch on.

- [ ] **Step 4: Run `zig build test`.** Expected: the new tests fail.

- [ ] **Step 5: Implement.** `main.zig` sets `.path_env = init.environ_map.get("PATH")`. The golden runner sets
  `.signer` to its fake. `commands.runSync` and other test constructors keep the default, which no plain test reaches.

- [ ] **Step 6: Run `zig build test`, `zig build fuzz` and `just lint`.** Expected: all pass.

- [ ] **Step 7: SPEC.** Goal 4 and invariant 7 name sbctl as the one exception, with the switch on. Invariant 9 adds
  the temporary signing directory `/run/limen-sign`. §6.4 describes the state per binary, the comparison and the
  `update_efi = no` exception. §6.3 the order per phase. §9 says the hooks and the plugin may run sbctl.

- [ ] **Step 8: Commit** `feat: keep enrolled and signed Limine binaries enrolled and signed`.

### Task 6: With the switch on, boot the installed kernels from store copies

**Files:**
- Modify: `src/kernels.zig` (store paths, `storeNames`)
- Modify: `src/plan.zig` (`KernelStore`, copies, deletes, the space check outside an active snapshots block)
- Modify: `src/snapshots.zig` (`Input.kernel_names`, `Input.kernel_new`, the refusal)
- Modify: `src/state.zig` (`readKernelStore`), `src/commands.zig`, `src/snapshot_commands.zig`
- Modify: `src/execute.zig` (`deleteOldKernelCopies` after the final limine.conf)
- Modify: `src/report.zig` (refusal text)
- Create: `testdata/sync/secure-boot-kernels-*.case`
- Modify: `docs/SPEC.md` §7, §8.5, §12.1 invariant 4

**Interfaces:**
- Consumes: `store.listStore`, `store.hashFile`, `store.readRecords`, `rollback_marker.digests`, `reserve.bytes`,
  `layout.largestFiles`, `esp.space`, `Context.space_override`.
- Produces:
  - `kernels.KernelDigests = struct { vmlinuz: record.Digest, initramfs: ?record.Digest }`
  - `kernels.renderEntries(w, title, macro_name, kernels: []const layout.Kernel, digests: ?[]const KernelDigests)`,
    the store form `path: boot():/limen/store/<32 hex>#<128 hex>` when `digests` is set
  - `kernels.storeNames(arena, block: []const u8) Allocator.Error![]const []const u8`: the 32-hex names of the
    `path:` and `module_path:` lines naming `boot():/limen/store/`, deduplicated
  - `plan.NamedDigest = struct { name: []const u8, digest: record.Digest, size: u64 }`
  - `plan.KernelStore = struct { files: []const NamedDigest, store: []const store.StoreFile, referenced: []const []const u8, free: u64, reserve: u64 }`,
    `files` the digest of every vmlinuz and initramfs in the ESP root, `referenced` the store names a record or the
    rollback marker uses
  - `SyncInput.kernel_store: ?KernelStore = null`
  - `Plan.kernel_store_deletes: []const []const u8 = &.{}`
  - `Problem` gains `kernel_copies_refused: struct { missing: u64 }`
  - `snapshots.Input` gains `kernel_names: []const []const u8 = &.{}` and `kernel_new: []const NewFile = &.{}`.
    `snapshots.Outcome` gains `kernel_copies_refused: struct { missing: u64 }`.
  - `state.readKernelStore(io, arena, target: Target, discovery: layout.Discovery, config: Config, space_override: ?esp.Space, failure: *ReadFailure) !plan.KernelStore`

Rules (design §6):

- With `kernel_store` set and the switch on, the block renders store paths, and each file whose name is not in
  `kernel_store.store` with the same size becomes a `StoreCopy` (source the ESP-root name), deduplicated with the
  captures' copies.
- The names to keep are the new block's names plus the current block's (`storeNames` of the current kernels block).
  `snapshots.plan` treats them as referenced, so no phase of the run deletes a file the limine.conf on the ESP names.
- `Plan.kernel_store_deletes` is the current block's names minus the new block's, minus `referenced`, minus the kept
  records' names. They are deleted after the final limine.conf, in both execute paths, then the store directory is
  synced. They do not count as freed space.
- Space, with an active snapshots block: before its prune loop, `snapshots.plan` checks that the kernel copies fit
  with every snapshot entry pruned: `free + sizes of the store files that neither kernel_names nor the marker
  reference - kernel_new bytes >= reserve`, or `.kernel_copies_refused = .{ .missing = reserve - available }`. The
  loop then counts `kernel_new` in `newBytes`. Without an active block, `planSync` checks `free - new kernel copy bytes >= reserve` itself.
- With the switch off and a current block naming store files (switching off), the block renders ESP-root paths again,
  and `kernel_store_deletes` deletes the copies nothing else names. `readKernelStore` runs when the switch is on or
  the current block names store files, so a plain system reads nothing new.

Exact text:

```
limen: the store copies of the installed kernels need 42 MiB more free space on /boot than the reserve leaves, nothing was changed
```

- [ ] **Step 1: Write the failing tests.** Unit tests in `src/kernels.zig` (`storeNames` of a block, of a block
  with ESP-root paths, `test "fuzz: kernel block store names"`) and `src/snapshots.zig` (kernel names are kept, the
  kernel copies refusal, kernel copies counted once with a capture of the same kernel). Golden cases:
  - `secure-boot-kernels-first-sync`: switch on, empty store: two kernels, the block names store copies, `remaining`
    lists four store files, the store files' `expected` contents match the ESP-root files.
  - `secure-boot-kernels-current`: the copies already in the store and named: no-op.
  - `secure-boot-kernels-initramfs-rebuilt`: the initramfs in the ESP root changed: one new copy, the block names it,
    the old copy is deleted after the write.
  - `secure-boot-kernels-shared-with-snapshot`: a record references the current copies: nothing is copied, and a
    rebuilt initramfs does not delete the old copy the record names.
  - `secure-boot-kernels-prune-first`: space for the kernel copies only after pruning snapshot entries: the oldest
    entries drop, the kernel copies land.
  - `secure-boot-kernels-no-room`: no room even with every entry pruned: the refusal, nothing changed.
  - `secure-boot-kernels-no-snapshots-block`: limine.conf without a snapshots block: copies and the space check work.
  - `secure-boot-kernels-switch-off`: switch off with a block naming store copies: ESP-root paths, copies deleted.
  - `secure-boot-plain-esp` from Task 5, now with its full expectation.

- [ ] **Step 2: Run `zig build test`.** Expected: the new tests fail.

- [ ] **Step 3: Implement.** `commands.readAndPlan` and `snapshot_commands.prepare` call `readKernelStore` when it
  applies, and pass `kernel_names` and `kernel_new` into the active snapshot input.

- [ ] **Step 4: Run `zig build test`, `zig build fuzz` and `just lint`.** Expected: all pass.

- [ ] **Step 5: SPEC.** §7 describes the store form with the switch on, and that a rebuild outside limen's hooks is
  booted from limen's next run. §8.5 puts the kernel copies first in the space guard. Invariant 4 becomes "with
  `secure_boot = no`, live kernel paths never get a hash suffix". §6.3 or a new paragraph of §7 describes turning the
  switch off.

- [ ] **Step 6: Commit** `feat: boot the installed kernels from hashed store copies with secure_boot`.

### Task 7: restore-kernels and rollback with the switch on

**Files:**
- Modify: `src/restore.zig` (`KernelsInput.kernel_store`), `src/restore_command.zig`, `src/rollback_command.zig`,
  `src/state.zig` (the restore and kernels readers)
- Create: `testdata/sync/secure-boot-restore-*.case`, `testdata/sync/secure-boot-rollback-*.case`
- Modify: `docs/SPEC.md` §8.9, §8.11

**Interfaces:**
- Consumes: `plan.KernelStore`, `state.readKernelStore`, Task 5's `prepareBinaries`.
- Produces: `restore.KernelsInput.kernel_store: ?plan.KernelStore`. Its `files` are the digests after the copies: the
  restored names carry the record's digests (the copies come from the store), the others are hashed from the ESP.
  `rollback.afterPutBack` and `restore.filesAfterCopies` provide the names.

- [ ] **Step 1: Write the failing golden cases**, each with an enrolled signed binary and the switch on:
  - `secure-boot-restore-kernels`: the block names the restored files' store copies, the binary is enrolled for the
    new text, signed.
  - `secure-boot-rollback`: `rollback N --yes` from a snapshot boot: same three facts (design §7), and the binary is
    enrolled from its own bytes (no package update in a snapshot boot).
  - `secure-boot-rollback-undo` and `secure-boot-rollback-finish`: the same facts after each.
  - `secure-boot-rollback-signing-fails`: `signer` `fail key not found`: the rollback stops before the subvolume
    exchange, the top level is unchanged (`top level` facts as before the run).

- [ ] **Step 2: Run `zig build test`.** Expected: the new cases fail.

- [ ] **Step 3: Implement** the readers and `planKernels` wiring.

- [ ] **Step 4: Run `zig build test` and `just lint`.** Expected: all pass.

- [ ] **Step 5: SPEC** §8.9 and §8.11: with the switch on, these commands write limine.conf with the store copies and
  enroll the binaries, and a signing failure stops them before their first change.

- [ ] **Step 6: Commit** `feat: keep the hashes current through restore-kernels and rollback`.

### Task 8: verify

**Files:**
- Modify: `src/verify.zig`, `src/verify_command.zig`
- Create: `testdata/sync/verify-secure-boot-*.case`
- Modify: `docs/SPEC.md` §8.10

**Interfaces:**
- Consumes: `state.readLimineBinaries`, `kernels.storeNames`, `store.digestBytes`, `limine_conf.parse`.
- Produces:
  - `verify.EnrolledCheck = struct { path: []const u8, matches: bool }`, `Findings.enrolled: []const EnrolledCheck = &.{}`
  - `verify.Unhashed = struct { line: usize, option: []const u8 }`, `Findings.unhashed: []const Unhashed = &.{}`
  - `verify.Repairable` gains `enrolled: bool`
  - `verify.namedFiles(arena, records, kernel_block: []const KernelCopy)` with
    `verify.KernelCopy = struct { name: []const u8, digest: record.Digest, kernels: []const []const u8 }`

Rules (design §9):

- Every enrolled binary that reads limen's limine.conf is checked against `digestBytes` of the file, in a snapshot
  boot too and with the switch off. A mismatch is a problem.
- With the switch on, the kernels block's store copies are checked like the records' files. Their `kernels` are all
  discovered versions, so `findSource` finds a repair source in the ESP root.
- With the switch on and a binary both enrolled and signed, each `path`, `module_path`, `dtb_path`, `kernel_path` and
  `image_path` line outside limen's blocks without a `#` hash suffix gets a warning, except in an entry whose
  `protocol` is `efi` or `efi_chainload`. Global `wallpaper` and `term_font` lines are exempt. The implementer checks
  this list against Limine 12.11.3's `CONFIG.md` and records the final list in SPEC §8.10.
- With the switch on, an enrolled mismatch counts as repairable, and `--repair` re-enrolls through the sync path.

Exact text:

```
limen: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled that does not match it, Limine stops at the next boot, the next sync enrolls it again
limen: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled that does not match it, Limine stops at the next boot, set secure_boot = yes in /etc/limen.conf or enroll it again with limine enroll-config
limen: warning: /boot/EFI/limine/limine.conf line 12 has a module_path without a hash, which Limine refuses under Secure Boot
```

With the switch off, a signed or enrolled binary that differs from its package is reported with Task 4's warning text
instead of "differs from ..., the next sync replaces it", and it is not a problem.

- [ ] **Step 1: Write the failing tests:** unit tests for the report lines in `src/verify.zig`, and golden cases
  `verify-secure-boot-mismatch-on`, `verify-secure-boot-mismatch-off`, `verify-secure-boot-mismatch-snapshot-boot`,
  `verify-secure-boot-kernel-copy-damaged` (repairable, and `verify --repair` restores it),
  `verify-secure-boot-unhashed-paths` (a hand-written entry with `module_path` and a Windows `efi` entry: one warning),
  `verify-secure-boot-repair-enrolls` and `verify-secure-boot-off-signed`.

- [ ] **Step 2: Run `zig build test`.** Expected: they fail.

- [ ] **Step 3: Implement.** Extend `fuzzReport` with the new findings.

- [ ] **Step 4: Run `zig build test`, `zig build fuzz` and `just lint`.** Expected: all pass.

- [ ] **Step 5: SPEC** §8.10.

- [ ] **Step 6: Commit** `feat: verify the enrolled hashes and the kernels' store copies`.

### Task 9: Secure Boot in the VM, on the Void image

**Files:**
- Modify: `test/vm/lib.sh` (`vm_start`)
- Modify: `test/vm/void/build.sh` (sbctl, the first boot on the secure firmware)
- Modify: `test/vm/void/lib.sh` (`void_secure_boot_setup`, `void_secure_boot_active`)
- Create: `test/vm/void/scenarios/secure-boot.sh`, `secure-boot-rollback.sh`, `secure-boot-no-sbctl.sh`,
  `secure-boot-off.sh`
- Test: `test/vm/tests/lib_test.sh`, `test/vm/tests/void_lib_test.sh`

**Interfaces:**
- Produces:
  - `vm_start` always boots `$ovmf/OVMF_CODE.secure.4m.fd` with `-machine q35,smm=on` and
    `-global driver=cfi.pflash01,property=secure,value=on`. The VARS template has no keys, so Secure Boot stays off
    until a scenario enrolls keys. My call: every scenario moves to this firmware, as one path to keep, and the full
    suite on both images proves it changes nothing.
  - `void_secure_boot_setup`: `sbctl create-keys`, `sbctl enroll-keys -m`, then the README's steps: `sbctl sign -s` on
    each Limine binary, `limine enroll-config <binary> $(b2sum ...)`, `secure_boot = yes` in `/etc/limen.conf`,
    `limen sync`.
  - `void_secure_boot_active`: succeeds when the `SecureBoot` efivar's last byte is 1 and `SetupMode`'s is 0.

- [ ] **Step 1:** Change `vm_start`, give the build's QEMU run the same firmware flags, and add `sbctl` to the Void
  package list. Run
  `test/vm/selftest.sh`. Expected: pass (`run_parallel_test.sh` reads only `-pidfile` and `-nic`).

- [ ] **Step 2: Stop and ask the user to run `just vm build void`.** It needs doas with a password. Continue when
  it is done.

- [ ] **Step 3:** Run `just vm test void` (every existing scenario). Expected: all pass on the secure firmware.

- [ ] **Step 4: Write the scenarios.**
  - `secure-boot.sh`: `void_secure_boot_setup`, reboot, `void_secure_boot_active`, and `limen sync` twice with the
    ESP's digests unchanged by the second (invariant 8 with the real sbctl). Then each, with a reboot after it and
    `void_secure_boot_active` again:
    - `xbps-reconfigure -f linux6.18` through the hook
    - an initramfs rebuilt through `/usr/libexec/xbps-triggers/initramfs-regenerate`: the entry's `module_path`
      digest is unchanged and the reboot boots the previous copy, then `limen sync` puts the new digest in the entry
      and the next reboot boots it
    - a snapshot and booting its entry (`void_set_default_entry`)
    - a hand edit of limine.conf followed by `limen sync`, then a reboot
    - a hand edit without a sync: the serial log shows `CHECKSUM MISMATCH FOR CONFIG FILE`, and the scenario kills
      QEMU as `store-corruption.sh` does
    - print the time `limen sync` takes, for SPEC §15's note on caching digests
  - `secure-boot-rollback.sh`: under Secure Boot, a snapshot, booting it, `limen rollback --yes`, a reboot,
    `limen rollback --finish --yes`, a reboot, `void_secure_boot_active` each time.
  - `secure-boot-no-sbctl.sh`: after the setup, move `/usr/bin/sbctl` away, change the block by hand, `limen sync`
    fails with `could not sign ... sbctl was not found, nothing was changed` and the ESP's digests are unchanged.
  - `secure-boot-off.sh`: enroll the binary with `limine enroll-config` while the switch is off, make a kernel
    update: the hook refuses with the Task 4 message, and the system still boots.

- [ ] **Step 5:** Run `just vm test void secure-boot secure-boot-rollback secure-boot-no-sbctl secure-boot-off`.
  Expected: pass.

- [ ] **Step 6: Commit** `test: boot the Void image with Secure Boot on through syncs, snapshots and rollback`.

### Task 10: Secure Boot in the VM, on the Arch image

**Files:**
- Modify: `test/vm/arch/build.sh` (sbctl)
- Modify: `test/vm/arch/lib.sh` (`arch_secure_boot_setup`)
- Create: `test/vm/arch/scenarios/secure-boot-pacman.sh`

- [ ] **Step 1:** Add `sbctl` to the Arch package list, and give the build's QEMU run the firmware flags of
  `vm_start`, as Task 9 does for Void. Stop and ask the user to run `just vm build arch`. Until then the Arch
  scenarios are not run on the secure firmware.

- [ ] **Step 2: Write the scenario.** The setup as on Void, with the binaries saved in sbctl's database (`-s`), and
  snap-pac on. Then:
  - a limine upgrade (`arch_reinstall limine`): the binary stays enrolled and signed (`sbctl verify` lists it as
    signed, the slot holds `b2sum` of limine.conf), and the system boots with `SecureBoot` 1
  - an initramfs rebuild through pacman without a kernel update (reinstall a package that triggers
    `90-mkinitcpio-install.hook`): snap-pac's post snapshot runs limen's plugin after mkinitcpio, so the block names
    the new initramfs copy when the transaction ends (design "Rebuilds outside limen's hooks")
  - a reboot, `SecureBoot` 1

- [ ] **Step 3:** Run `just vm test arch` (all scenarios, on the secure firmware). Expected: pass.

- [ ] **Step 4: Commit** `test: keep Secure Boot through pacman's hooks on the Arch image`.

### Task 11: README, the rest of SPEC, release notes

**Files:**
- Modify: `README.md`, `docs/SPEC.md` (§2, §13, §14, §15, the recovery and turning the switch off)
- Create: two `.changes/unreleased/*.yaml` through `changie new`

- [ ] **Step 1: README**, a "Secure Boot" section (design §11), for outside users:
  - set Secure Boot up with sbctl's own steps, which keep Microsoft's certificates (link sbctl's README)
  - sign each Limine binary with `sbctl sign -s`, and enroll with `limine enroll-config <binary> $(b2sum limine.conf)`
  - set `secure_boot = yes` in `/etc/limen.conf` and run `limen sync` as root. limen keeps it from then on.
  - an initramfs rebuilt by a package without a kernel update, such as a graphics driver's, is booted from the next
    `limen sync` on, which a snapshot or a kernel update also runs
  - keep a copy of sbctl's keys (`/var/lib/sbctl`), as they roll back with the root
  - Windows with BitLocker may ask for its recovery key once the firmware's keys change
  - the CachyOS section gets one line: a Secure Boot setup from limine-entry-tool needs `secure_boot = yes`

- [ ] **Step 2: SPEC.** §2: parity with limine-entry-tool's enrollment. §13: the Secure Boot scenarios. §14: milestone
  M10 with the check on the user's machine (design §12, last list), its undo steps included. §15: config enrollment
  leaves "Later". The recovery after a power cut between the renames (chroot and `limen sync`), and turning the switch
  off (reset the enrollment with `limine enroll-config --reset`, then set the switch off and sync).

- [ ] **Step 3: Release notes.**

```
changie new --kind Added --body 'With `secure_boot = yes` in `/etc/limen.conf`, limen keeps enrolled and signed Limine binaries enrolled and signed, signing them with sbctl, and the installed kernels'"'"' entries boot hashed copies in limen'"'"'s store. `verify` reports an enrolled hash that does not match limine.conf.'
changie new --kind Fixed --body 'With `secure_boot` off, limen no longer replaces a signed or enrolled Limine binary with the plain packaged one, and refuses a limine.conf change that an enrolled binary would not match, naming the switch.'
```

- [ ] **Step 4:** Run `zig build test` and `just lint`. Check the new text for semicolons:
  `git diff main -- README.md docs/SPEC.md | grep '^+' | grep ';'` prints nothing outside code spans.

- [ ] **Step 5: Commit** `docs: describe Secure Boot support`.
