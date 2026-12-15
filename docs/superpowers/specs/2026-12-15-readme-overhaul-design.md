# README overhaul design

Date: 2026-12-15

## Intent

limen does what limine-entry-tool and limine-snapper-sync do, so the README should stop being a manual and start
being an introduction. Today it is 450 lines of inner workings, exceptions and a table of files. The reader it is
for is someone who runs Limine and is weighing limen against Zesko's tools: they want to see what limen does, why
it is worth it, how to set it up on their distribution and how to use it day to day. Everything else moves to short
topic pages under `docs/`, and the SPEC stays the reference for edge cases.

## Goals

- A README that introduces and gets a user going: a centered header with badges and two demo GIFs, features,
  install, one setup section per supported distribution, the main usage, and links to the docs.
- Two real recordings from the Void VM, one for snapshots and one for kernels, shown side by side.
- A Prior Art section that credits Zesko and both tools in full.
- Nothing the README drops is lost: it lands in a `docs/` page or is already in the SPEC.
- limen's messages that point at documentation point at the page that has it.

## Non-goals

- No new feature and no behavior change, apart from the text of one message.
- No migration help, from other tools or between limen versions.
- No change to the release binary. It stays one `ReleaseSafe` binary with debug info. The user may ship separate
  debug and release builds later.
- No re-testing of the setup steps and no extra VM work beyond the demo recording. The user said so: this is a README
  overhaul. Commands keep their wording where they exist today, and CI keeps running the existing scenarios. The
  hosaka.cc package path is the user's own release flow, which they check themselves.
- No documentation for workflows nobody uses yet.

## Anti-goals

- A README that still reads like a manual, with paragraphs of exceptions and refusals.
- Wording that sets limen against Zesko's tools. They are "not compatible with limen and must not be used together".
- A demo with made-up output or a mock-up of Limine's menu.
- Author-specific material: no `doas`, fish functions, personal mirrors or machine details. The public hosaka.cc
  xbps repository is not author-specific: anyone can add it.

## Constraints

- The README renders on Forgejo (code.hosaka.cc, primary) and on the GitHub mirror. Only GIF plays on both from a
  file in the repository, as GitHub strips `<video>` tags that point at repository files. HTML stays within what
  both keep: `<div align="center">`, `<table>`, `<img>`, `<a>`, `<br>`.
- AGENTS.md: present tense, go easy on semicolons, Conventional Commits, a changie note for a user-facing change
  only.
- README examples may use `sudo`. limen's own messages say "as root".
- The demo reuses the Void VM image as it is. Nothing under `test/vm/void/` that the recipe hash covers changes.
- Badges come from shields.io. code.hosaka.cc filters crawlers, so the release badge can't be checked from here.
  The user checks it in the PR.

## Approaches (demo GIFs)

1. **Film the VM's own screen (chosen).** A script boots the Void test image without a display, types each command
   into the console with QEMU's `sendkey`, presses the keys in Limine's menu, and takes screenshots with QEMU's
   `screendump` (checked: it works with `-display none`). ffmpeg turns the frames into a GIF. Everything on screen is
   real, including Limine's menu with the snapshot folder, and it is one look from start to end. Costs a recording
   script and a recipe.
2. **VHS (Charm's scripted terminal recorder).** Real output over SSH in a styled terminal window, but the reboot
   and Limine's menu could only be spliced-in screenshots, so the GIF would switch looks midway. Needs VHS, ttyd and
   a headless Chromium.
3. **Hand-made frames** (an asciinema file written from copied output, rendered with agg). Quickest once, but the
   menu is a mock-up and the output drifts from limen's.

t-rec was ruled out: it records a window on a real desktop, so it can't run headless.

The user picked 1, on the condition that the TianoCore logo OVMF draws at power-on never appears.

## Design

### README layout

```
<div align="center">
  # Limen
  [logo]
  Description paragraph (today's text), ending "... replaces limine-entry-tool and limine-snapper-sync,
  in under 2 MB stripped!"
  [badges]
  | Snapshots     | Kernels     |
  | snapshots.gif | kernels.gif |
</div>

## Features
## Requirements
## Install
## Setup
### Void Linux
### Arch Linux
### CachyOS
### Other distributions
## Usage
## Documentation
## Prior Art
# AI Use      (unchanged)
# Mirrors     (unchanged)
```

Target: around 200 lines, from 453.

**Header.**

- The description paragraph is today's paragraph under the logo, kept as it is. The claim "in under 2 MB stripped!"
  is the user's, and the wording is precise on purpose: the release binary keeps debug info (8.4 MB, a 2.3 MB
  download), and stripped, as xbps-src and makepkg install it, it is 1.5 MB.
