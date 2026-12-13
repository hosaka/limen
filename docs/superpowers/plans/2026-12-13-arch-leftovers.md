# Arch Leftovers Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** limine upgrades on Arch update the ESP's `BOOTX64.EFI`, `verify` stops counting fallback images as
kernels, and `init` stops taking a macro inside a limen block for the real one.

**Architecture:** Three independent fixes: a second target in the pacman hook, one name rule in
`layout.kernelFileName`, and a block-aware macro check in `limine_conf`.

**Tech Stack:** Zig 0.17.1 (std only), POSIX shell for the VM harness, pacman hooks.

**Spec:** `docs/superpowers/specs/2026-12-13-arch-leftovers-design.md`

## Global Constraints

- No `Void|VOID|xbps|\bArch\b|pacman` under `src/`, comments, tests and messages included.
- Docs use few semicolons. README: setup and main use only. Comments minimal and saying why.
- Release notes with `changie new`, Markdown with backticks. Only Task 3 adds one (`Fixed`). Task 1 edits the
  unreleased `.changes/unreleased/Added-20261213-012418.yaml`.
- Conventional Commits, signed (just commit), never `--no-verify`, never change git config. `just lint` and
  `zig build test` pass at every commit.
- The VM image build needs root through doas: no subagent runs `just vm build` or `test/vm/arch/build.sh`.

## Review Focus

- A `limine` upgrade in the same transaction as a kernel upgrade: the hook runs once (pacman's rule, nothing to test
  in limen).
- An ESP whose `BOOTX64.EFI` already matches: the hook's run changes nothing (existing `sync` behavior, pinned by the
  scenario's second reinstall in Task 1).
