# Unreadable snapshot data: the kernel hook and `list`

Approved 2026-12-09, a small change on top of M2 (branch `m2-snapshot-entries`).

## Why

The kernel hook runs unattended inside the package manager. Today a problem in the snapshot data (a
malformed record, an unreadable `info.xml`, records or store, a failing free-space query) stops the whole
hook, so a kernel removal can leave a kernels entry that points at a deleted vmlinuz. Kernel entries matter
more than snapshot entries, and the snapshot entries keep booting from their own store copies anyway.

`snapper list` works without root because it asks snapperd over D-Bus. limen reads the files directly, so
`limen list` works without root wherever `/.snapshots` is readable (the author's system: `/.snapshots` 0755,
`info.xml` 0644, ESP `fmask=0022,dmask=0022`). Where snapper created `/.snapshots` itself it is likely 0750,
and `limen list` then fails outright with a permission error.

## Goals

- The kernel hook updates the kernel entries when it cannot read the snapshot data, leaves the snapshots
  block as it is, warns, and does not fail because of it.
- `limen list` without root shows everything it can read and says in its snapshots section that it could not
  read the snapshot data, suggesting to run it as root.

## Non-goals

- Reading snapshot data through snapper or D-Bus: limen keeps snapper optional and reads files directly.
- Skipping individual bad records: spec 5.3 keeps a malformed record an error.
- Changing `sync`, `capture`, `eliminate`, `init` or the snapper plugin. A failing plugin is the only way
  snapper shows the problem.

## Approaches

- **Hook:** (chosen) copy the snapshots block through unchanged on any snapshot-data read failure, as with
  support inactive. Rejected: dropping only the unreadable records, which silently skips what spec 5.3 says
  is an error and has no per-record answer for an unreadable directory.
- **`sync` by hand:** the user picked (b), stay strict: change nothing, exit 1 with the reason. The person at
  the terminal sees it, fixes it and reruns; the hook covers the unattended case. Rejected: (a) behave like
  the hook.
- **`list`:** (chosen) degrade to a line in the snapshots section and exit 0. Rejected: asking snapperd over
  D-Bus (a D-Bus client in a std-only binary, and snapper stays optional); leaving it failing.

## Decided

- **Kernel hook.** When reading the snapshot data fails for any reason other than running out of memory,
  plan as if the snapshots block were limen's to copy (no record, store, gc or leftover changes), and finish
  the kernel part as usual. stderr gets `limen: warning: could not read <path>: <reason>, snapshot entries
  were left as they are`, with the path and reason in the words `sync` uses for the same failure. The log
  line gets `, snapshot entries left as they are (could not read <path>: <reason>)`. The exit code is what
  the kernel part decides, 0 on success. The snapshots block stays valid: the hook never deletes store
  files in this case.
- **`sync`, the plugin and the other commands:** unchanged.
- **`list`.** When reading the snapshot data fails with permission denied and limen does not run as root,
  `booted`, `esp`, `config` and `kernels` print as usual and the snapshots section reads
  `  could not read <path>: permission denied, run 'sudo limen list' to see the snapshot entries`, exit 0.
  Any other read failure, or permission denied as root, fails as today.
- **Spec and README.** SPEC 5.3 and the kernel hook's section say the hook copies the snapshots block on a
  read failure; SPEC 10 and the README's `list` text say what `list` shows without read access.

## Left to the builder

- Where the fallback sits (around `readSnapshotInput` in `syncLocked` is the obvious place) and how the esp
  line's store size behaves when only the store under the ESP is unreadable.
- Tests: golden cases for the hook fallback (a malformed record plus a kernel removal: kernels block updated,
  snapshots block byte-identical, warning, log line, exit 0), for `sync` on the same tree (exit 1, nothing
  changed), and for `list` without read access; a VM check of `limen list` as `tester` with `/.snapshots`
  made 0750, if cheap.