- Badges, all `style=flat` to match the AI:W badge, in this order:
  - release: `https://img.shields.io/gitea/v/release/hosaka/limen?gitea_url=https://code.hosaka.cc`, linking to
    `https://code.hosaka.cc/hosaka/limen/releases/latest`
  - CI: Forgejo's own workflow badge, `https://code.hosaka.cc/hosaka/limen/actions/workflows/ci.yml/badge.svg?branch=main`,
    linking to the workflow's runs
  - OS: static, label `OS`, message `Void | Arch | CachyOS`
  - arch: static, label `arch`, message `x86_64`
  - license: static, `GPL-3.0-or-later`, linking to `LICENSE`
  - Zig: static, `Zig 0.17` with the `zig` logo, linking to ziglang.org
  - AI:W: the existing badge, unchanged
- GIF table: an HTML table with the headers "Snapshots" (left) and "Kernels" (right). Each `<img>` is wrapped in a
  link to its file, so a click opens the GIF at full size, which matters because the table halves its width.

**Features.** Six or seven one-line bullets:

- Kernel entries in sync with the installed kernels: the newest at the top, the others in a folder. limen only
  touches its own marker blocks in limine.conf.
- Bootable snapper snapshots: read-only with a RAM overlay, booting their own kernel and initramfs from a
  deduplicated store on the ESP that Limine checks by hash.
- Rollback in one command, with `--undo`.
- Secure Boot: enrolls the new limine.conf hash and signs again with sbctl.
- Dual boot: `limen scan` prints entries for the other systems in the firmware's boot menu.
- `--dry-run` for every change, and a single static binary with no runtime.
- Tested: every feature has scenarios in Void and Arch VMs that boot through Limine, and limen's readers are fuzzed.

**Requirements.** A short list: x86_64 UEFI booting Limine, the ESP at `/boot` holding the kernels (or `esp` in
`/etc/limen.conf`), and for snapshot entries btrfs, snapper and an initramfs from dracut or mkinitcpio. Kernel file
layouts and the `rootflags` details move to `docs/`.

**Install.** The release archive for any distribution (one `tar` command into `/usr/local`), then building from
source with Zig 0.17.1. It says Void users have a package, see Void Linux below.

**Setup.** One self-contained numbered list per distribution, so a reader follows their own section only. Each list
holds its copy steps (what "Files in dist/" holds today) and ends with `sudo limen init`, `limen sync --dry-run` and
`sudo limen sync`, with the snapshot extras as the last step.

- **Void Linux.** First option: the hosaka.cc xbps repository.

  ```sh
  echo "repository=https://hosaka.cc/void/current" | sudo tee /etc/xbps.d/42-hosaka.conf
  sudo xbps-install -S limen
  ```

  with the key fingerprint xbps asks to confirm, `d4:fe:01:8b:18:0e:5c:ea:25:00:50:a5:b5:77:78:2c`. The package
  installs the kernel hooks, the snapper plugin, the dracut snippet (to `/usr/lib/dracut/dracut.conf.d/`) and
  `/etc/limen.conf`. Second option: the release archive, then copy the two kernel hooks (`post-remove` kept a
  symlink), and for snapshot entries the dracut snippet and the snapper plugin. Then rebuild the initramfs for the
  overlay (`sudo xbps-reconfigure -f <kernel package>`), `limen init`, `limen sync`.
- **Arch Linux.** Today's steps, tightened: the release archive, the two pacman hooks, the ESP at `/boot` (with the
  kernel installed again if it was installed before), init and sync, then the snapshot extras (limen's mkinitcpio
  hook and drop-in with `mkinitcpio -P`, or the dracut snippet, and the snapper plugin). One line links the step
  before a first rollback in `docs/rollback.md`.
