# Rollback UX design

## Why

The first rollback on a real machine (2026-12-12, snapshot 5, same kernel) worked, `--finish` and `verify`
included. The output, though, read worse than the run:

- The messages describe how the swap is done (`would copy … to /@.broken and exchange it with /@`), which reads as
  if the snapshot becomes broken.
- `.broken` marks a root that may be perfectly fine. A rollback is often done for other reasons.
- "Reboot into the first entry" makes the user count, and it is wrong when an entry sits above the kernels block.
- "Regenerate the initramfs of kernel V" is never needed for limen's entries (below), and the user could not tell why
  it was asked.
- Nothing mentions `--undo` as the way out, and nothing reminds after the reboot that a rollback is unfinished.
- A real `rollback` or `--finish` acts at once, without a chance to back out.

## Goals

1. The old root is kept as `<P>.old` instead of `<P>.broken`.
2. Every rollback message says what the result is, not how the swap works.
3. The reboot line names the entry by its title.
4. The regenerate-initramfs advice goes from the output of `rollback` and `--undo`.
5. The next-step lines and the "exists from an earlier rollback" refusal name `--undo` as well as `--finish`.
6. `limen list`, run as root, shows a header line while `<P>.old` exists.
7. `rollback [N]` and `rollback --finish` ask before they change anything. `--yes` skips the question.

## Non-goals and anti-goals

- No `limen status` command. `list` is the status view.
- No detection of an unfinished rollback without root, and no marker file to make that possible. The SPEC's
  replaced-root state needs no marker file, and invariant 9 stays as it is.
- No recognition of a leftover `<P>.broken` (no migration).
- `--undo` never asks. The way out stays one command when something has gone wrong.
- `--dry-run` never asks.

## Why the initramfs advice goes

A host-only dracut initramfs bakes the root's mount options, `subvolid=256` included, into its command line. The copy
that becomes P has a new id. Every limen kernel entry passes `rootflags=subvol=P` through `${<cmdline_macro>}`, and
dracut takes the last `rootflags` (SPEC 17.3, verified), so the baked id never applies. `rollback` refuses to run
without that `rootflags`, so this holds for every rollback it does, same kernel or not. The baked id only matters for
a boot without `rootflags`, and the next kernel update rebuilds the initramfs anyway. The README keeps one sentence
about it.

## Approaches

**The reminder.** `<P>.old` lives at the top level of the btrfs file system, which only root can mount, so any check
needs root.

- A line in `list`'s header, shown when run as root (chosen). `list` already shows the boot state and the ESP, and a
  rollback in progress belongs there.
- A new `status` command printing `list`'s header plus pending items. Rejected: a second command with the same
  header.
- A marker file written by `rollback`, readable without root. Rejected: it can go stale when the old root is deleted
  by hand, and it adds a write to invariant 9.

**The question.** Both `rollback [N]` and `--finish` ask (chosen). `rollback N` can be undone at once, but it
replaces the whole system, and people expect a package manager's "show the plan, then ask". `--finish` is the only
irreversible step. Asking only on `--finish`, or not at all, were the alternatives.

**The suffix.** `.old` (chosen), like `limine.conf.old`: the version before the last change. It stays true after an
`--undo`, when `<P>.old` holds the copy of the snapshot. `.previous` was the alternative.

**Waiting under the lock** (my call). The question waits while limen holds the lock and the top-level mount. A
kernel hook that fires meanwhile waits up to the 60 s lock timeout. Releasing the lock and checking again after the
answer would cost more code than it saves for a question answered in seconds.

## Design

### The name

`<P>.old` everywhere `<P>.broken` is used today: code (`Names.broken` becomes `Names.old`, and the identifiers and
golden case names that say `broken`), SPEC (body and appendix 17.5, not the dated step-0 record in 17.8), README.

### Messages

Drafts with P `/@`, snapshot 5 and title `Void Linux`. The builder may polish the wording within the same meaning.

- `rollback` dry run: `limen: would replace /@ with a writable copy of /@snapshots/5/snapshot and keep the old root as /@.old`
- `rollback` done: `limen: snapshot 5 is the root now, the old root is /@.old`
- After a rollback, from a snapshot boot: `limen: reboot into the Void Linux entry now`. From a normal boot, the same
  plus `, changes made before the reboot stay in /@.old`.
- Then: `limen: once you have checked the rolled-back system, run 'limen rollback --finish' to delete /@.old, or 'limen rollback --undo' to put it back`
- `--undo` dry run: `limen: would make /@.old the root again and keep the current root as /@.old`. This holds for a
  second undo too, which redoes the rollback.
- `--undo` done: `limen: /@ is the root that was /@.old, and /@.old is the root it replaced`. Today's line claims
  `/@ is the root from before the rollback`, which is wrong after a second undo.
- After an undo: `limen: reboot into the Void Linux entry, then run 'limen rollback --finish' to delete /@.old`,
  without the reboot part in the replaced-root state, as today.
- Refusal: `/@.old exists from an earlier rollback, run 'limen rollback --finish' to delete it, or 'limen rollback --undo' to swap it back, nothing was changed`

The title is the one the kernels block is rendered with (`title` in limen.conf, else os-release), the name Limine
shows for the first kernel entry. The README note on `default_entry` and `remember_last_entry` names it the same way.

### The list line

Run as root, with snapshot support active and P named by path in `${<cmdline_macro>}`, `list` opens the top level as
`rollback` does. When `<P>.old` exists, outside the replaced-root state (whose `booted` line already says to reboot),
the header gets, after `config`:

```
rollback /@.old is left from a rollback, 'limen rollback --finish' deletes it, 'limen rollback --undo' swaps it back
```

The key is padded like the others. When the top level cannot be opened, the line is `rollback unknown: <reason>`, as
`list` shows other unknowns. Without root, or without those conditions, there is no line and no hint.

### The question

For `rollback [N]` and for a `--finish` that has something to delete, without `--dry-run`:

1. Under the lock, after every check, where the question would be asked: if stdin is not a terminal and `--yes` is
   not given, refuse with exit 2:
   `stdin is not a terminal, add --yes to roll back without asking, nothing was changed` (`--finish`: "to finish").
   Refusing there, not before the lock, lets a failed check report itself first, and lets a `--finish` with nothing
   to delete run without `--yes`.
2. Print the lines the dry run prints (the planned actions and the warnings), but not the new limine.conf.
3. Ask on stderr: `limen: roll back to snapshot 5? [y/N] `, or `limen: finish the rollback? [y/N] `.
4. Read one line from stdin. `y` or `yes`, in any case, goes on and prints what a run prints today. Anything else,
   end of input included, fails with `not confirmed, nothing was changed`, exit 1, logged like the other refusals.

`-y` and `--yes` apply to every form of `rollback` (with `--undo` they change nothing) and to no other command, with
a usage error otherwise, as `--force` does. A `--finish` with nothing to delete says `nothing to finish` and goes on
without asking.

The context gets stdin and whether it is a terminal, so tests script the answer.

### Docs and notes

SPEC 8.11 (names, output, the question, `--finish`, the list line), section 10 (`--yes`), 12.1 (invariants 9 and 11
name `<root>.old`), README's rollback section (the steps, the initramfs sentence, the entry title), changie notes:
Changed (the suffix, the messages, no initramfs advice) and Added (the question with `--yes`, the list line).

## Left to the builder

How stdin is read with `std.Io`, how the golden-case runner feeds an answer and the terminal flag, and wording polish
within the drafts above.
