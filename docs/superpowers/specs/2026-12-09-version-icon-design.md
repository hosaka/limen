# limen's icon in the README and in `--version`

## Why

A designer agent drew limen an icon: three stacked "L"s in lime greens, as pixel art with a black outline and a gray
drop shadow. It also drew a logo, a lime slice. limen is a system tool with no desktop entry, so the icon can appear
in two places: at the top of the README, and in a terminal when someone runs `limen --version`. The user also asked
for a shimmer when the icon is drawn.

## Goals

- **README:** the icon appears centered at the top, the way ~/Code/gez/README.md shows its logo.
- **`--version` with a person at a terminal:** limen draws the icon on stderr as colored pixel art, plays a shimmer
  across it once, and then prints the version line on stdout.
- **`--version` anywhere else:** the output stays exactly `limen <version>` on stdout and nothing on stderr. This
  covers pipes, `$(…)`, `NO_COLOR`, `TERM=dumb` and no `TERM`.

## Non-goals

- Any other use of the icon or the logo: `--help`, desktop files, packaging.
- Sparkles in the animation: the user removed them after the preview.

## Anti-goals

- Delaying or changing `limen --version` in scripts.
- An icon that departs from the designer's pixels. The terminal art is the 16 px variant, pixel for pixel, with the
  shadow as designed.

## Approaches

1. **Half-block pixel art from the 16 px variant** (chosen). Each terminal cell shows two pixels as `▀`/`▄` with
   foreground and background colors, so the 16×16 icon becomes 16 columns by 8 rows. The variant was hand-hinted for
   16 px, so it is the exact pixels at this size. The user approved it from a rendered preview.
2. Letters such as `#`, `@` and `/`: at 16 columns they cannot keep the outline, the three greens and the shadow.
3. The 32 px variant: 16 rows tall, too much for a version banner, and its outline has gaps.

## Decided behaviour

- **Assets:**
  - kept: `limen-icon.svg` (the master, shown in the README), `limen-icon-16.svg` (the source of the terminal art)
    and `limen-logo.svg` (kept for the future);
  - removed: `limen-icon-32.svg`, `limen-logo-16.svg`, `limen-logo-32.svg` and both 256 px PNGs. Nothing uses them,
    and the user agreed to remove the unused variants.
- **README:** replace `# Limen` with `<div align="center">`, `<h1>Limen</h1>` and the icon `<img>`, like gez. The badge
  line stays below the block. The image is 150 px wide, exactly 3 screen pixels per icon pixel: at gez's 140 the
  pixel rows and columns render unevenly (the user chose 150 after the final review).
- **When the icon shows:**
  - stdout and stderr are both terminals;
  - `NO_COLOR` is unset or empty (no-color.org);
  - `TERM` is set and not `dumb`;
  - stderr's terminal is at least 16 columns wide and 9 rows tall: the icon is 16×8 plus an empty line, and in a
    smaller terminal each redraw lands in the wrong place. A size that cannot be read counts as too small. (Added
    after the final review, with the user's agreement.)
- **Colors:** 24-bit when `COLORTERM` is `truecolor` or `24bit`; otherwise the nearest xterm-256 cube colors.
- **Palette** (from the SVG):
  - outline `#000000`;
  - shadow `#aaaaaa`;
  - back L `#4d7c0f`;
  - middle L `#84cc16`;
  - front L `#bef264`.
- **Shimmer:**
  - a diagonal band moves along `x + y`;
  - only green pixels brighten, toward `#f7fee7` (lime-50, from the logo's palette);
  - the band starts at 6 and moves 1.5 per frame while below 22.5: 11 frames, 40 ms apart, about 0.45 s. The band
    reaches the green pixels (x + y from 8 to 20) only between 5.5 and 22.5. So this is the approved preview's
    sweep without its still frames, which the user chose to trim after the final review;
  - it plays once, then the still icon stays;
  - no sparkles.
- **Output order:**
  - the icon, then one empty line, all on stderr;
  - then `limen <version>` on stdout.

## Constraints

- limen's existing rules apply: no distribution names in `src/`, minimal comments, Conventional Commits, `just lint`.
- `--version` is user-facing, so the branch adds one `Added` release note.
- Never run limen on the host. The terminal behaviour is checked in the test VM, under `script` for a pty.

## Left to the builder

- The internal names in the new `src/icon.zig`.
- Where the SPEC and README sentences sit within their sections.
