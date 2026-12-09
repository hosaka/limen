# Follow-ups to the M2 review cleanup

## Why

The M2 review cleanup (merged at 02f4927) left small items open because none of them blocked the merge. The ones
below are cheap, and most of them sit in code M3's `restore-kernels` touches. They are done now, before M3, so
that M3's review sees only M3. The user picked these nine items from the list of deferrals.

## Goals

1. The shared test helpers live in `src/test_support.zig`. No source file imports `commands.zig` only for its tests,
   and there is one file-writing test helper instead of four.
2. A failure reported on top of an earlier one goes through an `Outcome` method, so the `error: ` prefix of the log
   is written in one place.
3. The renderer and the planner share the format of the start of a snapshot entry's title line (`//N  `).
4. `Context` loses `quiet_invalid`. The capture path passes its numbers to the snapshot read as an argument.
5. The planner's out-of-memory exit in `syncLocked` keeps the kernel hook's log note, like the other two exits.
6. In `time.zig`, the three POSIX rule forms have named fields, and a quoted zone name follows POSIX: three or more
   characters, each a letter, a digit, `+` or `-`.
7. An `info.xml` of exactly 64 KiB is read. Only a larger one is skipped as invalid metadata, as the M2 cleanup
   design says.
8. The dry-run copy lines compute the store's and the records' display paths once, not once per line. The
   paragraph of SPEC.md that names `store-corruption.sh` is rewrapped to the width of its neighbours.
9. A VM scenario checks limen on an ESP mounted with `shortname=lower`.

## Non-goals

- Everything else on the deferral list. Kept as it is, each for a stated reason:
  - `isLeap` vs std: std takes a 16-bit year.
  - The rule year from local standard time: no real zone changes the clock around New Year.
  - The snapper plugin's exit 1 on a refusal: SPEC 8 decides it.
  - The silent lock wait in a snapshot boot: the lock is held only to write one log line.
  - Two marker checks: they test different things.
  - A TZ string with a DST name and no rules: real zone files always write the rules.
  - The "describes snapshot M" warning: it gives the cause.
  - Leftover records counted as "dropped" in the summary: the M2 cleanup design keeps it.
  - VM polling helpers: they work.
- Letting `restore-kernels` run in a snapshot boot: that belongs to M3's design.

## Anti-goals

- A refactor that changes a single byte of any golden case's expected output (items 1–5 and 8).
- New output that names `sudo`.

## Approaches

1. **One branch, five tasks grouped by area** (chosen):
   - the test helper move (1);
   - single sources for repeated text (2, 3, 5, 8);
   - the snapshot read path (4, 7);
   - time zone footers (6);
   - the VM scenario (9).
2. One task per item: nine reviews for diffs that are often one line.
3. Fold the items into M3's first task: M3's review would then mix new behaviour with unrelated cleanup.

The user approved the nine items and asked for them on a new branch. The grouping is my call.

## Decided behaviour

- **Item 1:**
  - `test_support.zig` holds `stale_conf`, `synced_conf`, `conf_path`, `writeFile`, `populate` and `active_live`.
  - `Captured` and `runSync` stay in `commands.zig`, because they drive `sync`; moving them would bring the import
    loop back.
  - The identical `put`/`writeFile` copies in `esp.zig`, `state.zig` and `sync_cases_test.zig` go.
  - `state.zig`'s own `populate(root, esp_efi_name)` stays; it builds a different tree.
- **Item 2:** `Outcome.failWithCause` prints the new message and logs `error: <message>: <earlier cause>`.
  `removeStaleRecord` uses it. Output is unchanged; `plugin-create-post-stale-record-removal-fails.case` pins it.
- **Item 6:**
  - Accepted names: `<+0330>-3:30` (Asia/Tehran's footer) and other names of three or more letters, digits, `+`
    or `-`.
  - Rejected names: fewer than three characters between the brackets, any other character, or a missing `>`.
  - A rejected footer falls back to the last transition, as every unparseable footer already does.
- **Item 9:** the scenario sets `shortname=lower` in `/etc/fstab` and remounts `/boot`. It checks that the
  option is in effect and that `/boot` lists the image's `EFI` directory as `efi`. Then it covers:
  - the first-use flow with snapshot support;
  - a snapshot capture;
  - `limen sync` and `limen list`;
  - a boot of the snapshot's entry.

## Constraints

- Conventional Commits, minimal comments, no distribution names in `src/`, no release notes (nothing is released).
- Tests: `ZIG=zig0.17 just test`, `just lint`, `just vm test void [scenario]`. Never run limen on the host.

## Left to the builder

- Exact test names, and where each test sits next to its neighbours.
- The doc comment on the title format constant.