- **CachyOS.** The one exception to self-contained lists: it stays "Arch plus differences", referring to Arch's
  steps by number, because its steps slot in between Arch's. It keeps today's order, which is the order checked on a
  CachyOS image: disable limine-snapper-sync's service, delete its drop-in, remove both packages, install both
  kernels again, move `/.snapshots` into a top-level `@snapshots` (the commands live in `docs/rollback.md`), then
  Arch's steps, with `secure_boot = yes` before Arch's `init` step for a Secure Boot setup from limine-entry-tool,
  and after it the `sed` that deletes `default_entry` and `remember_last_entry`, followed by `sudo limen sync`.
  Today's commands stay word for word.
- **Other distributions.** One paragraph: have the package manager run `limen kernel-hook`, and the kernels must
  fit one of the two layouts in `docs/configuration.md`.

**Usage.** A commands table with the commands people type (`sync`, `list`, `init`, `capture`, `eliminate`,
`restore-kernels`, `verify`, `rollback`, `scan`), without the hook entry points, and a line that every changing
command takes `--dry-run` and `limen --help` lists the options. The options table goes. Then four short parts, each
a few lines with a link to its page:

- Snapshots: the plugin gives each new snapshot an entry, the entries sit in a folder in Limine's menu, and
  `capture` and `eliminate` add or remove one by hand. A trimmed `limen list` example.
- Rolling back: `sudo limen rollback 12`, reboot, `sudo limen rollback --finish`, and `--undo` if it went wrong.
- Dual boot: `limen scan`, paste what you want into limine.conf.
- Secure Boot: one paragraph on what `secure_boot = yes` does.

**Documentation.** One line per `docs/` page, and the SPEC as the full reference.

