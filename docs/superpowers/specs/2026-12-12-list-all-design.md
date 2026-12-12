# `list --all` design

## Why

The user's limine.conf holds limen's kernels and snapshots blocks and two hand-written Windows entries, one `efi` and
one `efi_boot_entry` from `limen scan`. Limine boots the first entry it shows unless `default_entry` or
`remember_last_entry` says otherwise, and with mkinitcpio, Arch and Debian next on the roadmap, more entries will share
the file. Plain `list` shows only limen's entries. `list --all` shows the whole menu in Limine's order, so the user
can see where limen's blocks sit and which entry boots by default without reading limine.conf by eye.

## Goals

1. `limen list --all` prints everything plain `list` prints, then a `menu` section: every top-level entry of
   limine.conf in file order, with its title and its protocol, or its sub-entry count for a directory.
2. A row whose entry sits inside limen's kernels or snapshots block says so. An empty block still shows where it sits.
3. Rows are numbered the way Limine counts a numeric `default_entry`.
4. With neither `default_entry` nor `remember_last_entry: yes` in limine.conf, the entry Limine selects at startup is
   marked `default`.
5. With either set, the section header shows the value and no row is marked.

## Non-goals and anti-goals

- No check of the entries' files, paths or hashes.
- No resolving of a `default_entry` value, index or path, and no reading of EFI variables (`LimineLastBootedEntry`,
  the Boot Loader Interface's `LoaderEntryDefault` and `LoaderEntryOneShot`).
- No sub-entry rows. The snapshots section already lists the snapshot entries.
- No validation of limine.conf. A file Limine would refuse is shown as far as it reads, with no warning.
- Plain `list` stays byte for byte as it is.
- `list --all` writes nothing, takes no lock and needs no root, like `list`.

## Approaches

**The default entry** (the user's pick: A).

- A. Mark the default only when neither option is set. Otherwise show the option's value in the header and number
  the rows as Limine counts, so `default_entry: 3` can be matched by eye. Chosen: the simplest, and it never marks
  an entry it is not sure of.
- B. Also resolve `default_entry` and mark that row. Rejected: a path value brings `\/` escapes, `#N` for duplicate
  titles and paths into directories, which is Limine's own resolution redone, for a case the numbers already cover.
- C. Also read the EFI variables for the answer on this boot. Rejected: the most code, and meaningless under
  `--root`.

**The fit with plain `list`** (the user's pick: append, named `--all`).

- Append a `menu` section after everything plain `list` prints. Chosen: it is what "all" says, and it shows limen's
  view (what `sync` would write) next to the file's view (what is there now).
- A `--menu` flag printing only the config line and the menu. Rejected: shorter, but a second view with its own
  header for the same command.

**Sub-entries** (my call). Top level only, with a directory's sub-entry count in place of a protocol. The full tree
would repeat the snapshots section and make the view long.

**Where the code goes** (my call, the one sensible way). A new pure module `src/limine_menu.zig` reads the menu,
`list.zig` renders the section and `list_command.zig` reads limine.conf. `limine_conf.zig` stays the marker contract
that `sync` relies on. Keeping the entry reader out of it leaves `sync`'s path untouched.

## Design

### Reading the menu

The rules follow Limine 12 (CONFIG.md, `common/lib/config.c` and `common/menu.c` on the v12.x branch):

- Limine drops every `\r`, the leading blanks (spaces and tabs) of each line and its trailing blanks before parsing.
  limen reads lines the same way.
- A line whose first non-blank character is `/` starts an entry. Its number of leading `/` is its depth, 1 for the
  top level. A `+` right after the slashes makes a directory expanded at startup. Blanks after that are skipped, and
  the rest of the line is the title.
- An entry's body is the lines up to the next entry line. An entry is a directory when the next entry line is one
  level deeper. Its direct sub-entries are the entries one level deeper up to the next entry at its own depth or
  above. The sub-entry count shown for a directory counts only those Limine shows (my call), so it matches the
  jump in the numbers after an expanded directory.
- An option is a body line that starts with the option's name in any case, followed by `:`. The first such line
  counts. Its value is the rest of the line without leading and trailing blanks.
- The global options are the lines before the first entry line. A `default_entry` or `remember_last_entry` after it
  belongs to an entry and is ignored. `init.globalOption` already reads globals this way.
- `remember_last_entry` counts as set when its value is `yes` in any case. `default_entry` counts as set whenever it
  is present, even with an empty or unusable value, as Limine treats it.
- Macros are not expanded. A title or protocol with `${NAME}` in it is shown as written.
- A sub-entry without a parent at the level above (`//x` before any top-level entry, `///x` right after a top-level
  one) makes Limine refuse the file. `list --all` skips it and everything nested under it (my call, so the fuzz
  test has a rule to hold).

**Hidden entries.** On UEFI, Limine hides an entry that is not a directory when its `protocol` is exactly `bios` or
`bios_chainload` (compared with case, as Limine does) or its `if_fw_type` is anything but `UEFI` (in any case). limen
runs only on UEFI machines, so such a row gets no number and the note `hidden on UEFI`. Directories are never hidden.
`if_arch` and `if_loader_arch` are not evaluated: they are rare, and limen would have to know the architecture of the
CPU and of the Limine binary (my call).

**Numbering.** Limine's index counts the entries it shows: every visible top-level entry and, for a `/+` directory,
its visible sub-entries, recursively through `+` sub-directories. A collapsed directory's sub-entries do not count.
Each numbered row carries that index. After an expanded directory at 2 with 3 visible sub-entries, the next row is 6.

**limen's blocks.** The marker spans follow the rules `limine_conf.parse` applies to the markers (each marker line
once, BEGIN before END, the two blocks apart), without its checks of the macro line and of the kernels block: a file
with only a snapshots pair still gets its snapshots tag. A row whose entry line lies inside a span carries the tag
`limen kernels` or `limen snapshots`. A block with no top-level entry line inside gets a row of its own at its place,
with no number, its tag and the note `empty`. When the markers break those rules, no row is tagged and no block row is
shown, since `sync` reports the problem.

**The default mark.** When neither option is set, row 1 gets the note `default`, or `default, directory` when it is a
directory: Limine selects a directory at startup but never boots it on its own. With no visible entry, nothing is
marked.

### Output

The header is `menu`, or `menu, default_entry: 3`, `menu, remember_last_entry: yes`, or with both set
`menu, remember_last_entry: yes, default_entry: 3` (the order in which Limine consults them). The values are flattened
as the snapshot descriptions are: control characters become spaces. An empty `default_entry` shows as
`menu, default_entry:`, with no trailing blank.

Each row has the number (right-aligned), the title, the protocol as written or `1 sub-entry` / `N sub-entries` for a
directory (`no protocol` for an entry without one), the block tag and the note. The columns are aligned like the
snapshots section's, and no line has trailing blanks. Titles are flattened like descriptions and not cut.

On the user's machine:

```
menu
  1  Void Linux              linux            limen kernels    default
  2  Void Linux snapshots    2 sub-entries    limen snapshots
  3  Windows                 efi
  4  Windows Boot Manager    efi_boot_entry
```

With the edge cases, for this limine.conf:

```
default_entry: 3
/+Other distros
//Arch
    protocol: linux
//Debian
    protocol: linux
# BEGIN limen kernels
/Void Linux
    protocol: linux
/Void Linux (older kernels)
//6.18.66_1
    protocol: linux
# END limen kernels
# BEGIN limen snapshots
# END limen snapshots
/Old BIOS
    protocol: bios
/Windows
    protocol: efi
```

```
menu, default_entry: 3
  1  Other distros                2 sub-entries
  4  Void Linux                   linux            limen kernels
  5  Void Linux (older kernels)   1 sub-entry      limen kernels
                                                   limen snapshots   empty
     Old BIOS                     bios                               hidden on UEFI
  6  Windows                      efi
```

The jump from 1 to 4 shows that entry 3, Debian, sits inside the expanded directory. Without the `default_entry`
line, row 1 would read `default, directory`.

### Reading limine.conf and failures

`list --all` reads limine.conf whether or not snapshot support is active. Plain `list` reads it only for the snapshots
section.

- With no limine.conf found, the config line already says so and there is no menu section.
- Without root, a permission error on limine.conf makes the section one line, `  could not read <path>: <reason>,
  re-run as root to see the menu`, and the rest prints, as for the snapshots.
- As root, or for any other read failure, `list --all` fails naming the file, as `list` does.

Under `--root` the menu is the target's limine.conf, and the hidden rule still assumes UEFI.

The menu shows the file as it is now. The kernels and snapshots sections show what `sync` would write. The two differ
until the next `sync`, after a kernel install for example.

### Command line

`--all` applies to `list` only, and anywhere else is the usage error `'--all' only applies to list`, as `--force`
is. No short form (my call: of limen's command flags only `--yes` has one). The help's `list` line gains
`--all also shows every entry of limine.conf in Limine's menu order.`

### Tests

- `limine_menu.zig` unit tests, one per rule above: leading blanks and CRLF, `/+`, directories and sub-entry counts,
  numbering through nested expanded directories, both hidden rules and their case handling, globals before the
  first entry only, `remember_last_entry: no`, skipped orphans, block tags, empty blocks, broken markers.
- `list.zig` render tests: the two examples above, the three header forms, no trailing blanks. The existing tests keep
  pinning plain `list`.
- `list_command.zig`: `--all` on a populated tree, the could-not-read line without root, no limine.conf.
- `cli.zig`: `--all` parses for `list` and is a usage error elsewhere.
- A fuzz test named `fuzz: <behavior>` at the end of `limine_menu.zig`, per `test/fuzz/README.md`. It draws lines
  with `fuzz_support.lines` from fragments such as entry lines at depths 1 to 3 with and without `+` and leading
  blanks, `protocol:` with `linux`, `efi`, `bios`, `BIOS` and `bios_chainload`, `if_fw_type:` with `UEFI`, `uefi`
  and `BIOS`, `default_entry:`, `remember_last_entry: yes` and `no`, `comment:`, the four marker lines, `#` comments
  and blank lines. It keeps the whole drawn input most of the time, since cutting every input at a random length made
  scan's fuzz test miss a planted bug. Rules that hold for every input: rows are in file order, numbers start at 1 and
  strictly increase, hidden rows have no number, at most one row is marked and only when neither option is set, only
  rows inside a span are tagged, and the rendered section has one line per row plus the header, with no control
  characters and no trailing blanks. Plant a bug once to see the fuzzer find it.
- No VM scenario (my call): `list --all` only reads, and the tests above cover it.

### Docs and notes

- SPEC 6.2: besides the markers and the macro, limen reads the entry lines and the two global options for
  `list --all`, and never writes from them.
- SPEC 10: `--all` on the `list` line of the command sketch, and a `list --all` paragraph with the first example, the
  hidden rule and what is not resolved (`default_entry` values, `LimineLastBootedEntry`, `LoaderEntryDefault` and
  `LoaderEntryOneShot`, `if_arch` and `if_loader_arch`). One line notes that with `remember_last_entry`, Limine
  expands the directories on the path to the remembered entry, so on that boot the numbers can differ from the ones
  `list --all` shows.
- README: a short `list --all` example next to the note on `default_entry` and `remember_last_entry` under
  "Setting up limine.conf" (my call). The README has no list section of its own.
- Release note: `changie new --kind Added`.

## Left to the builder

Column spacing and wording polish within the drafts above, where the global-option reader lives (`init.zig`'s
`globalOption` already follows Limine's rule), how the marker spans are found without the macro line, and the fuzz
test's exact checks.
