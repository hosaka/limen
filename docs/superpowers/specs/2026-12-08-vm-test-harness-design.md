# VM test harness design

Status: approved 2026-12-08. Implements the "VM tests" bullet of docs/SPEC.md section 13.

## Intent

limen rewrites the boot menu of a real machine, so its acceptance tests must run against a real booting system,
never against the author's machine. This harness builds and maintains limen's own QEMU disk images, one per
distribution or configuration variant, boots them with UEFI (OVMF) and KVM, and drives scenarios over SSH. It
runs locally and on the self-hosted Forgejo CI. The first image is Void, laid out like the target machine in
docs/SPEC.md section 3. M1's acceptance (docs/SPEC.md section 14) is the first set of scenarios; M2 and M3 add
theirs later.

## Goals

- A test run needs only QEMU, OVMF, an SSH client and a published image; it boots a throwaway overlay and
  leaves the image untouched.
- Images are rebuilt only when their recipe changes, on the privileged CI runner (loop devices), and published
  to Forgejo's generic package registry, versioned by the recipe's hash.
- The Void image is a Void system set up by hand the way limen's README asks: limine in `EFI/limine/` with an
  NVRAM boot entry and no fallback loader, a FAT ESP at `/boot` holding the kernels, flat btrfs subvolumes, and
  a plain hand-written limine.conf with one entry and an inline command line. limen is not installed in the
  image; every run copies in the binary under test, and scenarios set it up with `limen init` as a new user
  would.
- Nothing in the repository names the author's infrastructure as a default: the package mirror, the forge
  and the registry owner come from the environment, so a fork runs against its own.
- Kernel installs and removals work offline from a local repository inside the image.
- Scenarios are named for the behaviour they test. Running the suite with no argument runs every scenario of
  an image.

## Non-goals

- Secure Boot, other architectures than x86_64, other distributions (the layout leaves room for them).
- Snapshot scenarios: M2 adds snapper to the recipe and its own scenarios.
- A general-purpose VM framework.

## Anti-goals

- Nothing touches the host's `/boot`, ESP or NVRAM, in CI or locally.
- No scenario needs the guest's network beyond the SSH port forward; the guest runs with restricted user
  networking.
- No assertion depends on exact package versions; the image's kernel versions are read inside the guest.
- Nothing requires `just`; it only wraps the scripts for convenience.

## Approaches considered

- **Image source:** an ISO built with void-mklive and an automated install, versus a qcow2 built directly from
  loop devices with `xbps-install -r`. Chosen: direct build. An ISO is an extra intermediate, void-mklive is
  Void-only, and a direct recipe per distribution keeps every image in limen's hands.
- **Container test layer** (podman): dropped. The kernel hook path needs a booting system.
- **Driving the guest:** SSH over QEMU's port forward, versus an in-guest runner service that executes a
  scenario on boot and reports over the serial console, versus expect-style typing on the serial console.
  Chosen: SSH. Scenarios read as ordinary shell, reboots are a command and a wait, and a failed run can be
  entered by hand. The serial console is still captured for boot diagnostics.
- **Boot path:** a fallback `EFI/BOOT/BOOTX64.EFI`, versus limine in `EFI/limine/` with an NVRAM entry. Limine
  reads the limine.conf next to the EFI application it was started from, so the fallback path would test a
  different limine.conf location than the target uses. Chosen: `EFI/limine/` plus an NVRAM entry written once
  at build time into an OVMF variables file that ships with the image.
- **Image storage in CI:** Forgejo's generic package registry, versus the actions cache. Chosen (user): the
  registry, versioned by recipe hash, like ~/Code/vast-mklive publishes its ISOs. It is durable and the same
  image can be downloaded for local runs. Only the current recipe's image is kept: `publish.sh` deletes the
  package's other versions after uploading, and a build or fetch removes other recipes' images from `out/vm/`.
- **Starting limine.conf:** without limen's lines, added by `limen init` in every scenario, versus already
  added. Chosen: without. The image is what a new user has, every scenario exercises `init`, and `init` takes
  the macro's value from `/proc/cmdline` of a real Limine boot, which unit tests cannot provide. The
  hand-written entry boots the image until limen has filled its block.
