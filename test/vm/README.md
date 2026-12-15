# VM tests

The acceptance tests run limen inside a QEMU virtual machine. The machine boots from UEFI firmware (OVMF) into
Limine, the way a real install does, and each scenario drives limen and the kernel hook over SSH, then checks
`limine.conf` and, where it matters, reboots into the entries limen wrote. Everything happens on a copy of a disk
image, with QEMU's network restricted to a forwarded SSH port on 127.0.0.1. The tests never touch the boot
setup, the EFI variables or the disks of the machine that runs them. The firmware is OVMF's Secure Boot capable
build, and an image's variables hold no keys, so Secure Boot is off until a test enrolls some.

There is an image per distribution. Each has an EFI system partition mounted at `/boot`, Limine with a
hand-written entry in `/boot/EFI/limine/limine.conf`, a btrfs root in the subvolume `@` and a `tester` user. No
image holds limen or the files of `dist/`: the scenarios install them.

- `void`: a Void Linux install with two kernels, one installed and one in a local package repository inside the
  image. snapper and dbus are installed: the config `root` for `/` (`ALLOW_USERS="tester"`) is copied from
  snapper's default template onto the existing `@snapshots` mounted at `/.snapshots`, `SNAPPER_CONFIGS="root"` is
  set in `/etc/conf.d/snapper`, and the runit service `dbus` is enabled, which starts `snapperd` on demand. A small
  empty FAT partition after the root partition, `/dev/vda3`, stands in for the ESP of another system. sbctl is
  installed, with no keys created.
- `arch`: an Arch Linux install with mkinitcpio, systemd-networkd, snapper and snap-pac. The config `root` for `/`
  (`ALLOW_USERS="tester"`) is copied from snapper's default template onto the existing `@snapshots` mounted at
  `/.snapshots`, and `SNAPPER_CONFIGS="root"` is set in `/etc/conf.d/snapper`. snap-pac's hooks take no snapshot
  until `/etc/snap-pac.ini` sets `snapshot = True` for `root`, which `arch_snap_pac_on` does. The image's `linux` is
  the newest version in the Arch Linux Archive that is older than the mirror's, so that the mirror's can upgrade it in
  place. The packages of the installed `linux`, `limine` and `mkinitcpio` stay in pacman's cache, for a reinstall
  without the network. The local package repository `/opt/limen-test/repo` holds the mirror's `linux`, `linux-lts`,
  `dracut` and `tree` with the dependencies the image lacks. The scenarios install from it with
  `pacman --config /opt/limen-test/pacman.conf`, which names that repository alone, since they have no network.
  sbctl is installed, with no keys created.

The commands below run from the repository root.

## Requirements

- `qemu-system-x86_64` and `qemu-img`
- the OVMF firmware files `OVMF_CODE.secure.4m.fd` and `OVMF_VARS.4m.fd` (the `edk2-ovmf` package on Void)
- an `ssh` and `scp` client
- write access to `/dev/kvm`
- Zig, to build limen before each run
- bash 5.1 or later

Building an image needs more, and root, which `build.sh` asks for through `sudo` or `doas`: `sfdisk`,
`losetup`, `mkfs.vfat`, `mkfs.btrfs`, `ssh-keygen`, `chroot` and the other tools `build.sh` checks for at the
start. The Void recipe also needs `xbps-install` and `xbps-rindex`, and builds on a Void host or in a Void
container. The Arch recipe needs `curl`, `sha256sum`, `zstd` and `tar` instead, and runs pacman from Arch's
bootstrap tarball, so the host needs no pacman.

## Getting an image

An image is named after a hash of its recipe (everything under `test/vm/<image>/` except `lib.sh`, the
scenarios, dotfiles and `*~` backups), so editing a scenario does not rebuild it and editing the recipe does. It
lives in `out/vm/<image>-<hash>`.

