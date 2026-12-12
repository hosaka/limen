# Blank lines around init's additions Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `limen init` separates each part it adds to limine.conf, and the whole addition, with one blank line.

**Architecture:** `prepare` in the pure module `src/init.zig` builds the new text. It keeps its insertion points and
adds the blank lines while splicing. The VM test helper that predicts init's output follows, then the README and SPEC.

**Tech Stack:** Zig 0.17.1 (std only), bash for the VM harness.

**Spec:** docs/superpowers/specs/2026-12-12-init-spacing-design.md

## Global Constraints

- Everything already in limine.conf stays byte for byte. Only lines are inserted.
- A line holding only spaces, tabs or `\r` counts as blank.
- `setupLines` keeps its output exactly: `sync`'s error hint (src/report.zig `printInitHint`) uses it, and
  testdata/sync/error-no-block*.case pin it.
- No release note (the user's call).
- Docs: few semicolons, no `Void|VOID|xbps` under src/, tool output says "as root".
- Conventional Commits, signed (`git commit` signs through the git config, never `--no-verify`).

## Review Focus

1. A file whose line before the insertion point is `" "` or `"\r"`: no second blank line is added.
2. A file with no final newline and no entry (`"timeout: 3"`): the newline is added, then one blank line, and nothing
   trails the last marker.
3. A file that starts with its first entry, or is empty: no blank line at the start of the file.
4. Only the macro missing, with the kernels BEGIN on the first line: macro, blank, BEGIN.
5. CRLF files: the blank check sees `"\r"` as blank, and the inserted lines stay LF as today.

---

### Task 1: Space init's additions

**Files:**
- Modify: `src/init.zig` (`prepare`, `insertBlock`, the tests, a new fuzz test at the end)
- Modify: `test/vm/void/lib.sh` (`void_after_init`), `test/vm/tests/void_lib_test.sh`
- Modify: `README.md:101`, `docs/SPEC.md:465-468`

**Interfaces:**
- Consumes: `limine_conf.LineIterator`, `limine_conf.isMarkerLine`, `limine_conf.parse`, `fuzz_support.lines`,
  `fuzz_support.corpus`.
- Produces: no new public names. `setupLines` keeps its signature and output.

- [ ] **Step 1: Change the expected texts of the init tests**

In `src/init.zig`, every `expectChange` gets the spaced layout. The new expected texts, by test:

```zig
// "adds the macro and the block before the first entry"
"timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n    protocol: efi\n"
// "comments above the first entry stay with it"
"timeout: 3\n\n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n# my windows\n/Windows\n"
// "an indented entry counts as an entry"
"timeout: 3\n\n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n  /Windows\n"
// "no entry and no final newline"
"timeout: 3\n\n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n"
// "an existing macro is kept and needs no command line" (unchanged, the blank was already there)
"timeout: 3\n${CMDLINE}=root=x\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n"
// "macro only goes above the block"
"timeout: 3\n\n${CMDLINE}=v\n\n# BEGIN limen kernels\n/Linux\n# END limen kernels\n"
// "the block goes above a snapshots block"
"timeout: 3\n${CMDLINE}=x\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n"
// "a fresh setup adds the snapshots pair below the kernels pair"
"timeout: 3\n\n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n# END limen snapshots\n\n/Windows\n"
// "an existing snapshots pair is not duplicated"
"${CMDLINE}=x\n\n# BEGIN limen kernels\n# END limen kernels\n\n# BEGIN limen snapshots\n/S\n# END limen snapshots\n"
// "a file with the kernels pair stays as it is", its expectChange
"${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n"
```

Add these tests (named by behavior):

```zig
test "a blank line already before the additions is not doubled" {
    try expectChange("timeout: 3\n \n/Windows\n", "v", "timeout: 3\n \n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n", true, true, false);
    try expectChange("timeout: 3\r\n\r\n/Windows\r\n", "v", "timeout: 3\r\n\r\n${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\r\n", true, true, false);
}

test "no blank line at the start of the file" {
    try expectChange("/Windows\n", "v", "${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n\n/Windows\n", true, true, false);
    try expectChange("", "v", "${CMDLINE}=v\n\n# BEGIN limen kernels\n# END limen kernels\n", true, true, false);
}
```

The "setupLines" test stays as it is.

- [ ] **Step 2: Run the tests to see the changed ones fail**

Run: `zig build test --summary all`
Expected: the init tests above fail on the expected text, the rest pass.

- [ ] **Step 3: Add the blank lines in `prepare`**

Both branches of `prepare` that change the text (`.missing_macro` and `.no_kernels_block`) splice the parts in with
the rules of the design: one blank line between parts, one before unless the text before is empty or its last line is
blank, one after unless nothing follows. A missing final newline before an end-of-file insertion is still added
first, as `insertBlock` does today.

- [ ] **Step 4: Run the tests to see them pass**

Run: `zig build test --summary all`
Expected: all pass.

- [ ] **Step 5: Add the fuzz test `test "fuzz: init adds its lines with blank lines around them and keeps the rest"`**

At the end of `src/init.zig`, after the pattern of `fuzz: rewriting a block leaves the rest of limine.conf alone` in
`src/limine_conf.zig`: generate the text with `fuzz_support.lines` from fragments that include the four marker lines,
`${CMDLINE}=root=x`, `timeout: 3`, `/Windows`, `  /Indented`, `    protocol: efi`, `# comment`, `""`, `" "` and
`"\r"`, a cmdline from a small fixed list, and `add_snapshots` from the smith. When `prepare` returns `.change`, check:

1. The text is the new text with one contiguous run removed: the common prefix and the common suffix of the two
   cover the whole old text. Where more than one split fits, take one at a line start of the old text.
2. That inserted run is made only of whole lines, each one blank (`""`), the macro line with the given cmdline, or
   one of the four marker lines.
3. The number of places where two blank lines are next to each other is the same in the old and the new text.
4. In the new text, each inserted non-blank part (the macro line, the kernels pair as two lines, the snapshots pair
   as two lines) has a blank line right before it unless it is the first line, and right after it unless it is the
   last line.
5. `prepare` on the new text returns `.ready`.

Run: `zig build test --summary all`, then `just fuzz run 200K`
Expected: all pass, the fuzz run ends with no crashes.

Prove the fuzz test can fail: break the spacing on purpose (for example, always add the blank line before), see the
fuzz run report a crash, then revert the break and remove its crash input from `out/fuzz/crashes/init`.

- [ ] **Step 6: Update the VM helper and its self-test**

`void_after_init` in `test/vm/void/lib.sh` writes the spaced layout with the same rules: a blank line before the
macro unless the text before ends with a blank line (the VM fixture already has one), then
`${CMDLINE}=<value>`, a blank line, the kernels pair, a blank line, the snapshots pair, a blank line and the entry.
Change the expectations in `test/vm/tests/void_lib_test.sh` to match (line 31, and the `$setup` value its later
cases use).

Run: `just test`
Expected: the zig tests and the shell self-test pass.

- [ ] **Step 7: Run the VM first-use scenario**

Run in the foreground with a long timeout, leaving no background processes: `just vm test void first-use`
Expected: the scenario passes. If the VM cannot start here (no image, no KVM access), say so in the report and do not
work around it.

- [ ] **Step 8: Update the README and SPEC**

README.md:101 and SPEC §6.2 (docs/SPEC.md:465-468) say where `init` puts its lines. Add, in each, that it puts one
blank line between each part it adds and around them, without doubling a blank line already there. SPEC also says the
snapshots markers go "directly below the kernels markers", which is no longer exact: say "below".

Run: `just lint`
Expected: exit 0.

- [ ] **Step 9: Commit**

```bash
git add src/init.zig test/vm/void/lib.sh test/vm/tests/void_lib_test.sh README.md docs/SPEC.md
git commit -m "feat: put blank lines around the lines init adds to limine.conf"
```

If the fuzz corpus gained a directory or file, add it too.