**Prior Art.** Credits Zesko (https://gitlab.com/Zesko) for limine-entry-tool and limine-snapper-sync, with links,
and says what limen learned from each, taken from SPEC §2's table: from limine-entry-tool the kernel entries, BLAKE2
hashes on paths, the limine.conf backup, copying the EFI binary from the limine package, the firmware entry scan and
config enrollment signed by sbctl, and from limine-snapper-sync the snapshot entries, the deduplicated store on the
ESP, the space limit, the snapper plugin actions, booting snapshots with an overlay, restoring kernels and the
replace method of rollback. Warm and neutral, no comparison table.

### docs/ pages

Each page is short and starts with one sentence that says what it covers. Present tense, written for users.

| Page | Covers | From |
|---|---|---|
| `docs/configuration.md` | limine.conf: the marker blocks, the command line macro, what `init` adds and doing it by hand, `rootflags=subvol=` on btrfs, `default_entry` and `remember_last_entry`, the kernels block example, `list --all`, the two kernel file layouts. `/etc/limen.conf`: every setting, one or two lines each with its default, in the order of `dist/limen.conf` | README "Requirements", "Setting up limine.conf", `dist/limen.conf`, SPEC §11 |
| `docs/snapshots.md` | what a snapshot entry is, what it needs, how the plugin captures, the store, `max_entries`, `reserve`, `skip_types`, `capture` and `eliminate` by hand, `limen list` output, booted into a snapshot, checking the store with `verify`, turning entries off | README "Snapshot entries", "Checking the store" |
| `docs/rollback.md` | what `rollback` does and needs, moving a nested `/.snapshots`, replacing systemd's `/var/lib/machines` and `/var/lib/portables`, the rollback, `--finish` and `--undo`, things to know, a rollback done by hand | README "Rolling back to a snapshot" |
| `docs/btrfs-and-snapper.md` | a btrfs layout that suits limen and containers, why nesting subvolumes in `@` hurts rollback, why `snapper rollback` doesn't fit this layout, and an example snapper setup | memory (saved for this overhaul), SPEC appendix 17.6 rewritten for `sh` and `sudo` |
| `docs/secure-boot.md` | the whole of today's Secure Boot section | README "Secure Boot" |
| `docs/dual-boot.md` | `scan` in full: what it skips, `efi` against `efi_boot_entry`, BitLocker, `--protocol`, the two things to know | README "Dual boot" |
| `docs/troubleshooting.md` | undoing a limine.conf change with `limine.conf.old`, the log and `log = syslog`, a failing snapper plugin, kernels changed while booted into a snapshot, a power cut during a rollback, a removed Void kernel keeping its entry until `vkpurge` | README "Commands" notes, "Snapshot entries", "Files in dist/", "Rolling back" |
| `docs/development.md` | today's Development section, plus a short paragraph: every feature has VM scenarios that boot through Limine on Void and Arch and catch regressions, and fuzz tests cover the readers. Links to `test/vm/README.md` and `test/fuzz/README.md` | README "Development" |

**btrfs-and-snapper.md in more detail**, from the items saved for this overhaul:

- The layout: `@` at `/` (named by `rootflags=subvol=/@`), `@snapshots` as a top-level sibling at `/.snapshots`,
  `@home`, `@varlog`, top-level siblings for caches and for each container runtime in use (`/var/lib/docker`,
  `/var/lib/incus`, `/var/lib/containers` for rootful podman, rootless podman already lives in `@home`). Never nest
  subvolumes in `@`, leave the default subvolume at 5 (no `set-default @`), keep the package database inside `@` so
  it rolls back with the files it describes.
- Why it matters: Docker's btrfs driver and an Incus btrfs pool make a subvolume per layer or instance. Inside
  `@`, those stay in `@.old`, `rollback` warns once per subvolume and `--finish` refuses until they move. With
  overlay2 inside `@`, container volumes roll back with the root. Runtimes kept outside don't roll back their data,
  but their binaries do, so expect to upgrade one again (Incus refuses a newer database) after a rollback across an
  upgrade.
- `snapper rollback` uses `set-default`, while the boot line names `@`, so it doesn't work with this layout. Use
  `limen rollback`.
- The snapper setup example from SPEC 17.6, in `sh` with `sudo`: only the `root` config, pre/post pairs around
  updates (`snapper create --command` on Void, snap-pac on Arch), `skip_types = post`, a daily timeline, manual
  snapshots before risky changes.

### Messages

- The rollback refusal for snapshots nested in the root says `see limen's docs/rollback.md` in place of
  `see limen's README`. It changes in `src/rollback_command.zig`, in `testdata/sync/rollback-snapshots-inside.case`,
  in the two VM scenarios that assert it (`test/vm/void/scenarios/rollback-from-normal-boot.sh`,
  `test/vm/arch/scenarios/rollback-nested-snapshots.sh`) and in SPEC §8.11. A changie note, kind `Changed`.
- The refusal for an initramfs without the overlay keeps `see limen's README`: the overlay steps stay in each
  distribution's setup in the README.
- `dist/limen.conf`'s comment on `secure_boot` names `docs/secure-boot.md` in place of the README's section. The file
  is installed, so this one is user-facing too. It goes in the same changie note.

### The docs ship with limen

Both pointers above name a page by its path, so the page has to be on the user's machine. `.forgejo/scripts/package.sh`
copies the top-level `docs/*.md` (the user pages and the SPEC, not `docs/superpowers/`) to `share/doc/limen/docs/` in
the release archive, next to the README and LICENSE it copies today. A changie note, kind `Added`. The user adds the
same to the xbps template later, outside this work.

### Other pointers to update

- SPEC: every "the README's ..." pointer moves to the new place, including the links to
  `../README.md#rolling-back-to-a-snapshot` (§8.11, appendix 17.5). §3.2 to §3.5 name the new setup sections. The
  intro's "the edge cases and exceptions that the README leaves out" covers `docs/` too. The rest of the SPEC stays.
- `test/vm/lib.sh` and `test/vm/arch/lib.sh`: the comments that say "the README's step" or "as limen's README says"
  name the docs page. `test/vm/README.md` likewise, where it describes `secure-boot-turn-off`,
  `rollback-other-kernels` and `rollback-nested-snapshots`.
- Commands that move from the README to a docs page move word for word, so the harness functions that mirror them
  (`arch_move_snapshots_out`, `arch_replace_nested_subvolumes`, `vm_secure_boot_switch_on`) stay true.
- The CHANGELOG and `.changes/` stay as they are: they are history.

### Demo GIFs

**Output.** `assets/demo/snapshots.gif` and `assets/demo/kernels.gif`, committed. Each about 20 to 35 seconds and at
most about 3 MB.

**Look.** The VM's console, and Limine's menu in the same size of type:

- 1280x800, OVMF's default mode, which Limine keeps for its menu and hands on to the kernel, since limen's entries
  set no `resolution`. Limine's `term_font_scale: 2x2` doubles its 8x16 font to match the console's.
- The console in the kernel's built-in 16x32 Terminus font, `fbcon=font:TER16x32` on the command line (Void's
  kernel has `CONFIG_FONT_TER16x32=y`). That gives 80 columns, enough for `limen list`.