Building needs root, because it uses loop devices and a chroot. Run `build.sh` as yourself: when it is not root, it
runs itself again through `sudo`, or through `doas` if there is no `sudo` and `/etc/doas.conf` exists, and it
fails if it finds neither. `VM_SUDO` names another command.

```
test/vm/void/build.sh
test/vm/arch/build.sh
```

The build installs the base system, Limine and the kernels from the distribution's repository, boots the result
once to finish the setup inside the VM, and compresses the disk. It takes several minutes. It hands the finished
image and the output directories it created to the invoking user, so the next steps run unprivileged. A failed
build keeps `out/vm/<image>-<hash>.tmp`, including `firstboot.log` if the first boot was reached. The build
mounts the image in a mount namespace of its own, so no mount outlives it, however it ends. A second build or
fetch of the same recipe exits at once while the first runs, because `fetch.sh` takes the same lock. The lock file
`out/vm/<image>-<hash>.lock` may stay behind. A finished build removes the images of other recipes, with their
`.tmp` directories and lock files, so only one image per distribution is kept; `runs/` stays. A recipe that is
being built or fetched is left alone, and a directory that cannot be removed (one left by an earlier root build,
for instance) is reported as a warning.

The Arch build downloads `archlinux-bootstrap-x86_64.tar.zst` from `<mirror>/iso/latest/`, checks it against
`sha256sums.txt` from the same directory, unpacks it and runs its pacman in a chroot on the image, mounted at
`/mnt`, as pacstrap does. pacman checks every package it installs against the Arch Linux keyring. The build
checks the packages it downloads itself, the archive's `linux` and those of the local repository, with
`pacman-key --verify` as well. In the chroot, mkinitcpio's `autodetect` sees the build host's hardware, so the
build names the VM's drivers in `/etc/mkinitcpio.conf.d/10-limen-vm.conf`. The first boot removes that file and
rebuilds the initramfs for the VM, initializes the image's keyring, and fetches the targets of the local
repository with `pacman -Syw` to show that they resolve and verify without the network.

Or download an image that was published for the same recipe:

```
test/vm/fetch.sh void
```

`fetch.sh` needs `curl`, and `FORGEJO_URL` and `VM_IMAGE_OWNER` (see below), or `FETCH_BASE_URL` instead. It
exits with status 3 when no image has been published for the current recipe, and 1 on any other failure. Set
`VM_IMAGE_TOKEN` if the package is private. Like a build, a fetch, or finding the image already there, removes
the images of other recipes.

`publish.sh` needs `curl` and `jq`. After the upload it deletes every other version of the image's package
(`limen-vm-<image>`) from the registry, so only the current recipe's image is kept there. A failed deletion
fails the script, with the new image already published.

## Running the scenarios

As a normal user:

```
test/vm/run.sh void                       # all scenarios
test/vm/run.sh void first-use lock        # chosen scenarios
test/vm/run.sh arch                       # all scenarios of the Arch image
```

