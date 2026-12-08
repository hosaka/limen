# VM Test Harness Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build, publish and boot limen's own Void QEMU image and run behaviour-named acceptance scenarios against it, locally and in Forgejo CI.

**Architecture:** Plain bash scripts under `test/vm/`: a recipe hash, a root-only image recipe per distribution (`test/vm/void/build.sh`), a distro-neutral run library that boots a throwaway overlay with OVMF and KVM and drives it over SSH, Void scenario helpers and scenarios, registry fetch/publish, a thin `justfile`, and a CI workflow. Shell self-tests cover everything that needs no VM; a built image covers the rest.

**Tech Stack:** bash, QEMU (q35, KVM), OVMF (edk2), OpenSSH, xbps, btrfs-progs, dosfstools, util-linux, Forgejo Actions, Forgejo generic package registry, shellcheck, shfmt.

**Spec:** docs/superpowers/specs/2026-12-08-vm-test-harness-design.md (approved 2026-12-08); docs/SPEC.md sections 3, 9.4 (migration from 60-limine), 13, 14.

## Global Constraints

- Nothing touches the host's `/boot`, ESP or NVRAM. `build.sh` mounts only partitions of the loop device it attached to its own image file, under its own temporary directory; bind mounts into the image root are made `--make-rslave` right after `--rbind`, and cleanup runs `umount -R` on the image mountpoint only, then detaches only its own loop device. No script runs limen on the host.
- Every script is `#!/bin/bash` with `set -euo pipefail`, clean under `shellcheck -x` and `shfmt -i 2 -ci -d`. Errors go to stderr as `<script name>: <message>` and exit 1, unless a step says otherwise.
- Comments follow AGENTS.md: only a non-obvious why, no restating, no history.
- Scenarios and entry points are named for behaviour, never for milestones.
- Environment variables, with defaults: `VM_OUT` (`<repo>/out/vm`), `OVMF_DIR` (`/usr/share/edk2/x64`, files `OVMF_CODE.4m.fd` and `OVMF_VARS.4m.fd`), `ZIG` (`zig`; CI sets `zig0.17`), `XBPS_MIRROR_URL` (`https://repo-default.voidlinux.org`; the repository is `$XBPS_MIRROR_URL/current`; CI and the justfile set `https://mirror.hosaka.cc/voidlinux`), `VM_IMAGE_TOKEN` (no default), `FORGEJO_URL` (`https://code.hosaka.cc`), `VM_IMAGE_OWNER` (`hosaka`).
- An image lives in `$VM_OUT/<image>-<hash>/` with exactly `disk.qcow2`, `ovmf-vars.fd`, `id_ed25519` (mode 600), `id_ed25519.pub`, `known_hosts`, `manifest`. A directory without `manifest` is not an image. `<hash>` is 12 lowercase hex characters.
- Guest facts every task relies on: disk `/dev/vda` (ESP `/dev/vda1`, btrfs `/dev/vda2`), hostname `limen-vm`, users `root` and `tester` (uid 1000), local repository `/opt/limen-test/repo`, limen at `/usr/local/bin/limen`, the repository's `dist/` at `/root/limen-dist/`, limine.conf at `/boot/EFI/limine/limine.conf`, kernel package `linux6.18` installed, `linux6.12` only in the local repository.
- SSH to a guest always uses: `-i <image>/id_ed25519 -o IdentitiesOnly=yes -o IdentityAgent=none -o UserKnownHostsFile=<image>/known_hosts -o HostKeyAlias=limen-vm -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR -p <port>` against `127.0.0.1`. `IdentityAgent=none` matters: the author's agent can block waiting for a locked key.
- Registry layout: `$FORGEJO_URL/api/packages/$VM_IMAGE_OWNER/generic/limen-vm-<image>/<hash>/<file>`.
- Commits: Conventional Commits, unsigned (`git -c commit.gpgsign=false commit`), ending with the two trailer lines `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` and `Claude-Session: https://claude.ai/code/session_01539KfzXihMQA5CysufACLi`. Never push.

## Decisions

- Steps marked **(root)** need root for loop devices and mounts. The executor cannot run them on the author's machine: they run in CI or by the author (`doas`). The executor pauses there and asks.
- CI publishes an image only after the scenarios passed on it in the same run, so a published image is known to boot through OVMF, the NVRAM entry and limine. (The design says "publish when the run is a push to main"; this adds the pass condition.)
- The build removes the first-boot service by mounting the disk again after the first boot, instead of having the service remove itself (runsvdir would stop the script mid-run when its link disappears). The same remount reads the manifest facts.
- `just test` runs `zig build test` and `test/vm/selftest.sh`.
- Kernel versions on Void equal `uname -r` (e.g. `6.18.67_1`); scenarios read them with `xbps-query`.

## Review Focus