- **Task runner:** a `justfile`, versus scripts only. Chosen: plain scripts hold all logic; a thin `justfile`
  wraps the common commands for local use. CI calls the scripts directly.

## Layout

```
justfile                         thin wrappers (see "Entry points")
test/vm/log.sh                   the log functions of the harness scripts and of the justfile
test/vm/lib.sh                   distro-neutral run helpers: overlay, VM start/stop, ssh/scp, reboot, asserts
test/vm/run.sh                   run.sh <image> [<scenario>...]: run scenarios, default all of that image
test/vm/hash.sh                  hash.sh <image>: the recipe hash
test/vm/fetch.sh                 fetch.sh <image>: download the image for the current recipe hash
test/vm/publish.sh               publish.sh <image>: upload a built image under its recipe hash
test/vm/void/build.sh            the Void image recipe (asks for root itself)
test/vm/void/firstboot/          what the build's single first boot runs inside the guest
test/vm/void/fixtures/           limine.conf template, other files copied into the image
test/vm/void/lib.sh              Void scenario helpers (setup with init and the hook, kernel versions, expected blocks)
test/vm/void/scenarios/*.sh      one file per behaviour
.forgejo/workflows/ci.yml        unit job and VM job
.forgejo/keys/                   the vast-packages repository's public signing key (for zig0.17 in CI)
out/vm/                          built or downloaded images and run directories (git-ignored)
```

The recipe hash of an image covers every file under its `test/vm/<image>/` directory except `scenarios/`,
`lib.sh` (they change runs, not images), dotfiles and `*~` files (what editors leave behind). A `revision`
line in the recipe can be bumped to force a rebuild, for example to pick up newer packages.

## The Void image

Built by `test/vm/void/build.sh`, into `out/vm/void-<hash>/`. It is run as the user and asks for root itself
through `sudo` or `doas` (`VM_SUDO` names the tool), passing `XBPS_MIRROR_URL`, `VM_OUT` and `OVMF_DIR`
through. The build runs in a private mount namespace, so no mount outlives it, and holds a lock per recipe
that `fetch.sh` takes too, so only one build or fetch of a recipe runs at a time. The finished image is handed
to the user who asked for it. The image has:

- **Disk:** an 8 GiB sparse raw file with a GPT: partition 1 is the ESP, 1 GiB, FAT32; partition 2 is btrfs
  with the top-level subvolumes `@` (`/`), `@home`, `@snapshots` (`/.snapshots`) and `@varlog` (`/var/log`).
  `/etc/fstab` mounts them by UUID with the target's btrfs options. The result is converted to a compressed
  qcow2.
- **Packages,** installed with `xbps-install -r` from the official Void repository: the base system with
  exactly one kernel series, `linux6.18`, plus dracut, limine, btrfs-progs, efibootmgr, openssh and
  util-linux. The image is kept as small as limen's tests allow: the build's xbps configuration ignores the
  `linux` meta package (so no second kernel series comes along) and every firmware package the base system and
  `linux-base` pull in (`linux-firmware-*`, `wifi-firmware`, `sof-firmware`, `alsa-firmware`), plus
  `wpa_supplicant`; the VM has no hardware that needs them. The repository URL comes from `XBPS_MIRROR_URL`, a
  URL used as given, and is the official repository when unset or empty; the author's CI sets it through a
  Forgejo variable. The image needs nothing from the author's own package repository.
- **Local repository:** `/opt/limen-test/repo` holds `linux6.12` and whatever it pulls in that the image lacks,
  indexed with `xbps-rindex`, unsigned (xbps accepts unsigned local repositories). Scenarios install from it
  with the configured remote repositories ignored, so installs work without network.