`run.sh` builds limen with `zig build -Doptimize=ReleaseSafe`, then for each scenario starts a fresh VM on a
throwaway overlay of the image, copies in the binary and `dist/`, runs the scenario and powers the VM off. The
scenarios run in parallel, each in a VM with one vCPU and 2 GiB of memory, `VM_JOBS` of them at a time: by
default as many as there are CPUs and 2.5 GiB of available memory, whichever is fewer. It reports
`PASS <scenario>` or `FAIL <scenario>` as each one finishes, then how many failed, and exits 1 if any failed. A
passing run leaves nothing behind. A failing one is kept in `out/vm/runs/<image>-<scenario>-<timestamp>-<pid>/`
(with `-2`, `-3` and so on added for a scenario named more than once), with `output.log` (what the scenario
printed), `serial.log` (the guest's console) and the `limine.conf` copies the scenario fetched. The last 40 lines
of both logs are printed on failure. Interrupting `run.sh` stops every VM and keeps the run directories of the
scenarios it cut short.

`test/vm/clean.sh` (`just vm clean`) removes the images of other recipes, as a build does, once the current
recipe has its image. It also removes the run directories in `out/vm/runs/` whose `run.sh` or `shell.sh` has
ended and whose QEMU is gone. A QEMU still running from a killed `run.sh` keeps its directory, which holds its
`qemu.pid`.

For poking around, open a VM with a window and an SSH command to log in as root:

```
test/vm/shell.sh void
```

The VM is discarded when you close it or stop the script. Set `QEMU_DISPLAY` to change the display (the default
is `gtk`).

## Scenarios

The Void scenarios are in `test/vm/void/scenarios/`:

- `first-use`: `limen sync` and `limen init` on a `limine.conf` without the block, dry runs first, then
  `init`, `sync`, a second `sync` and a second `init` that change nothing, checking the file and
  `limine.conf.old` byte for byte at each step.
- `kernel-hook`: reconfiguring the kernel package runs the hook, which fills the block and writes the limen log.
- `kernel-install-remove`: installing linux6.12 adds an entry under the other kernels directory; xbps-remove keeps the entry
  (without the deleted initramfs) and vkpurge takes it and the files away; the VM reboots into the entry limen wrote
  after the install and after the removal.
- `esp-permissions`: with a root-only ESP, `limen sync --dry-run` as the unprivileged user fails with a
  permission error and changes nothing, and succeeds as root.
- `lock`: while another process holds `/run/limen.lock`, the kernel hook reports it and leaves `limine.conf`
  untouched.
- `snapshot-entries`: with the snapper plugin installed, `snapper create`, as root and as `tester`, gives each
  snapshot an entry and a record, both sharing the same two store files; `snapper delete` removes the entries, and the
  store files with the last one. `limine.conf` is checked byte for byte at each step.
- `snapshot-reserve`: with a `reserve` that leaves room for one capture but not two, the capture after an initramfs
  rebuild drops the older entry, and the free space on `/boot`, sampled during each capture, never falls below the
  reserve; with a reserve no capture fits, `snapper create` fails, the snapshot stays without an entry, the limen log
  says why and `limine.conf` is unchanged.
- `snapshot-boot`: with `default_entry` set to a snapshot's entry, the VM reboots into it and `/` is an overlay over
  the snapshot's subvolume, which shows that Limine accepts limen's hash suffixes and path lines. There `limen sync`
  refuses, the kernel hook only warns, `limen list` names the booted snapshot, and no file on the ESP changes but the
  initramfs that dracut rebuilds.
- `esp-shortname-lower`: with `/boot` remounted with `shortname=lower`, so the ESP lists `efi` in lower case, the
  kernels block, a snapshot entry and `limen list` still work.
- `version`: `limen --version` prints only the version line without a terminal, and under a pty draws the icon above
  it; `NO_COLOR`, `TERM=dumb`, a terminal under 16 columns or 9 rows, and a pipe on either stream leave only the
  version line.
- `store-corruption`: with one byte of a snapshot entry's store kernel changed on the ESP and that entry as
  `default_entry`, the VM reboots into Limine's hash mismatch panic and does not come back; the scenario reads the
  console for the message and stops QEMU itself.
- `snapshot-day`: the example snapper setup of the spec's appendix 17.6 through a day: pre/post pairs around
  updates, one of them installing a kernel, the hourly timeline job, and a number cleanup that deletes the older
  pairs. Then the menu has an entry for every snapshot but the `post` ones, and the limen log has no errors.
- `manual-rollback`: the rollback by hand of the spec's appendix 17.5. After a snapshot, the VM boots linux6.12 and
  removes linux6.18, the snapshot's kernel. In that normal boot `limen restore-kernels` refuses and changes nothing.
  In a boot of the snapshot's entry, the snapshot becomes the new `@` and `limen restore-kernels` puts its kernel
  back. The VM then boots that kernel on the new `@` with the snapshot's files, `limen sync` changes nothing, and
  after the initramfs is regenerated it boots again.
- `rollback-from-normal-boot`: `limen rollback N` refuses the nested layout before the same kernel change, and after
  it shows its plan with `--dry-run`, puts `@` back when writing `limine.conf` fails, refuses without a terminal to
  ask on and without `--yes`, then replaces `@`. Until the reboot `sync`, the kernel hook and `--finish` refuse.
  After it the VM runs the snapshot's kernel and files, a second rollback refuses while `@.old` exists, `--finish`
  refuses while `@.old` holds a subvolume or is the default subvolume, then deletes it and the kernel files without
  modules.
- `rollback-from-snapshot-boot`: after the same kernel change, `limen rollback --undo` takes a rollback back before
  the reboot. In a boot of the snapshot's entry, `limen rollback` without a number replaces `@` and the VM boots the
  snapshot's kernel and files. In a second boot of that entry, `--undo` puts the old root back, which boots its own
  kernel again, and `--finish` deletes the copy.
- `power-cut`: the guest is reset through sysrq right after `limen sync` rewrote `limine.conf` and
  `limine.conf.old`, with nothing synced in between, and after the boot both hold what limen wrote and a second
  `sync` changes nothing. A second reset, right after `limen capture` by hand of a snapshot whose entry
  `limen eliminate` took away, leaves the record, the store files and the entry whole.
- `dual-boot-scan`: the stand-in partition gets a copy of Limine as `/EFI/Microsoft/Boot/bootmgfw.efi`, which boots
  the VM's kernel with a marker on its command line, and a firmware entry "Windows Boot Manager" behind the VM's own.
  The entry `limen scan` prints, pasted into `limine.conf`, boots the stand-in through the firmware, and the one
  `limen scan --protocol efi` prints with the partition mounted boots it from Limine, as `BootCurrent` tells. Without
  the mount, the path stays in capitals and scan warns. A second entry with the same description is printed too, an
  inactive one is not, `-v` names the skipped ones, and a snapshot boot prints the same entries.
- `secure-boot`: from the firmware's setup mode, sbctl makes and enrolls keys, the Limine binary is enrolled and
  signed, and `secure_boot = yes` is set. The VM then reboots with Secure Boot enforced after each of these: the
  setup's sync, the kernel hook, an initramfs rebuilt by the `initramfs-regenerate` trigger, whose boot still loads
  the previous store copy, the `limen sync` that names the rebuilt one, a hand edit of `limine.conf` followed by
  `limen sync`, and `default_entry` set to a snapshot's entry, also followed by `limen sync`. A second `limen sync`
  changes no file on the ESP, and the scenario logs how long a sync takes. A hand edit without a sync stops Limine on
  the checksum of `limine.conf`, which the scenario reads on the console before it stops QEMU itself.
- `secure-boot-rollback`: with Secure Boot enforced and the initramfs rebuilt after a snapshot, `limen rollback` in
  a boot of the snapshot's entry restores the snapshot's initramfs, which the VM then boots. It boots again after
  `--finish`.
- `secure-boot-no-sbctl`: with sbctl moved away, a hand edit inside limen's block is undone by a `limen sync` that
  signs nothing, because the binary is enrolled for the result already. After a hand edit outside the block, the
  sync has to sign the binary, so it fails, says that sbctl was not found, and changes no file on the ESP. With
  sbctl back, a sync enrolls and signs the binary, and the VM boots with Secure Boot enforced.
- `secure-boot-off`: with the binary enrolled and `secure_boot` off, the kernel hook refuses the entry of a new
  kernel, which would break the enrolled hash, and leaves `limine.conf` and the binary as they were, so the VM still
  boots.
- `secure-boot-turn-off`: after the Secure Boot setup, Secure Boot goes off through `sbctl reset`, which stands in for
  the firmware's setting. The binary is replaced with a plain copy of the packaged one through a new file and a rename
  and taken out of sbctl's database, and with `secure_boot` off, `limen sync` names the kernels' own files without a
  hash and deletes their store copies. The VM boots, `limen verify` finds no problems, and the next limine update
  reaches the binary. After a second setup, the binary is replaced with a signed copy of the packaged one instead, and
  the VM boots the same entries with Secure Boot enforced, while a limine update leaves the signed binary as it was,
  with a warning. From that signed binary, the setup of `docs/secure-boot.md` turns `secure_boot` on again, and the VM
  boots with the binary enrolled and signed.

The Arch scenarios are in `test/vm/arch/scenarios/`:

- `first-use`: `limen init` and `limen sync` give the expected `limine.conf`, byte for byte. With the hand-written
  entry removed, the VM reboots into limen's entry, with the same kernel and command line.
- `kernel-install-remove`: installing `linux-lts` adds an entry under the other kernels directory and a reboot
  into it boots `linux-lts`, removing it takes the directory and the files away.
- `kernel-upgrade`: upgrading `linux` changes the version in the top entry's comment and the reboot boots the new
  version.
- `dracut`: with dracut in place of mkinitcpio, installing `linux` again leaves `limine.conf` unchanged and the
  reboot boots with dracut's initramfs.
- `kernel-hook`: a kernel transaction without `limine.conf`, or without the limen binary, leaves the ESP and
  `limine.conf` as they were and the hook reports no failure.
- `limine-upgrade`: reinstalling `limine` runs the hook, which copies `BOOTX64.EFI` over the ESP's differing one.
  A second reinstall leaves the ESP's file and `limine.conf` as they were, and the VM reboots.
- `limine-binaries`: with `limine.conf` at the ESP's root and no `BOOTX64.EFI` beside it, `limen verify` reports
  the two changed copies of Limine's binary, in `EFI/BOOT` and `EFI/limine`, and counts them in its summary.
  Reinstalling `limine` updates both and leaves another `.efi` file alone, and the VM reboots through the firmware
  entry for `limine_x64.efi`.
- `snapshot-boot`: with limen's mkinitcpio hook and drop-in, a snapper snapshot gets an entry and the VM reboots
  into it. `/` is systemd's volatile overlay over the snapshot's files, the system is `running`, a write to `/`
  works and `limen list` names the booted snapshot. mountinfo does not show the snapshot's btrfs mount under that
  overlay, so a file written before and after the snapshot tells its files from the live root's.
- `snapshot-without-overlay`: without the hook and drop-in, the snapper plugin refuses to capture a snapshot whose
  initramfs has no overlay, snapper reports the failure and keeps the snapshot without an entry, and
  `limen capture` refuses with the same message and leaves `limine.conf` as it was.
- `snapshot-boot-dracut`: with dracut and `dist/dracut/limen.conf` in place of mkinitcpio, the same snapshot boot,
  from dracut's initramfs.
- `snap-pac`: with snap-pac on, upgrading `linux` makes a pre and a post snapshot whose records hold the old and the
  new kernel.
- `kernel-guard`: in a snapshot boot, upgrading `linux` fails with the guard's message and leaves the installed
  package and the ESP's `vmlinuz-linux` as they were, while installing `tree` works. Back in a normal boot, with a
  broken `/etc/limen.conf`, the upgrade goes through.
- `rollback`: after a `linux` upgrade with snap-pac on, `limen rollback` to its pre snapshot from a normal boot keeps
  the upgraded kernel files in the store and lists them in the rollback marker, and `vmlinuz-linux`'s boot header
  holds the old version. Until the reboot the guard refuses to reinstall `linux`. The reboot boots the old kernel,
  `rollback --undo` puts the upgraded files back and the next reboot boots them. A second rollback is refused until
  `--finish` deletes the copy the undo left in `/@.old`. After it and its reboot, `--finish` deletes the marker and
  the old root.
- `rollback-other-kernels`: after the step of `docs/rollback.md` that replaces systemd's two subvolumes with
  directories, and with `linux-lts` installed after a snapshot, the rollback to it warns about no nested subvolume and
  drops the `linux-lts` entry, the reboot boots the snapshot's files without making the subvolumes again, and
  `--finish` deletes `linux-lts`'s files from the ESP with nothing moved.
- `rollback-nested-snapshots`: with `/.snapshots` nested in `@`, `limen rollback` refuses and points at
  `docs/rollback.md`. Its commands that move it out, run up to the mount, leave `sync` unchanged and make `capture`
  refuse. After the mount the entry names `@snapshots`, a rollback with no warnings boots, `/.snapshots` is
  `@snapshots`, and `--finish` deletes the old root.
- `restore-kernels`: after a `linux` upgrade, `limen restore-kernels` refuses in a normal boot. In a boot of the
  snapshot's entry it refuses because the ESP's files differ from the snapshot's, and with `--force` writes the
  snapshot's files and makes its kernel the default.
- `verify-repair`: with one byte of a snapshot's store kernel changed, `limen verify` reports it and
  `verify --repair` restores it from the live `vmlinuz-linux`, found by the version in its boot header. The
  snapshot's entry then boots, past Limine's hash check.
- `secure-boot-pacman`: from the firmware's setup mode, sbctl makes and enrolls keys, a stand-in for the previous
  Limine is enrolled, signed and saved in sbctl's database, `secure_boot = yes` is set and snap-pac is on.
  Reinstalling `limine` makes limen's hook update the binary, enroll `limine.conf` and sign it. Reinstalling
  `mkinitcpio` rebuilds the initramfs through mkinitcpio's hook alone, and snap-pac's post snapshot has the kernels
  block name the rebuilt one before the transaction ends. Reinstalling `linux` runs sbctl's hook after limen's.
  After each, the binary holds the hash of `limine.conf`, `sbctl verify` lists it as signed, and the VM reboots with
  Secure Boot enforced.

A scenario is a bash file sourced after `test/vm/lib.sh` and `test/vm/<image>/lib.sh`, which provide the helpers
(`vm_ok`, `vm_run`, `vm_copy_out`, `vm_reboot`, the `assert_*` functions and the image's own).

## Just recipes

`just` wraps the same commands:

| Recipe | Runs |
| --- | --- |
| `just test` | `zig build test` and `test/vm/selftest.sh` |
| `just lint` | every check: shellcheck, shfmt, jactionlint, `zig fmt`, the distro-name check and the recipe lint |
| `just vm build [image]` | `test/vm/<image>/build.sh`, which asks for root itself |
| `just vm fetch [image]` | `test/vm/fetch.sh` |
| `just vm test [image] [scenario...]` | `test/vm/run.sh` |
| `just vm shell [image]` | `test/vm/shell.sh` |

The image defaults to `void`. `just usage vm test` shows a recipe's arguments.

`just lint` and `just init` need [mise](https://mise.jdx.dev); run `just init` once to install the linters pinned
in `mise.toml` and the git hook that runs them on commit. The other recipes do not need it.

## Log messages

Every script prints through `test/vm/log.sh`, which the justfile uses too: `info`, `success`, `header`,
`warning`, `error` (prints and exits 1) and `fail` (prints and returns 1). Messages go to stderr as
`[<tag>][HH:MM:SS] <message>`, where the tag is the script's name unless the script sets `tag`. When `CI` is set to anything but
`false` or empty the time is left out, as CI log viewers add their own. Colour is used only when stderr is a terminal.

## Self-test

`test/vm/selftest.sh` runs the tests in `test/vm/tests/` against the harness scripts. The scripts themselves are
checked by `just lint`. The self-test does not start a VM: `run.sh` runs against stand-ins for QEMU and ssh. It
needs `curl`, `jq`, `ssh-keygen` and `setsid`, and `setpriv` when run as root: the tests that need a normal user drop
to `nobody`. `python3` is optional; without it, `fetch_test.sh` skips the tests that need a stand-in package
registry. The colour checks in `log_test.sh` need `tput` (ncurses) and are skipped without it.

## Environment variables

| Variable | Used by | Default |
| --- | --- | --- |
| `VM_OUT` | all scripts | `<repo>/out/vm`, a relative one counts from the directory you run the script or `just` in |
| `OVMF_DIR` | `run.sh`, `shell.sh`, `build.sh` | `/usr/share/edk2/x64` |
| `CI` | every script | none; set to anything but `false` or empty, the log messages carry no time |
| `ZIG` | `run.sh`, `just test`, `just build`, the `zig fmt` hook of `just lint` | `zig` |
| `VM_JOBS` | `run.sh` | the number of CPUs or of 2.5 GiB in the available memory, whichever is smaller, and at least 1; how many VMs run at once, never more than there are scenarios |
| `XBPS_MIRROR_URL` | `void/build.sh` | `https://repo-default.voidlinux.org`; a repository URL with its scheme, used as given. The repository is `<mirror>/current` |
| `ARCH_MIRROR_URL` | `arch/build.sh` | `https://geo.mirror.pkgbuild.com`; a mirror URL with its scheme, used as given. The bootstrap tarball is in `<mirror>/iso/latest/`, the repositories in `<mirror>/<repo>/os/x86_64/`. The older `linux` always comes from `https://archive.archlinux.org` |
| `VM_SUDO` | `build.sh` | `sudo` if installed, else `doas`; the command that gives `build.sh` root |
| `QEMU_DISPLAY` | `shell.sh` | `gtk` |
| `VM_IMAGE_TOKEN` | `fetch.sh`, `publish.sh` | none; sent as an API token, required to publish |
| `FORGEJO_URL`, `VM_IMAGE_OWNER` | `fetch.sh`, `publish.sh` | none; the Forgejo server and the owner of its generic package registry that holds the images. Required by `publish.sh` and by `fetch.sh` unless `FETCH_BASE_URL` is set; both exit 1 with a message when they are missing |
| `FETCH_BASE_URL` | `fetch.sh` | `$FORGEJO_URL/api/packages/$VM_IMAGE_OWNER/generic` |

## Continuous integration

`.forgejo/workflows/ci.yml` has two jobs, both in a Void container:

- `unit` installs the pinned linters with mise and runs `just lint`, then `zig build test`, builds the
  release archive with `.forgejo/scripts/package.sh` and runs `test/vm/selftest.sh`.
- `vm` needs `unit` and a runner that exposes `/dev/kvm` to a privileged container. It runs once for each image,
  `void` and `arch`, and a failure of one does not cancel the other. It runs `fetch.sh <image>`, and if no image
  is published for the recipe (status 3) it builds one with `build.sh`. Then it runs every scenario of the image.
  On a push to `main` that built a new image, and only if the scenarios passed, it publishes the image with
  `publish.sh`. On failure it uploads the kept run directories and the first-boot log of a failed build as the
  artifact `vm-logs-<image>`.

CI sets `FORGEJO_URL` and `VM_IMAGE_OWNER` from the repository it runs in. It needs one secret, `VM_IMAGE_TOKEN`
(a token that may write packages), for fetching and publishing. The repository variables `XBPS_MIRROR_URL` and
`ARCH_MIRROR_URL` are optional. When `XBPS_MIRROR_URL` is set, the containers and the Void image build use that
mirror instead of the official one. When `ARCH_MIRROR_URL` is set, the Arch image build does.

Both jobs install Zig 0.17 as `zig0.17` from a third-party Void package repository configured in the workflow, and
set `ZIG` to it. Locally, any Zig 0.17.x works, on `PATH` or named by `ZIG`.
