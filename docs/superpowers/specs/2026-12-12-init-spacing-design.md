# Blank lines around init's additions

## Why

The user opens limine.conf after `limen init` to see what it changed. Today `init` adds its lines as one run, with
a blank line only after it:

```
timeout: 5
${CMDLINE}=...
# BEGIN limen kernels
# END limen kernels
# BEGIN limen snapshots
# END limen snapshots

/Windows
```

Bunched up like this, the marker comments are hard to tell apart from each other and from the options above. The
README and SPEC examples of a hand-written limine.conf already put a blank line between each part. `init` should
write the same layout:

```
timeout: 5

${CMDLINE}=...

# BEGIN limen kernels
# END limen kernels

# BEGIN limen snapshots
# END limen snapshots

/Windows
```

## What changes

Only the blank lines around what `init` adds. Where the lines go is unchanged: before the first menu entry, above the
comment lines directly above it, above an existing snapshots BEGIN marker, or at the end of the file. When only the
macro is missing it still goes directly above `# BEGIN limen kernels`, now with a blank line between them.

The parts `init` adds are the macro line, the kernels pair and the snapshots pair. The rules:

- One blank line between each two parts it adds.
- One blank line between what it adds and the line before it, unless that line is already blank or there is no line
  before it (the start of the file).
- One blank line between what it adds and the line after it, unless there is no line after it (the end of the file).
  The line after is always an entry, a comment or a marker, never blank.
- A line holding only spaces, tabs or a carriage return counts as blank, since Limine strips those.
- Everything already in the file stays byte for byte, and no two blank lines end up next to each other unless they
  already were.

## Non-goals

- `sync`'s error hint ("add these lines before the first entry") keeps its lines together. A blank line in the middle
  of an error message would read as its end. (my call)
- No blank lines inside the blocks. `sync` owns those and this change does not touch it.
- No release note. The user called it a cosmetic change.

## Approaches

There was one sensible way: keep the insertion points and add the blank lines while splicing. Reformatting the rest of
the file was ruled out, since everything outside the additions stays byte for byte (SPEC §6.2).

## Left to the builder

How the spaced text is built (a separate function or a parameter), as long as `setupLines` keeps its output for the
hint.