- **limine:** `BOOTX64.EFI` is copied from the image's limine package to `/boot/EFI/limine/`; there is no
  `EFI/BOOT/` loader. After the kernel package is installed, limine.conf is written there from the fixture
  template: `timeout: 3`, `serial: yes`, and one hand-written entry for the installed kernel whose inline
  command line holds this image's root UUID, `rootflags=subvol=/@` and `console=ttyS0,115200` (so the boot
  shows on the serial log). It has none of limen's lines. No kernel hook for limine is installed; scenarios
  install `60-limen` from `dist/` when they need it.
- **initramfs:** kept minimal; limen only needs it to boot. Inside the build chroot, host-only detection would
  see the build host's devices, not the VM's, so the chroot builds a small generic image restricted to the
  drivers the VM boots with (virtio block and PCI, btrfs, vfat). The first boot switches dracut to host-only,
  like the target, and regenerates; with no firmware installed, the result holds only what the VM uses. The
  manifest records the initramfs size, so growth shows up in review.
- **Access:** sshd is enabled, with host keys generated at build time and recorded in a `known_hosts` file. A
  per-image ed25519 key pair is generated at build time; its public key is authorized for `root` and for an
  unprivileged user `tester` (uid 1000). The key exists only to reach throwaway VMs and is published with the
  image.
- **First boot,** once, at the end of the build, under QEMU with KVM: OVMF starts the image's own kernel and
  initramfs directly (`-kernel`/`-initrd`, copied out of the ESP), with the root on the command line. A one-shot
  service in the guest creates the NVRAM entry `Void Linux` → `\EFI\limine\BOOTX64.EFI` with efibootmgr,
  switches dracut to host-only, runs `xbps-reconfigure -f linux6.18` (dracut regenerates the initramfs host-only)
  and powers off; the build then removes the service. The OVMF variables file from this boot is part of the image. This
  boot also proves the image starts; a build whose first boot does not power off within its timeout fails.
- **Artifact:** `disk.qcow2`, `ovmf-vars.fd`, `id_ed25519`, `id_ed25519.pub`, `known_hosts` and `manifest`
  (recipe hash, build date, the installed kernel and limine versions, the edk2 version the variables were
  written with).

## Running scenarios

`test/vm/run.sh <image> [<scenario>...]` (run as a normal user with access to `/dev/kvm`):

1. Finds `out/vm/<image>-<hash>/`, or fails telling the user to build or fetch it.
2. Builds limen once with `zig build -Doptimize=ReleaseSafe`.
3. Runs the scenarios in parallel, `VM_JOBS` at a time (by default as many as there are CPUs and 2.5 GiB of
   available memory, whichever is fewer). For each scenario, in a fresh run directory: creates a qcow2 overlay
   on the image's disk and a copy of its OVMF variables, starts QEMU in the background (q35, KVM, `-cpu host`,
   1 vCPU, 2 GiB, OVMF code from the host's edk2 package, virtio disk, restricted user networking with a
   forward from a free local port to the guest's port 22, serial to `serial.log`, no display; when QEMU does
   not start, another port is tried, three times at most), waits for SSH, copies the limen binary to
   `/usr/local/bin/limen` and the repository's `dist/` to `/root/limen-dist/`, runs the scenario, and stops
   the VM.