1. A half-built or half-downloaded image directory taken for a complete one: build and fetch write into `<dir>.tmp` and rename only when complete, `manifest` last; `vm_image_ready` refuses a directory without `manifest`. Tests: Task 3 `lib_test.sh` "image without manifest is not ready"; Task 5 `fetch_test.sh` "fetch into an existing tmp dir starts over".
2. `build.sh` started by mistake as a normal user, or with a bad environment, must do nothing: Task 2 `build_test.sh` runs it as an unprivileged user and asserts the message and that `$VM_OUT` stays empty.
3. A VM that never answers (broken image, missing KVM) must fail within its timeout, not hang CI: Task 3 `lib_test.sh` "wait_ssh times out on a closed port".
4. A failing scenario must not leave QEMU running: Task 3 Step 6 runs a deliberately failing scenario and asserts no QEMU process of the run remains and the run directory is kept.
5. The "same entries as 60-limine" comparison passing on two empty blocks: Task 3 `migration.sh` asserts the 60-limine block has at least one `path: boot():/vmlinuz-` line before comparing, and `void_lib_test.sh` pins the normalization.

---

### Task 1: Recipe hash and the shell self-test

**Files:**
- Create: `test/vm/hash.sh`, `test/vm/selftest.sh`, `test/vm/tests/testlib.sh`, `test/vm/tests/hash_test.sh`
- Modify: `.gitignore` (add `out/`)

**Interfaces:**
- Produces: `test/vm/hash.sh <image>` prints the recipe hash (12 hex chars) of `test/vm/<image>/`; exits 1 with `hash.sh: no image recipe test/vm/<image>/build.sh` if the recipe is missing. It also honours `VM_RECIPES` (default `<repo>/test/vm`) so tests can point it at a temporary tree.
- Produces: `test/vm/tests/testlib.sh` with `t_eq <expected> <actual> <name>`, `t_ok <name> <command...>`, `t_fails <name> <command...>`, `t_done` (prints `<n> passed, <m> failed`, returns 1 if any failed). Each `*_test.sh` sources it and ends with `t_done`.
- Produces: `test/vm/selftest.sh` runs `shellcheck -x` on every `*.sh` under `test/vm/` plus `dist/void/kernel.d/post-install/60-limen`, runs `shfmt -i 2 -ci -d test/vm`, then every `test/vm/tests/*_test.sh`; prints `selftest: ok` or `selftest: failed` and exits accordingly.

The hash covers every regular file under `test/vm/<image>/` except `scenarios/` and the top-level `lib.sh`, in `LC_ALL=C` path order, each contributing its relative path, a NUL byte and its content, through `sha256sum`, truncated to 12 characters.

- [ ] **Step 1: Write `testlib.sh` and the failing test `hash_test.sh`**

```bash
# hash_test.sh: builds a fake recipe in a temp dir and points VM_RECIPES at it
recipe=$tmp/fake; mkdir -p "$recipe/scenarios" "$recipe/fixtures"
echo a >"$recipe/build.sh"; echo b >"$recipe/fixtures/x"; echo c >"$recipe/lib.sh"; echo d >"$recipe/scenarios/s.sh"
h1=$(VM_RECIPES=$tmp test/vm/hash.sh fake)
t_eq 12 "${#h1}" "hash has 12 characters"
t_eq "$h1" "$(VM_RECIPES=$tmp test/vm/hash.sh fake)" "hash is stable"
echo changed >"$recipe/scenarios/s.sh"; echo changed >"$recipe/lib.sh"
t_eq "$h1" "$(VM_RECIPES=$tmp test/vm/hash.sh fake)" "scenarios and lib.sh do not change the hash"
mv "$recipe/fixtures/x" "$recipe/fixtures/y"
t_fails "renaming a recipe file changes the hash" test "$h1" = "$(VM_RECIPES=$tmp test/vm/hash.sh fake)"
echo b2 >"$recipe/fixtures/y"
h3=$(VM_RECIPES=$tmp test/vm/hash.sh fake); t_fails "editing a recipe file changes the hash" test "$h1" = "$h3"
t_fails "a missing recipe fails" env VM_RECIPES=$tmp test/vm/hash.sh nope
t_done
```

- [ ] **Step 2: Run it and see it fail**

Run: `bash test/vm/tests/hash_test.sh`. Expected: failures (hash.sh does not exist).

- [ ] **Step 3: Implement `hash.sh` and `selftest.sh`; add `out/` to `.gitignore`**

- [ ] **Step 4: Run the self-test**

Run: `test/vm/selftest.sh`. Expected: `selftest: ok`, with hash_test reporting `6 passed, 0 failed`.

- [ ] **Step 5: Commit**

```bash
git add .gitignore test/vm/hash.sh test/vm/selftest.sh test/vm/tests/
git commit -m "test: add the VM recipe hash and the shell self-test"
```

---

### Task 2: The Void image recipe

**Files:**
- Create: `test/vm/void/build.sh`, `test/vm/void/fixtures/60-limine` (vendored), `test/vm/void/fixtures/limine.conf.in`, `test/vm/void/fixtures/xbps.conf`, `test/vm/void/firstboot/run`, `test/vm/tests/build_test.sh`

**Interfaces:**
- Consumes: `test/vm/hash.sh void`.
- Produces: `test/vm/void/build.sh` (root) builds `$VM_OUT/void-<hash>/` as listed in Global Constraints. It exits 0 at once with `build.sh: $VM_OUT/void-<hash> is already built` when that directory has a `manifest`. `manifest` holds `key=value` lines: `image=void`, `recipe=<hash>`, `built=<UTC, YYYY-MM-DDTHH:MM:SSZ>`, `kernel=<linux6.18 version>`, `second_kernel=<linux6.12 version in the local repo>`, `limine=<limine pkgver>`, `edk2=<host edk2-ovmf pkgver, or unknown>`, `initramfs_bytes=<size of the host-only initramfs of kernel>`.

