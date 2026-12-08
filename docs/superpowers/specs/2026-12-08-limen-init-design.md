# limen init design

Status: approved 2026-12-08.

## Intent

A new user should never have to open limine.conf to start using limen. `limen init` adds limen's lines to an
existing limine.conf in one command, and `sync` (and `kernel-hook`) point to it, with the exact lines, when
they are missing.

## Goals

- `limen init [--cmdline VALUE]` makes a limine.conf ready for `limen sync`, adding only what is missing.
- When neither kernels marker is present, `sync` and `kernel-hook` fail with a message that names `limen init`
  and shows the lines `init` would add.
- `init` honours the global options like the other commands: `-n` prints the new file, `-c` picks the config
  (so `cmdline_macro` and `limine_conf` apply), `-r` operates on another root.

## Non-goals

- Creating a limine.conf from scratch: Limine must already be installed and booting.
- Removing, rewriting or commenting out existing entries. After the first sync they duplicate limen's; the
  user deletes them once the new entries boot. Deciding which entries belong to this system is the guessing
  the markers exist to avoid.
- Filling the block: `init` leaves it empty and tells the user to run `limen sync --dry-run`, then
  `limen sync`.
- Adding the snapshots marker pair to a file that already has the kernels pair, and any other upgrade or
  migration of an older limine.conf. The README shows the two lines for users who want them later.

## Anti-goals

- No full limine.conf parser: `init` finds the insertion point by a line scan. Everything outside the added
  lines stays byte for byte.
- No guessing on a half-set-up file: one kernels marker without the other, or a duplicated macro line, gets
  the same error `sync` gives.

## Approaches

- **Make first use easier:** a full limine.conf parser that adopts existing entries (limine-entry-tool's
  approach), versus marker blocks plus a command that inserts them. Chosen (user): markers plus `init`; see
  docs/SPEC.md section 6 for why limen does not parse limine.conf.
- **Macro value:** `--cmdline` only, versus copying an existing entry's `cmdline:`, versus the running
  kernel's `/proc/cmdline`. Chosen: `--cmdline` when given, else `/proc/cmdline`. Copying from an entry means
  choosing an entry; requiring `--cmdline` means typing what the running system already knows.

## Behaviour

- **Finding the file:** the same lookup as `sync` (`limine_conf`, else the search order). No ESP or no
  limine.conf is an error in `init`, in every mode.
- **What is added, and where:** a `${<cmdline_macro>}=<value>` line if no line outside the blocks defines the
  macro, then `# BEGIN limen kernels` and `# END limen kernels` if both are absent. The new lines go right
  before the first menu entry (the first line whose first non-blank character is `/`), followed by one blank
  line; with no menu entry, at the end of the file, after a newline if the file lacks a final one. Putting
  the block first makes limen's entry the default once it is filled.
- **Macro value:** `--cmdline VALUE` verbatim. Otherwise `/proc/cmdline` of the running system, with the
  `BOOT_IMAGE=` and `initrd=` parameters (added by other bootloaders) dropped and the rest joined by single
  spaces. When the root is not `/`, `--cmdline` is required, since `/proc/cmdline` belongs to the host. An
  empty result is an error.
- **Snapshots pair:** when `init` adds the kernels pair and snapshot support is active (SPEC 8.1), it adds
  `# BEGIN limen snapshots` and `# END limen snapshots` directly below it and reports "the limen kernels and
  snapshots blocks". With support inactive or off, only the kernels pair is added. A file that already has a
  snapshots pair keeps it.
- **Snapshot boot:** exits 1 and changes nothing, like `sync`: the running command line carries the
  snapshot's `rootflags` and overlay parameters, which `init` would otherwise copy into `${CMDLINE}`.
- **Already set up:** prints `limen: <conf> is already set up, nothing was changed` and exits 0.
- **Writing:** as `sync` writes limine.conf: under the lock, the previous version kept as `limine.conf.old`,
  atomic replace, one log line (`init: ...`). The success output names what was added and ends with the next
  step: run `limen sync --dry-run`, then `limen sync`.
- **`default_entry`:** when a global `default_entry:` option is present, `init` warns that a new first entry
  can change which entry it selects.
- **The missing-block error** (`sync`, `kernel-hook`, when neither kernels marker is present):

  ```
  limen: /boot/EFI/limine/limine.conf has no limen kernels block, nothing was changed
  Run 'limen init' to add it, or add these lines before the first entry:
  ${CMDLINE}=root=UUID=… rw loglevel=4
  # BEGIN limen kernels
  # END limen kernels
  ```

  The lines are those `init` would add: the macro line only when the macro is missing, with the value
  `init` would use, or `<kernel command line>` when there is none (for example under `--root`).

## Testing

Unit tests for the insertion and the `/proc/cmdline` filtering, integration tests in a temporary root, and in
the VM harness a first-use scenario that runs `limen init` on a plain hand-written Limine config, so the
`/proc/cmdline` value comes from a real boot. Every other VM scenario sets up with `limen init`.

## Left to the builder

Module boundaries, the exact success and warning wording beyond what is quoted here, and how `/proc/cmdline`
is read (it reports size 0, so read it as a stream).