4. Reports each scenario as it finishes, removes the run directory of a passing one and keeps a failing one
   (overlay, serial log, the scenario's output), printing its path and the tail of the serial log. Ends with
   how many failed, and exits non-zero if any did. An interrupt stops every VM and keeps the run directories
   of the scenarios it cut short.

`test/vm/lib.sh` gives scenarios: running a command in the guest as root or as `tester`, copying files in and
out, rebooting (wait until SSH is gone, then back, with a changed `/proc/sys/kernel/random/boot_id`), and
assertions (equal strings, equal files with a diff on failure, exit codes). Every wait has a timeout that fails
the scenario with a clear message.

`test/vm/void/lib.sh` sets limen up as a new user would (`limen init`, then the `dist/void/kernel.d/` hook as
the README's table says), reads installed kernel versions with `xbps-query`, and renders the kernels block
limen is expected to write. Each scenario starts from the pristine image and
performs the steps it needs, so scenarios are independent and can run in any order and side by side.

## Void scenarios

Each is one file in `test/vm/void/scenarios/`; together they cover M1's acceptance and the final review's
suggestions:

- `first-use.sh`: on the pristine image, `limen sync --dry-run` fails, names `limen init` and shows the lines
  to add with the running kernel's command line; `limen init` adds them above the hand-written entry and
  keeps everything else byte for byte; `limen sync` fills the block and keeps `limine.conf.old`; a second sync
  reports no change.
- `kernel-hook.sh`: after `limen init`, with `60-limen` installed, `xbps-reconfigure -f linux6.18` runs it, limine.conf holds the
  expected block for the installed kernel, a second `limen sync` reports it unchanged, and
  `/var/log/limen.log` has a `kernel-hook` line.
- `kernel-install-remove.sh`: after `limen init`, with `60-limen` installed, installing `linux6.12` from the
  local repository adds the older kernels directory with its entry; a reboot comes up on the newest kernel
  (`uname -r`); `xbps-remove` of `linux6.12` leaves the kernel's files and its entry in place without the
  initramfs line; `vkpurge` of it takes the directory and the entry away; another reboot still comes up on the
  newest kernel.
- `esp-permissions.sh`: with `/boot` remounted `dmask=077,fmask=177`, `limen sync --dry-run` as `tester` fails
  naming the unreadable path, and as root succeeds.
- `lock.sh`: while another process holds `/run/limen.lock` (`flock`), `xbps-reconfigure -f linux6.18` makes the
  hook report that another run holds the lock after its timeout, and limine.conf is unchanged.

## Entry points

```
just test                        zig build test
just build                       zig build -Doptimize=ReleaseSafe
just lint                        every check, through prek
just vm build [image]            test/vm/<image>/build.sh
just vm fetch [image]            test/vm/fetch.sh <image>
just vm test [image] [scenario...]   test/vm/run.sh <image> [scenario...]
just vm shell [image]            boot the image's overlay with a display and print the ssh command
```

`image` defaults to `void`.

## CI

`.forgejo/workflows/ci.yml`, on every push to `main`, every pull request and by hand:

- **unit** on `linux-amd64`, in `ghcr.io/void-linux/void-glibc-full`: point xbps at `XBPS_MIRROR_URL` when the
  Forgejo variable of that name is set, add the vast-packages repository (`https://hosaka.cc/void/current`)
  with its public key from `.forgejo/keys/`, install `zig0.17`, then `just lint`
  (shellcheck, shfmt, jactionlint, `zig fmt --check`, the distro-name check on `src/` and the recipe lint, all
  through prek with the tools pinned by mise), `zig build test` and `test/vm/selftest.sh`.
- **vm** on `linux-amd64-privileged`, same container with `--privileged -v /dev:/dev`, after **unit**: install
  qemu, edk2-ovmf, openssh, curl, btrfs-progs, dosfstools, util-linux, nodejs and `zig0.17` (same repository
  setup), compute the recipe hash, fetch the image; if the registry has none, build it. Then
  `test/vm/run.sh void`; an image built in this run is published once its scenarios pass, when the run is a push
  to `main`. A failure uploads the kept run directories as an artifact.
- Secret `VM_IMAGE_TOKEN` (`read:package` and `write:package`) for fetching and publishing. Registry package
  `limen-vm-void`, version = recipe hash, under the forge and owner of the repository the workflow runs in
  (`github.server_url`, `github.repository_owner`).
- The vast-packages repository stays the source of `zig0.17` for both jobs; it is public, so forks can use it
  too.

## Local use

Build an image with `just vm build` (it asks for root itself, for loop devices and mounts; it never touches
the host's ESP) or download one with `just vm fetch` (with `VM_IMAGE_TOKEN` set if the package is private).
Then `just vm test` runs as the normal user, given access to `/dev/kvm`.

## Left to the builder

QEMU flags beyond those named, the free-port search, timeout values, helper names, how the first-boot service
is wired into runit, the compression of the qcow2, and how `publish.sh` replaces files of an existing version.