The recipe, in order (details the design fixes are not repeated here; see its "The Void image"):

1. Preflight: root (else `build.sh: must run as root`, before creating anything), the tools it calls, `/dev/kvm` writable, the OVMF files. `revision=1` near the top, bumped to force a rebuild.
2. Work in `$VM_OUT/void-<hash>.tmp/` (removed first if present). An 8 GiB sparse `disk.raw`; GPT via `sfdisk`: partition 1 1 GiB type EFI System, partition 2 the rest; `losetup --find --show --partscan`, waiting for the partition nodes to appear (containers have no udev). `mkfs.vfat -F 32 -n ESP`, `mkfs.btrfs -L void`; subvolumes `@ @home @snapshots @varlog`; mount `@` at `mnt/`, the others and the ESP at `boot`, `home`, `.snapshots`, `var/log`.
3. xbps: a config dir built from `fixtures/xbps.conf` (the `ignorepkg=` lines: `linux`, `linux-firmware`, `linux-firmware-amd`, `linux-firmware-broadcom`, `linux-firmware-intel`, `linux-firmware-network`, `linux-firmware-nvidia`, `linux-firmware-qualcomm`, `linux-firmware-dvb`, `wifi-firmware`, `sof-firmware`, `alsa-firmware`, `wpa_supplicant`) plus `repository=$XBPS_MIRROR_URL/current`; the host's `/var/db/xbps/keys/*` copied into the image; `XBPS_ARCH=x86_64`. The same `xbps.conf` is installed as `/etc/xbps.d/10-limen-image.conf` in the image.
4. Install `base-system limine dracut btrfs-progs efibootmgr openssh util-linux` (no kernel yet).
5. Before the kernel: `fixtures/60-limine` to `/etc/kernel.d/post-install/60-limine` (755) and the post-remove symlink `../post-install/60-limine`; `/boot/EFI/limine/BOOTX64.EFI` from the image's `/usr/share/limine/`; `/boot/EFI/limine/limine.conf` from `limine.conf.in` with `@ROOT_UUID@` replaced by the btrfs UUID; `/etc/dracut.conf.d/10-limen-vm.conf` with `hostonly="no"` and `drivers="virtio_blk virtio_pci btrfs vfat"`; `/etc/fstab` by UUID (btrfs options `rw,noatime,compress=zstd:3,space_cache=v2,subvol=/<name>`, ESP `defaults`); `/etc/hostname`.
6. `--rbind` + `--make-rslave` of `/dev /proc /sys` into `mnt/`, then install `linux6.18`: xbps runs the kernel hooks in the image root, so dracut builds the initramfs and `60-limine` fills its block.
7. Local repository: `linux6.12` and its missing dependencies downloaded into `mnt/opt/limen-test/repo` (`--download-only` with that cache dir), indexed with `xbps-rindex -a`. Fail the build unless `xbps-query -i --repository=<that dir> -p pkgver linux6.12` prints a version.
8. Access: `useradd -m -u 1000 -U tester` in the image; root's and tester's password fields set to `*` (no password login; `!` would make sshd treat the account as locked); an ed25519 key pair without passphrase in the tmp dir (`-C limen-vm`), its public key in `/root/.ssh/authorized_keys` and `/home/tester/.ssh/authorized_keys` (correct owners, modes 700/600); host keys generated in the image; `known_hosts` = `limen-vm <type> <key>` from the host ed25519 key; services `sshd`, `dhcpcd` and `limen-firstboot` linked into `/etc/runit/runsvdir/default/`.
9. First boot: `firstboot/run` installed as `/etc/sv/limen-firstboot/run` (755). It exits at once if `/var/lib/limen-firstboot.done` exists; otherwise it runs `efibootmgr --create --disk /dev/vda --part 1 --label "Void Linux" --loader '\EFI\limine\BOOTX64.EFI'`, writes `hostonly="yes"` into `10-limen-vm.conf` (dropping the `drivers=` line), runs `xbps-reconfigure -f linux6.18`, touches the done file, prints `limen-firstboot: done` to `/dev/console`, syncs and runs `poweroff`. The build copies the kernel and initramfs out of `mnt/boot`, unmounts everything, detaches the loop device, copies `OVMF_VARS.4m.fd` to `ovmf-vars.fd`, and boots `disk.raw` with QEMU (q35, KVM, OVMF code + that vars file, `-kernel`/`-initrd`, `-append "root=UUID=<uuid> rootflags=subvol=@ rw console=ttyS0,115200"`, `-nic none`, `-display none`, `-no-reboot`, serial to `firstboot.log`) under `timeout 900`. Fail unless QEMU exited and `firstboot.log` contains `limen-firstboot: done`.
10. Attach and mount again: remove the `limen-firstboot` link and service dir; read the manifest facts (versions with `xbps-query -r`, the initramfs size from `/boot/initramfs-<kernel>.img`); unmount, detach.
11. `qemu-img convert -c -O qcow2 disk.raw disk.qcow2`, delete `disk.raw`, write `manifest` last, rename `.tmp` to the final directory.