- The kernel keeps `console=ttyS0` and adds `quiet`, so boot messages go to the serial log and the screen stays
  clean.
- The `tester` user is logged in on tty1 with a `$` prompt and uses `sudo`, as the README does.
- Limine's menu shows limen's entries only: the image's hand-written entry is removed during the setup.

**What each one shows.** Both start with `cat /etc/os-release | rg NAME`.

- Kernels: `limen list` (one kernel, with `sudo` if without root the snapshots section would show its
  permission line), `sudo xbps-install -y linux6.12` (the kernel hook runs), `limen list` (two
  kernels), `sudo reboot`, then Limine's menu: "Void Linux" at the top and the "Void Linux (other kernels)" folder,
  opened to show 6.12. The image has linux6.18 installed and linux6.12 in its local repository.
- Snapshots: `sudo snapper create -d "before update"`, `sudo limen list` (the snapshot has an entry), `sudo reboot`,
  then Limine's menu: open the "Void Linux snapshots" folder and boot the snapshot. After the boot, `sudo limen list`
  (the first line says it booted the snapshot), `sudo limen rollback`, the plan, `y`, and limen's closing message
  held for a few seconds.

**How it records.**

- A setup over SSH that the GIF doesn't show: install limen built from the tree and the files of `dist/` as the
  scenarios do, the dracut snippet with the initramfs rebuilt, `limen init` with the snapshots block, the Limine and
  command line settings above, autologin for `tester` on tty1, a sudoers rule for `tester`, the local repository as
  an xbps repository so the filmed `xbps-install` needs no `-R`, `rg` on the `PATH`, then a reboot. All of it
  happens before the snapshot is taken, so the snapshot boot looks the same.
- Typing: QEMU's `sendkey` through the monitor socket, character by character at a typing pace.
- Frames: `screendump` about 10 times a second while the camera runs. The camera stops after the Enter of
  `sudo reboot` and starts again when Limine's menu is up, and stops again after the Enter that boots an entry until
  the prompt is back. So the TianoCore logo and the boot never appear. Long stretches where the screen doesn't change,
  such as dracut building an initramfs, are cut down to about a second.
- ffmpeg builds the GIF with a generated palette, scaled down if that keeps it under the size target.
- The script lives in `test/vm/demo/`, and a `just vm demo <snapshots|kernels>` recipe wraps it. It runs by hand when
  limen's output changes, never in CI. Re-recording replaces the GIFs in `assets/demo/`.

## Left to the builder

- The prose of the README and the docs pages, within the layout and lengths above.
- The recording mechanics: the `sendkey` character map, how the script knows a command finished (for example a
  prompt hook that touches a file the script polls over SSH), how it knows Limine's menu is up, the frame rate, the
  scale and palette options, and how the camera's stops and starts are implemented.
- Whether `vm_start` grows a monitor socket for every run or the demo starts QEMU itself.
- How `rg` gets into the VM. The host's binary needs `libpcre2-8`, so copy the library along if the image lacks it,
  or fall back to building the frames with the image's own tools. Not by changing the image recipe.
- Which Limine keys open a folder and boot an entry.

## Calls made in this design (for the user to check)

- The badge list beyond the user's three: CI, license and Zig, all `style=flat`.
- The commands table keeps only typed commands, and the options table goes in favor of `limen --help`.
- Development moves to `docs/development.md`, and the README carries the "tested" claim as a Features bullet.
- The overlay refusal keeps pointing at the README, only the rollback refusal changes, with a `Changed` note.
- The archive ships the top-level `docs/*.md`, SPEC included, and leaves out `docs/superpowers/`.
- The snapshot GIF ends at the rollback's closing message, without the reboot after it.
- CachyOS stays "Arch plus differences" in today's checked order, the one exception to self-contained lists.
- The design doc is committed on a branch, not on `main`, which holds the unpushed Secure Boot merge.