- `initramfs-<x>-fallback.img` that is empty: not reported by `verify` (Task 2's golden).
- A malformed marker pair with a macro line between the markers: the macro check counts every line, as no block is
  known (Task 3's unit test).
- A macro both inside and outside a block: one counts, so `init` adds nothing (Task 3's unit test).

---

### Task 1: limine upgrades run the pacman hook

**Files:**
- Modify: `dist/arch/hooks/95-limen.hook`, `docs/SPEC.md` (the hook block ~:1513-1530), `README.md` (the dist
  paragraph ~:67), `.changes/unreleased/Added-20261213-012418.yaml`
- Modify: `test/vm/arch/build.sh` (after the base install ~:310, `revision=3` at :5)
- Create: `test/vm/arch/scenarios/limine-upgrade.sh`. Modify: `test/vm/README.md` (scenario list)

- [ ] **Step 1: The hook**

  Add `Target = usr/share/limine/BOOT*.EFI` after the existing `Target` line. The description becomes
  `Updating limen's boot entries...`. SPEC: the same in the quoted block, and one sentence that the second target
  makes a limine upgrade copy the new `BOOT*.EFI` to the ESP through `sync` (§6.4). README: the dist paragraph says
  the hook also runs after limine is upgraded. The unreleased note says the hook keeps the kernels and the ESP's
  `BOOTX64.EFI` current.
- [ ] **Step 2: The image**

  After the base install, copy limine's package from the bootstrap's cache
  (`$bootstrap/var/cache/pacman/pkg/limine-*.pkg.tar.zst`) into `$mnt/var/cache/pacman/pkg/`, failing the build when
  there is not exactly one. Comment why (pacman `--root` keeps its cache in the bootstrap). `revision=3`.
- [ ] **Step 3: The scenario** `limine-upgrade`
  - After setup, make the ESP's `BOOTX64.EFI` (next to limine.conf) differ from `/usr/share/limine/BOOTX64.EFI`
    (append a byte to a copy and install it there).
  - `arch_reinstall limine`. The transaction output has `Updating limen's boot entries...`, `arch_assert_hook_clean`
    passes, `arch_hook_runs` went up by one, and `cmp` finds the ESP's file equal to `/usr/share/limine/BOOTX64.EFI`.
  - `arch_reinstall limine` again: the ESP's file is unchanged (same `b2sum`) and limine.conf is unchanged.
  - `vm_reboot` boots.
- [ ] **Step 4: Verify and commit**

  Run: `just test`, `just lint`. Expected: pass. `bash test/vm/hash.sh arch` prints the new hash.
  `git commit -m "fix: run the pacman hook when limine is upgraded"`
- [ ] **Step 5: VM run, after the user rebuilds the image**

  Run: `just vm test arch`. Expected: every Arch scenario passes, `limine-upgrade` included.

---

### Task 2: Fallback images are not kernel files

**Files:**
- Modify: `src/layout.zig` (`kernelFileName` :78, its test ~:180-188), `docs/SPEC.md` §8.10 (the kernel files
  bullet)
- Create: `testdata/sync/verify-pkgbase-fallback.case`

- [ ] **Step 1: Write the tests**
  - In the existing `kernelFileName` test, `initramfs-linux-fallback.img` and `initramfs-6.18.67_1-fallback.img`
    give null, and `initramfs-6.18.67_1.img` still parses.
  - `verify-pkgbase-fallback.case`: a `pkgbase` tree (modules dir with `pkgbase` = `linux`, `--- bzimage
    boot/vmlinuz-linux`), `initramfs-linux.img`, and an empty `initramfs-linux-fallback.img`. `verify` exits 0, does
    not name the fallback, and its summary counts `1 kernel`.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL (the parser accepts the fallback, the count is 2).
- [ ] **Step 3: Implement**

  `layout.kernelFileName` returns null for an initramfs name ending in `-fallback.img`, before it asks the versioned
  parser. SPEC §8.10: fallback images (`initramfs-<x>-fallback.img`) are not kernel files.
- [ ] **Step 4: Verify and commit**

  Run: `zig build test`, `just lint`. Expected: pass.
  `git commit -m "fix: leave fallback images out of verify's kernel files"`

---

### Task 3: The macro check ignores limen's blocks

**Files:**
- Modify: `src/limine_conf.zig` (`countMacroLines` :142 and its test :351), `src/init.zig` (:30, the fuzz workaround
  :379-392), `src/report.zig` (`printInitHint` :220)

**Interfaces:**
- Produces: `pub fn hasMacroOutsideBlocks(text: []const u8, macro_name: []const u8) bool` in `src/limine_conf.zig`,
  replacing `countMacroLines`. It skips the lines inside the kernels and snapshots blocks that `findBlocks` finds,
  and checks every line when `findBlocks` reports a problem.

- [ ] **Step 1: Write the tests**
  - limine_conf: `"a macro inside a limen block does not count"`: only inside the snapshots block → false, only
    inside the kernels block → false, inside and outside → true, outside only → true, a malformed marker pair with the
    macro between → true, `cmdline: ${CMDLINE}` → false.
  - init: `"init adds the macro when the only one is inside the snapshots block"`: no kernels block, a snapshots block
    holding `${CMDLINE}=old`, `prepare(..., "CMDLINE", "root=UUID=x rw", false)` gives a change with
    `added_macro = true`, and `parse` of the new text is ok with the macro value `root=UUID=x rw`.
- [ ] **Step 2: Run them to see them fail**

  Run: `zig build test`. Expected: FAIL.
- [ ] **Step 3: Implement**

  Replace both callers with `hasMacroOutsideBlocks`. Delete `countMacroLines`. Remove the fuzz test's workaround
  (`hasMacroInsideSnapshots` and its early return), so the fuzz test checks every input.
- [ ] **Step 4: Release note**

  `changie new --kind Fixed`: `limen init` adds the `${CMDLINE}=` line when the only one is inside limen's snapshots
  block, which limen ignores.
- [ ] **Step 5: Verify and commit**

  Run: `zig build test`, `just lint`, and a short fuzz run of init (`just fuzz run` per test/fuzz/README.md).
  Expected: pass, no crash.
  `git commit -m "fix: let init add the macro when the only one is inside a limen block"`