An `EXIT` trap unmounts and detaches whatever is still attached and leaves the tmp dir (with `firstboot.log`) for diagnosis on failure.

- [ ] **Step 1: Vendor the hook and write the failing test `build_test.sh`**

Copy `~/.local/share/chezmoi/system/etc/kernel.d/post-install/executable_60-limine` byte for byte to `test/vm/void/fixtures/60-limine`.

```bash
# build_test.sh: as root (CI), drop to nobody with setpriv; otherwise run as the current user
out=$tmp/out
run_unprivileged() { if [ "$(id -u)" -eq 0 ]; then setpriv --reuid=nobody --regid=nobody --clear-groups -- "$@"; else "$@"; fi; }
chmod 777 "$tmp"
status=0; msg=$(VM_OUT=$out run_unprivileged test/vm/void/build.sh 2>&1) || status=$?
t_eq 1 "$status" "build.sh as a normal user exits 1"
t_eq "build.sh: must run as root" "$msg" "build.sh names the problem"
t_fails "build.sh as a normal user creates nothing" test -e "$out"
t_ok "the vendored hook is the author's script" grep -qx "# BEGIN 60-limine" test/vm/void/fixtures/60-limine
t_done
```

(The last check reads the hook's documented example block, so a truncated copy fails.)

- [ ] **Step 2: Run it and see it fail**

Run: `bash test/vm/tests/build_test.sh`. Expected: failures (build.sh missing).

- [ ] **Step 3: Write `limine.conf.in`**

Exactly:

```
timeout: 3
serial: yes

${VOID_CMDLINE}=root=UUID=@ROOT_UUID@ rootflags=subvol=/@ rw loglevel=4 console=ttyS0,115200

# BEGIN 60-limine
# END 60-limine
```

- [ ] **Step 4: Implement `build.sh`, `fixtures/xbps.conf` and `firstboot/run`**

- [ ] **Step 5: Run the self-test**

Run: `test/vm/selftest.sh`. Expected: `selftest: ok` (shellcheck and shfmt clean, build_test 4 passed).

- [ ] **Step 6: Commit**

```bash
git add test/vm/void/build.sh test/vm/void/fixtures test/vm/void/firstboot test/vm/tests/build_test.sh
git commit -m "test: add the Void VM image recipe"
```

- [ ] **Step 7 (root): Build the image**

Run: `doas env XBPS_MIRROR_URL=https://mirror.hosaka.cc/voidlinux test/vm/void/build.sh` (or the CI vm job once Task 6 exists).
Expected: `$VM_OUT/void-<hash>/` with the six files; `manifest` shows a `6.18.*` kernel, a `6.12.*` second kernel, and an `initramfs_bytes` well below the target's 116 MiB. A second run prints `is already built`.

---

### Task 3: Run library, runner and the migration scenario

**Files:**
- Create: `test/vm/lib.sh`, `test/vm/run.sh`, `test/vm/shell.sh`, `test/vm/void/lib.sh`, `test/vm/void/scenarios/migration.sh`, `test/vm/tests/lib_test.sh`, `test/vm/tests/void_lib_test.sh`

**Interfaces:**
- Consumes: `hash.sh`, the image layout from Task 2.
- Produces (`test/vm/lib.sh`, sourced; globals `IMAGE_DIR` and `RUN_DIR` set by the caller):
  - `vm_image_dir <image>` prints `$VM_OUT/<image>-<hash>`.
  - `vm_image_ready <dir>` returns 0 only if `<dir>/manifest` exists.
  - `vm_start` creates `$RUN_DIR/disk.qcow2` (overlay on `$IMAGE_DIR/disk.qcow2`) and `$RUN_DIR/ovmf-vars.fd` (copy), picks a free local port into `$RUN_DIR/port`, and starts QEMU daemonized (`-pidfile $RUN_DIR/qemu.pid`) with q35, KVM, `-cpu host`, 2 vCPUs, 2048 MiB, the two pflash drives, the virtio disk, `-nic user,model=virtio-net-pci,restrict=on,hostfwd=tcp:127.0.0.1:<port>-:22`, serial to `$RUN_DIR/serial.log`, display `${VM_DISPLAY:-none}`.
  - `vm_wait_ssh [timeout_s=180]` polls until `true` succeeds over SSH; fails with `no ssh on port <port> after <n> s` otherwise.
  - `vm_run [--as <user>] <command>` runs `<command>` with the guest's shell and sets `VM_STDOUT`, `VM_STDERR` (each with its trailing newline stripped) and `VM_STATUS`; the names avoid `VM_OUT`, the output directory; an SSH connection failure (status 255) fails the scenario.
  - `vm_ok [--as <user>] <command>` like `vm_run`, but fails the scenario with the command and its stderr unless status is 0; prints stdout.
  - `vm_copy_in <local> <remote>` and `vm_copy_out <remote> <local>` (`scp -r` with the same options).
  - `vm_reboot` waits for a new `/proc/sys/kernel/random/boot_id` (timeout 180 s).
  - `vm_stop` asks the guest to power off and waits up to 60 s for the QEMU pid to exit, then kills it.
  - `fail <message>`, `assert_eq <expected> <actual> <what>`, `assert_contains <haystack> <needle> <what>`, `assert_files_eq <expected_file> <actual_file> <what>` (prints `diff -u` on failure).
- Produces (`test/vm/run.sh <image> [<scenario>...]`): fails with `run.sh: no <image> image for recipe <hash>, run test/vm/<image>/build.sh or test/vm/fetch.sh <image>` if not ready; builds limen once (`$ZIG build -Doptimize=ReleaseSafe`); per scenario (default: every `test/vm/<image>/scenarios/*.sh`, sorted), creates `RUN_DIR=$VM_OUT/runs/<image>-<scenario>-<UTC stamp>-<pid>`, `vm_start`, `vm_wait_ssh`, copies `zig-out/bin/limen` to `/usr/local/bin/limen` (755) and `dist/` to `/root/limen-dist/`, then runs the scenario in a subshell with `set -euo pipefail` that sources `lib.sh`, `test/vm/<image>/lib.sh` and the scenario, output to `$RUN_DIR/output.log`; then `vm_stop`. Prints `PASS <scenario>` or `FAIL <scenario> (kept <RUN_DIR>)` plus the last 40 lines of `output.log` and `serial.log`; removes passing run dirs; exits 1 if any failed. A trap kills a running QEMU of the current run on exit, `INT` or `TERM`.
- Produces (`test/vm/shell.sh <image>`): boots an overlay with `VM_DISPLAY=${QEMU_DISPLAY:-gtk}`, prints the ready-to-paste `ssh` command, waits for QEMU to exit, removes the run dir.
- Produces (`test/vm/void/lib.sh`, sourced after `lib.sh`):
  - `void_kernel_version <pkg>` prints the installed version of `<pkg>` (e.g. `6.18.67_1`).
  - `void_repo_version <pkg>` prints the version of `<pkg>` in `/opt/limen-test/repo`.
  - `void_migrate_conf` renames, in the guest's limine.conf, `# BEGIN 60-limine`/`# END 60-limine` to `# BEGIN limen kernels`/`# END limen kernels` and every `VOID_CMDLINE` to `CMDLINE` (SPEC 9.4 step 2).
  - `void_swap_hooks` removes both `60-limine` hooks and installs `/root/limen-dist/void/kernel.d/post-install/60-limen` (755) with the post-remove symlink `../post-install/60-limen` (SPEC 9.4 step 4).
  - `void_migrate` = `void_migrate_conf` + `void_swap_hooks`.
  - `void_install_local <pkg>` runs `xbps-install -y -i -R /opt/limen-test/repo <pkg>`; `void_remove <pkg>` runs `xbps-remove -y <pkg>`; both through `vm_ok`.
  - `void_block <begin> <end>` prints the guest limine.conf's lines from `<begin>` to `<end>` inclusive.
  - `void_expected_block <version> [<older>...]` prints, without a VM, the kernels block limen writes for those kernels with title `Void Linux`, macro `CMDLINE` and an initramfs for each.
  - `void_normalize_block` (stdin → stdout, no VM) drops the BEGIN, END and `# written by` lines and replaces `${VOID_CMDLINE}` with `${CMDLINE}`.

- [ ] **Step 1: Write the failing tests**

```bash
# lib_test.sh
. test/vm/lib.sh
mkdir -p "$tmp/img"; t_fails "image without manifest is not ready" vm_image_ready "$tmp/img"
touch "$tmp/img/manifest"; t_ok "image with manifest is ready" vm_image_ready "$tmp/img"
t_ok "assert_eq passes on equal" assert_eq a a "x"
t_fails "assert_eq fails on different" assert_eq a b "x"
# wait_ssh against a port nothing listens on, with a fake image dir holding a throwaway key
ssh-keygen -q -t ed25519 -N '' -f "$tmp/img/id_ed25519"; : >"$tmp/img/known_hosts"
IMAGE_DIR=$tmp/img RUN_DIR=$tmp/run; mkdir -p "$RUN_DIR"; echo 1 >"$RUN_DIR/port"
start=$SECONDS
t_fails "wait_ssh times out on a closed port" vm_wait_ssh 3
t_ok "wait_ssh gives up within twice its timeout" test $((SECONDS - start)) -le 6
t_done
```

```bash
# void_lib_test.sh
. test/vm/lib.sh; . test/vm/void/lib.sh
t_eq "$(cat <<'EOF'
# BEGIN limen kernels
# written by limen, edits are overwritten
/Void Linux
    comment: kernel 6.18.67_1
    protocol: linux
    path: boot():/vmlinuz-6.18.67_1
    module_path: boot():/initramfs-6.18.67_1.img
    cmdline: ${CMDLINE}
/Void Linux (older kernels)
//6.12.121_1
    protocol: linux
    path: boot():/vmlinuz-6.12.121_1
    module_path: boot():/initramfs-6.12.121_1.img
    cmdline: ${CMDLINE}
# END limen kernels
EOF
)" "$(void_expected_block 6.18.67_1 6.12.121_1)" "expected block with an older kernel"
old=$'# BEGIN 60-limine\n# written by /etc/kernel.d/post-install/60-limine, edits are overwritten\n/Void Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${VOID_CMDLINE}\n# END 60-limine'
t_eq "$(void_expected_block 6.18.67_1 | void_normalize_block)" "$(void_normalize_block <<<"$old")" "60-limine and limen blocks normalize to the same entries"
t_done
```

- [ ] **Step 2: Run them and see them fail**

Run: `test/vm/selftest.sh`. Expected: `selftest: failed` (lib.sh and void/lib.sh missing).

- [ ] **Step 3: Implement `lib.sh`, `run.sh`, `shell.sh` and `void/lib.sh`**

- [ ] **Step 4: Write `scenarios/migration.sh`**

In order:
1. `before=$(vm_ok "sha256sum /boot/EFI/limine/limine.conf")`; `vm_run "limen sync --dry-run"`; `assert_eq 1 "$VM_STATUS"`; `assert_eq "limen: /boot/EFI/limine/limine.conf still has the 60-limine markers: rename '# BEGIN 60-limine' to '# BEGIN limen kernels' and '# END 60-limine' to '# END limen kernels', nothing was changed" "$VM_STDERR"`; the checksum is unchanged.
2. `old=$(void_block '# BEGIN 60-limine' '# END 60-limine')`; `assert_contains "$old" "path: boot():/vmlinuz-" "60-limine wrote at least one entry"`.
3. `void_migrate_conf`; `vm_run "limen sync --dry-run"`; status 0; the dry-run stdout's block (from `# BEGIN limen kernels` to `# END limen kernels`, cut from the text after `would change to:`), normalized, equals `$old` normalized.
4. `void_swap_hooks`; `conf=$(vm_ok "cat /boot/EFI/limine/limine.conf")`; `vm_ok "limen sync"` prints a last line `limen: /boot/EFI/limine/limine.conf updated, previous version in limine.conf.old`; `/boot/EFI/limine/limine.conf.old` equals `$conf`; the new kernels block equals `void_expected_block "$(void_kernel_version linux6.18)"`.

- [ ] **Step 5: Run the self-test, then the scenario**

Run: `test/vm/selftest.sh`. Expected: `selftest: ok`.
Run (needs the image from Task 2 Step 7, as the normal user): `test/vm/run.sh void migration`. Expected: `PASS migration`, no run dir left under `$VM_OUT/runs/`, no `qemu-system-x86_64` process left.

- [ ] **Step 6: Check failure handling**

Create a throwaway `test/vm/void/scenarios/zz-fail.sh` containing `fail "deliberate"`, run `test/vm/run.sh void zz-fail`, and check: exit 1, `FAIL zz-fail (kept <dir>)` with `deliberate` in the printed output, the kept dir holds `serial.log` and `output.log`, and `pgrep -f "$VM_OUT/runs/void-zz-fail"` finds nothing. Delete `zz-fail.sh` and the kept dir; do not commit them.

- [ ] **Step 7: Commit**

```bash
git add test/vm/lib.sh test/vm/run.sh test/vm/shell.sh test/vm/void/lib.sh test/vm/void/scenarios/migration.sh test/vm/tests/lib_test.sh test/vm/tests/void_lib_test.sh
git commit -m "test: boot the VM image and run the migration scenario"
```

---

### Task 4: The remaining Void scenarios

**Files:**
- Create: `test/vm/void/scenarios/kernel-hook.sh`, `kernel-install-remove.sh`, `esp-permissions.sh`, `lock.sh`

**Interfaces:**
- Consumes: everything `lib.sh` and `void/lib.sh` produce (Task 3).

Each scenario starts from the pristine image and calls `void_migrate` first. `V=$(void_kernel_version linux6.18)`; conf = `/boot/EFI/limine/limine.conf`.

- [ ] **Step 1: `kernel-hook.sh`**

`vm_ok "xbps-reconfigure -f linux6.18"` output contains `limen: kernel $V is the default, no older kernels`; `void_block '# BEGIN limen kernels' '# END limen kernels'` equals `void_expected_block "$V"`; `vm_ok "limen sync"`'s last line is `limen: /boot/EFI/limine/limine.conf unchanged`; `/var/log/limen.log` contains a line ending in `kernel-hook: default $V, 0 older, 0 EFI updated, limine.conf updated`.

- [ ] **Step 2: `kernel-install-remove.sh`**

`O=$(void_repo_version linux6.12)`; `void_install_local linux6.12`; the block equals `void_expected_block "$V" "$O"`; `vm_reboot`; `uname -r` is `$V`; `void_remove linux6.12`; the block equals `void_expected_block "$V"` and `/boot/vmlinuz-$O` is gone; `vm_reboot`; `uname -r` is `$V`.

If xbps refuses the unsigned local repository, sign it in Task 2 with a throwaway key generated at build time (`xbps-rindex --sign` and `--sign-pkg`) and install that key into the image's `/var/db/xbps/keys/`; note the change in the commit message.

- [ ] **Step 3: `esp-permissions.sh`**

`vm_ok "umount /boot && mount -t vfat -o dmask=077,fmask=177 /dev/vda1 /boot"`; `vm_run --as tester "limen sync --dry-run"`: status 1, `VM_STDERR` starts with `limen: could not read /boot` and ends with `: permission denied, nothing was changed` (which path under `/boot` fails first is not pinned); `vm_run "limen sync --dry-run"` as root: status 0.

- [ ] **Step 4: `lock.sh`**

`before` = the conf's checksum; `vm_ok "setsid nohup flock /run/limen.lock sleep 120 >/dev/null 2>&1 </dev/null &"` (limen waits 60 s for the lock, so the holder outlives it); `vm_run "xbps-reconfigure -f linux6.18"` (do not assert its status: xbps ignores hook exit codes); its stdout and stderr together contain `limen: another limen run holds /run/limen.lock, nothing was changed`; the checksum equals `before`.

- [ ] **Step 5: Run all scenarios**

Run: `test/vm/run.sh void`. Expected: `PASS` for `esp-permissions`, `kernel-hook`, `kernel-install-remove`, `lock`, `migration`; exit 0.

- [ ] **Step 6: Commit**

```bash
git add test/vm/void/scenarios
git commit -m "test: cover the kernel hook, kernel installs, ESP permissions and the lock in the VM"
```

---

### Task 5: Registry fetch and publish, and the justfile

**Files:**
- Create: `test/vm/fetch.sh`, `test/vm/publish.sh`, `test/vm/tests/fetch_test.sh`, `justfile`

**Interfaces:**
- Consumes: `hash.sh`, `vm_image_dir`/`vm_image_ready` (Task 3).
- Produces: `test/vm/fetch.sh <image>`: exit 0 with `fetch.sh: <dir> is already here` if ready; otherwise downloads `manifest` first into `<dir>.tmp/` (removed first if present) with `curl --fail --silent --show-error --location` and, when `VM_IMAGE_TOKEN` is set, `Authorization: token $VM_IMAGE_TOKEN`; HTTP 404 on `manifest` exits **3** with `fetch.sh: no published <image> image for recipe <hash>`; then the other five files, `chmod 600 id_ed25519`, and the rename. `FETCH_BASE_URL` overrides the registry base (`$FORGEJO_URL/api/packages/$VM_IMAGE_OWNER/generic`) for tests.
- Produces: `test/vm/publish.sh <image>`: requires `VM_IMAGE_TOKEN` and a ready image dir; uploads the six files to `.../limen-vm-<image>/<hash>/`, `manifest` last; replaces files that already exist (DELETE then PUT, as ~/Code/vast-mklive/vast/publish.sh does).
- Produces (`justfile`, `set shell := ["bash", "-euo", "pipefail", "-c"]`): `test` (`zig build test --summary all` then `test/vm/selftest.sh`), `build` (`zig build -Doptimize=ReleaseSafe`), `vm-image image='void'` (`doas env XBPS_MIRROR_URL=https://mirror.hosaka.cc/voidlinux test/vm/{{image}}/build.sh`), `vm-fetch image='void'`, `vm-test image='void' *scenarios` (`test/vm/run.sh {{image}} {{scenarios}}`), `vm-shell image='void'`.

- [ ] **Step 1: Write the failing test `fetch_test.sh`**

Serve a fake registry from a directory with `python3 -m http.server` if `python3` exists, else skip with `SKIP fetch_test: no python3`:

```bash
# a published image for the fake recipe under $srv/limen-vm-fake/<hash>/, six files
FETCH_BASE_URL=http://127.0.0.1:$port VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh fake
t_ok "fetched image is ready" test -f "$tmp/out/fake-$h/manifest"
t_eq 600 "$(stat -c %a "$tmp/out/fake-$h/id_ed25519")" "private key is 600"
mkdir -p "$tmp/out/other-$h2.tmp"; echo junk >"$tmp/out/other-$h2.tmp/disk.qcow2"
status=0; FETCH_BASE_URL=http://127.0.0.1:$port VM_OUT=$tmp/out VM_RECIPES=$tmp test/vm/fetch.sh other || status=$?
t_eq 3 "$status" "an unpublished recipe exits 3"
t_fails "fetch into an existing tmp dir starts over and leaves no image" test -e "$tmp/out/other-$h2"
t_done
```

- [ ] **Step 2: Run it and see it fail**

Run: `bash test/vm/tests/fetch_test.sh`. Expected: failures (fetch.sh missing), or `SKIP` without python3.

- [ ] **Step 3: Implement `fetch.sh`, `publish.sh` and the `justfile`**

- [ ] **Step 4: Run the self-test and the recipes**

Run: `test/vm/selftest.sh` → `selftest: ok`. Run: `just --list` → the six recipes; `just test` → zig tests and `selftest: ok`.

- [ ] **Step 5: Commit**

```bash
git add test/vm/fetch.sh test/vm/publish.sh test/vm/tests/fetch_test.sh justfile
git commit -m "test: fetch and publish VM images and add just recipes"
```

---

### Task 6: CI workflow

**Files:**
- Create: `.forgejo/workflows/ci.yml`, `.forgejo/keys/d4:fe:01:8b:18:0e:5c:ea:25:00:50:a5:b5:77:78:2c.plist` (copied from `~/Code/vast-packages/keys/`)

**Interfaces:**
- Consumes: `selftest.sh`, `build.sh`, `fetch.sh` (exit 3 = not published), `publish.sh`, `run.sh`.

Workflow `CI`, on `push`, `pull_request` and `workflow_dispatch`. Both jobs use `ghcr.io/void-linux/void-glibc-full:latest` with env `FORGEJO_URL: https://code.hosaka.cc`, `XBPS_MIRROR_URL: https://mirror.hosaka.cc/voidlinux`, `ZIG: zig0.17`, and share this preparation: write `/etc/xbps.d/00-repository-main.conf` with `repository=$XBPS_MIRROR_URL/current`, `xbps-install -Syu xbps` then `-yu`, install `git`, check out as ~/Code/vast-mklive's workflow does (`git clone --no-checkout --filter=tree:0 "$FORGEJO_URL/$FORGEJO_REPOSITORY.git" .`, `safe.directory`, `git checkout "$FORGEJO_SHA"`), then add `/etc/xbps.d/20-vast-packages.conf` with `repository=https://hosaka.cc/void/current`, copy `.forgejo/keys/*.plist` to `/var/db/xbps/keys/`, and install the job's packages.

- **unit**, `runs-on: linux-amd64`, container options `--platform linux/amd64`: packages `zig0.17 shellcheck shfmt util-linux python3 openssh` (python3 so `fetch_test.sh` runs instead of skipping, openssh for `ssh-keygen` in `lib_test.sh`); steps `zig0.17 build test --summary all`, `zig0.17 fmt --check src build.zig`, `! grep -rn "Void\|VOID\|xbps" src/`, `test/vm/selftest.sh`.
- **vm**, `runs-on: linux-amd64-privileged`, `needs: unit`, container options `--privileged --platform linux/amd64 -v /dev:/dev`, env `VM_IMAGE_TOKEN: ${{ secrets.VM_IMAGE_TOKEN }}`: packages `zig0.17 qemu-system-amd64 qemu-img edk2-ovmf openssh curl jq btrfs-progs dosfstools util-linux nodejs`; steps: fail early with a clear message unless `/dev/kvm` is writable; `test/vm/fetch.sh void`, and on exit 3 `test/vm/void/build.sh` and remember that it was built (step output); `test/vm/run.sh void`; publish with `test/vm/publish.sh void` only `if: success() && <built in this run> && forgejo.event_name == 'push' && forgejo.ref == 'refs/heads/main'`; on `failure()`, `actions/upload-artifact@v3` of `out/vm/runs/` and `out/vm/void-*.tmp/firstboot.log`.

- [ ] **Step 1: Write the workflow and copy the key**

- [ ] **Step 2: Validate**

Run, with a throwaway venv in the session scratch dir (the author's machine has no PyYAML; do not install packages system-wide): `python3 -m venv "$S/yaml" && "$S/yaml/bin/pip" -q install pyyaml && "$S/yaml/bin/python" -c 'import yaml; yaml.safe_load(open(".forgejo/workflows/ci.yml"))'`. Expected: no error. Check by reading that every script path in the workflow exists and that the `publish` condition matches the text above.

- [ ] **Step 3: Commit**

```bash
git add .forgejo
git commit -m "ci: run unit tests and the VM scenarios on Forgejo"
```

- [ ] **Step 4 (needs the author): First CI run**

The author pushes the branch (the executor never pushes) and creates the `VM_IMAGE_TOKEN` secret (`read:package`, `write:package`). Expected: **unit** green; **vm** fetches nothing, builds the image, runs all five scenarios green. The image is not published from a branch; the first push to `main` publishes it.

---

### Task 7: Document the harness

The README is written for people who find limen as an alternative to the other limine-* tools, not for the author: harness details go to `test/vm/README.md`, and the README only points there.

**Files:**
- Create: `test/vm/README.md`
- Modify: `README.md` (a "Development" section before the License line), `docs/SPEC.md` (section 13, last sentence of the VM tests bullet)

- [ ] **Step 1: `test/vm/README.md`**

Cover: what the VM tests are and that they never touch the host's boot setup; requirements (QEMU, OVMF, an ssh client, `/dev/kvm` access); `test/vm/void/build.sh` as root (loop devices) or `test/vm/fetch.sh void` (`VM_IMAGE_TOKEN` if the package is private); `test/vm/run.sh void [scenario...]` as a normal user; `test/vm/shell.sh void`; the `just` recipes as shortcuts for the same; the scenario list with one line each; where failed runs are kept; the environment variables from Global Constraints; the CI jobs and the `VM_IMAGE_TOKEN` secret.

- [ ] **Step 2: README "Development"**

Two or three sentences: `zig build test` runs the unit and golden tests; `just test` adds the shell self-test; the QEMU acceptance tests are described in `test/vm/README.md`.

- [ ] **Step 3: SPEC section 13**

Replace "The harness gets its own plan after M1's code." with "The harness is described in docs/superpowers/specs/2026-12-08-vm-test-harness-design.md."

- [ ] **Step 4: Commit**

```bash
git add test/vm/README.md README.md docs/SPEC.md
git commit -m "docs: describe the VM test harness"
```
