# limen with Secure Boot

## Intent

limen keeps Limine booting on a machine with Secure Boot on, as limine-entry-tool does. This is feature parity for
people who switch from the limine-* tools, CachyOS users above all, who set Secure Boot up with sbctl and
`limine enroll-config` and expect it to keep working. The user does not need Secure Boot for their own machine: it is
support "because we can", and parity. In their words: "if the feature itself is sound and the problem is the distro
lack of package specific hooks (like on Void) we should still ship it".

It is opt-in, with `secure_boot = yes` in `/etc/limen.conf`, and off by default. The user will not turn it on for
their own machine (Void, dual boot with Windows, Secure Boot off today), because on Void it asks for a `limen sync` by
hand after an update that rebuilds the initramfs without a kernel update, such as nvidia's (see "Rebuilds outside
limen's hooks"). They will turn it on once to check it on real hardware after the VM passes, as long as nothing can
leave the machine unbootable. With the switch off, nothing changes for them.

Today limen breaks a Secure Boot setup in two ways:

- At the next limine package update, limen replaces an enrolled, signed Limine binary with the plain packaged copy.
  With Secure Boot on, the firmware refuses it.
- A binary limen leaves alone keeps its enrolled hash, which stops matching at limen's next write to limine.conf.
  Limine stops at the next boot. With limen's snapper plugin, the next write is the next snapshot.

With the switch off, limen no longer does either of these: it refuses instead and names the switch.

The facts below come from the sources listed in the appendix.

## How Limine does it

- **The slot.** A Limine EFI binary holds the marker `++CONFIG_B2SUM_SIGNATURE++` followed directly by 128 ASCII
  characters. Unenrolled, these are 128 `0`. Enrolled, they are the BLAKE2b-512 digest of limine.conf in hex, as
  `b2sum` prints it. `limine enroll-config <binary> <hash>` changes only these 128 bytes, so any signature on the
  binary stops being valid. `limine enroll-config --reset <binary>` writes the 128 `0` back.
- **The check.** An enrolled hash is checked on every boot, with Secure Boot on or off. A mismatch stops the boot
  with `!!! CHECKSUM MISMATCH FOR CONFIG FILE !!!`. An enrolled hash also turns off the config editor.
- **Enforcement.** When Secure Boot is on (`SecureBoot` is 1 and `SetupMode` is 0) and a hash is enrolled, every
  path in limine.conf needs a BLAKE2b hash suffix (`path#<128 hex>`), or Limine stops with `Secure Boot is active
  and URI ... has no associated hash!`. A hash mismatch always stops the boot then. There are three exceptions.
  Images chainloaded with the `efi` protocol need no hash, because the firmware checks their signature. A wallpaper
  or font with no hash is skipped silently.
- **Secure Boot on, nothing enrolled.** Limine boots with none of the above. Only the firmware checks the binary's
  signature. This has been the rule since Limine 12.0.0. 11.2.0 was stricter, and 11.2.1 reverted it.
- **What gets signed.** Only the Limine binary. Kernels and initramfs images are checked through their hashes in
  the enrolled limine.conf.
- **Where Limine reads limine.conf.** Started from a binary, Limine reads the first existing file of
  `<binary's directory>/limine.conf`, `/boot/limine/limine.conf`, `/boot/limine.conf`, `/limine/limine.conf` and
  `/limine.conf`, on the ESP, ignoring case. limen's own search (SPEC §6.1) is a different list, so the two can
  disagree.
- **Limine's next slot.** Limine's development branch (unreleased) widens the slot to 256 characters, for BLAKE3.
- **limine-entry-tool.** It is opt-in with `ENABLE_ENROLL_LIMINE_CONFIG=yes`. A pre hook restores a pristine binary
  from a tar backup. A post hook enrolls `b2sum` of the ESP's limine.conf into `EFI/limine/limine_<arch>.efi`, and
  then runs plain `sbctl sign` on it, in place, when sbctl is set up. The fallback `EFI/BOOT/BOOTX64.EFI` is never
  enrolled or signed. Nothing handles a crash between the two hooks.
- **sbctl.**
  - Keys live in `/var/lib/sbctl/keys`, inside the root subvolume, so they roll back with it.
  - `sbctl sign [-o <output>] [-s] <file>` signs a file. `-s` saves the path in sbctl's database, which `sbctl
    sign-all` re-signs.
  - sbctl ships hooks for pacman (`sign-all -g` after a transaction), kernel-install and Gentoo's installkernel.
    It has none for xbps.
  - `sbctl enroll-keys` refuses to enroll keys without Microsoft's certificates (`-m`), because firmware such as a
    GPU's option ROM may then stop working. The override is `--yes-this-might-brick-my-machine`.
- **The test firmware.** Void's `edk2-ovmf` ships `OVMF_CODE.secure.4m.fd`, and the template `OVMF_VARS.4m.fd`
  holds no keys, which is setup mode. Void and Arch both package sbctl (Void has 0.18).

## Rebuilds outside limen's hooks

Under enforcement, every entry for an installed kernel needs the hash of its files. An initramfs rebuilt without
limen running afterwards would leave a stale hash, and that entry would stop at boot. Such rebuilds are routine:

- **Void.** A package with the `initramfs-regenerate` trigger, such as `nvidia-dkms`, rebuilds every initramfs
  through `/usr/libexec/xbps-triggers/initramfs-regenerate`. That trigger runs only
  `etc/kernel.d/post-install/20-initramfs`, never the other kernel hooks, so `60-limen` does not run. xbps has no
  hook that runs after a transaction. On the user's machine the initramfs (111 MB) carries nvidia's driver and
  firmware.
- **Arch.** mkinitcpio's `90-mkinitcpio-install.hook` rebuilds on firmware, systemd, cryptsetup, dkms and
  `modprobe.d` changes, where `95-limen.hook` does not fire.
- **sbctl.** On Arch, sbctl's pacman hook re-signs every file saved in its database after limen's hook, a saved
  `/boot/vmlinuz-*` included.

The user ruled out hook workarounds, such as a shutdown script on Void or mkinitcpio's triggers on limen's pacman hook:
"I really like the current design of us having basically one 60-limen hook for kernel post-install, it's quite clean.
If enrollment would force us into these hook workarounds, that's pretty much a show stopper." So with the switch on,
the installed kernels' entries boot copies in limen's store (§6). A rebuild outside the hooks cannot break them. The
rebuilt initramfs is used once limen next runs: at a kernel update, a snapshot, or a `limen sync` by hand.

On CachyOS this rarely needs anything by hand. snap-pac takes a snapshot after every pacman transaction, after
mkinitcpio's hook, and limen's snapper plugin syncs on it, so a rebuild is picked up in the same transaction. The plan
verifies this order in the Arch image, which has snap-pac. Plain Arch without snap-pac, and Void, need the sync by
hand, and Arch gets no extra pacman triggers, by the user's call: "we can keep the same 'manual sync' on Arch as well".

## Goals

- A switch, `secure_boot = no | yes` in `/etc/limen.conf`, off by default.
- With the switch off, limen never breaks an enrolled or signed binary:
  - a signed binary is not replaced by the plain packaged copy, which with Secure Boot on would not boot
  - a limine.conf write that an enrolled binary would not match does not happen
  - in both cases limen says so and names the switch
  - on a machine with nothing enrolled or signed, nothing changes at all
- With the switch on, limen keeps each Limine binary on the ESP the way the user set it up:
  - an enrolled binary gets limine.conf's hash at every limine.conf write
  - a signed binary is signed again with sbctl whenever limen rewrites it
  - a plain binary stays plain
- With the switch on, the installed kernels' entries boot store copies with hashes, as snapshot entries do. Every
  entry limen renders then boots under enforcement, and a rebuild outside limen's hooks cannot break one.
- With the switch on, `limen sync` enrolls the right hash again when an enrolled hash does not match limine.conf, also
  when limine.conf itself is unchanged, for example after a hand edit.
- `limen verify` reports what would stop the next boot:
  - an enrolled hash that does not match limine.conf, with the switch on or off
  - with the switch on and a binary both enrolled and signed, the paths in limine.conf that have no hash, which
    Limine refuses under enforcement
- A README section on Secure Boot: set it up with the upstream tools, set `secure_boot = yes`, and limen keeps it.
- Test scenarios on the Void image boot with Secure Boot on and keys enrolled, through a sync, a kernel update, an
  initramfs rebuilt outside the hooks, a snapshot boot and a rollback. One scenario on the Arch image runs with
  sbctl's pacman hook and snap-pac. After that, the user's machine, once.

## Non-goals

- Creating or enrolling firmware keys, or turning Secure Boot on or off. That is sbctl's job and the firmware's.
  limen still never writes EFI variables.
- Hook workarounds for rebuilds outside limen's hooks: no shutdown sync on Void, no extra triggers on limen's
  pacman hook.
- Signing anything but Limine binaries.
- Signing tools other than sbctl, such as sbsign or pesign. limine-entry-tool supports only sbctl as well.
- Enrolling a binary the user left plain. The user enrolls once with `limine enroll-config`, and limen keeps it.
- An escape hatch of limen's own. The user's words: "We don't need any custom escape hatches beyond what limine
  already does, we stay compliant with the upstream tools and don't try to be clever about it." A binary the user
  leaves plain stays plain, and that is all.
- Hashes on entries outside limen's blocks. limen still writes only its blocks. `verify` names the paths that lack
  one.
- An `enroll_snapshots` switch. The user asked about one. It isn't needed: snapshot entries carry hashes already and
  sit in the enrolled file. And it couldn't work: the enrolled hash covers all of limine.conf, and enforcement
  refuses any path without a hash.
- Tools for recovering from a power cut between renaming the binaries and renaming limine.conf. SPEC describes the
  recovery by hand.
- Limine's 256-character BLAKE3 slot. limen enrolls BLAKE2b-512 into the 128-character slot of released Limine, and
  refuses a wider slot (§1).
- Signing in `--dry-run`, which only says what it would do.

## Anti-goals

- With the switch off, on a machine with nothing enrolled or signed, anything changes: entries, messages, log lines,
  files on the ESP, or a program run.
- With the switch on, a run that finishes leaves an enrolled binary whose hash does not match limine.conf, or an
  unsigned binary where a signed one was.
- limen enrolls or signs a binary the user left plain.
- The VM scenarios pass, but the user's machine needs anything beyond the README.

## Constraints

- sbctl becomes the only program limen runs. This is an exception to SPEC goal 4 and invariant 7. limen runs it
  only with the switch on, and only to sign a Limine binary it rewrites when the binary on the ESP is signed.
- Each binary and limine.conf keep their atomic replace and the FAT sync order of SPEC §6.3.
- Invariant 8 still holds: a second run with no change plans nothing. A current, signed and enrolled binary is not
  rewritten, so a byte comparison with the packaged binary no longer decides an update.
- No distribution names under `src/`. sbctl is found by name.
- New pure code gets fuzz tests: reading the slot, reading the PE's certificate table and the comparison that
  ignores the signature.
- A release note.

## Approaches

**Per binary or by setting.** The first question was how limen learns what to keep.

- **A. Follow the ESP, per binary (chosen).** limen reads each Limine binary's state from the ESP and keeps it. The
  user turns enrollment and signing on once with the upstream tools, `limine enroll-config` and `sbctl sign`, as the
  Limine and CachyOS docs describe. A plain fallback stays plain, as with limine-entry-tool. The user's words: "with
  this limen does not make any assumptions about what user wants".
- **B. A setting that enrolls and signs every binary,** like limine-entry-tool's `ENABLE_ENROLL_LIMINE_CONFIG`. Not
  chosen: it enrolls the fallback that limine-entry-tool leaves alone, and makes an assumption the ESP already
  answers.

The switch that came later does not bring B back. It decides whether limen takes part at all, and A still decides
what happens to each binary.

**Hashes on the installed kernels' entries.** The builder check found the rebuilds above.

- **Store copies (chosen).** The entries boot copies in limen's store, as snapshot entries do. A rebuild outside the
  hooks waits for limen's next run, and the entry boots the previous pair until then. This needs no hooks.
- **Hashes on the files in `/boot`, with hooks for every rebuild.** limen's pacman hook would take mkinitcpio's
  triggers. Void has no hook after its trigger, so it would need a workaround such as a sync at shutdown, which the
  user ruled out.

**On by default or behind a switch.** Store copies make the price explicit: on Void, the user would run `limen sync`
after an nvidia update to boot the rebuilt initramfs. The user does not want that for their own machine, so the
feature is behind a switch, off by default.

**Signing without sbctl** was looked at and dropped:

- Signing natively needs RSA signing and the Authenticode format, neither in Zig's standard library, and limen would
  read sbctl's private keys. That is too much security-critical code to own.
- Leaving signing to sbctl's pacman hook doesn't work either. The hook runs only in a pacman transaction, so after a
  timeline snapshot the binary would sit unsigned until the next one, and a reboot in between doesn't boot. xbps has
  no such hook.

## Design

### 1. A binary's state

- **Enrolled:** the 128 bytes after the first marker are not all `0`.
- **Signed:** the PE's certificate table (data directory entry 4, `IMAGE_DIRECTORY_ENTRY_SECURITY`) has a non-zero
  size.
- **A wider slot:** a hex digit directly after the 128 bytes, as in Limine's development branch. limen does not
  enroll into such a slot. With the switch on, a run that would rewrite such an enrolled binary fails before changing
  anything, and says that this Limine's slot is not supported yet. An unenrolled binary with a wider slot needs no
  slot written, and is handled like any plain binary.

Both are read from the binary on the ESP, before anything replaces it. A packaged binary is always plain.

### 2. Which binaries are enrolled

An enrolled binary only gets limen's hash when Limine, started from it, reads limen's limine.conf. That means the
first existing file in Limine's order for that binary's directory (above) is the file limen writes. Any other
enrolled binary belongs to another config and is left alone, and `sync` warns that it was not enrolled again, naming
the binary and the file it reads. The safety net of §3 ignores such a binary too.

The common layouts all agree with limen:

- Void: `EFI/limine/BOOTX64.EFI` next to `EFI/limine/limine.conf`.
- CachyOS: `EFI/limine/limine_x64.efi` and `EFI/BOOT/BOOTX64.EFI` with `limine.conf` at the ESP root.

### 3. With the switch off

limen behaves as today, with two refusals. Each is only reached when the ESP holds a binary that the user enrolled
or signed. Nothing else changes, and sbctl is never run.

- **A signed binary that §6.4 would update** is left as it is, with a warning, and the run goes on. Suggested text:
  `limen: warning: /boot/EFI/limine/limine_x64.efi is signed, so it was not updated from
  /usr/share/limine/BOOTX64.EFI, set secure_boot = yes in /etc/limen.conf to have limen sign it`.
- **A run that would write limine.conf while an enrolled binary (§2) is on the ESP** fails before changing anything.
  The new text would not match the binary's hash, and Limine would stop at the next boot. Suggested text:
  `limen: /boot/EFI/limine/limine_x64.efi has a hash of limine.conf enrolled, which this change would break, set
  secure_boot = yes in /etc/limen.conf, nothing was changed`. A run that writes no limine.conf goes ahead.

This also covers a switcher from limine-entry-tool who has not set the switch yet: their first `limen init` or
`limen sync` fails with that message, instead of breaking the boot.

### 4. With the switch on: what a run does with each binary

For every Limine binary on the ESP (the candidates of SPEC §6.4, every CPU type, also one with no packaged binary of
its type), the run works out what the binary should become:

- **Content:** the packaged binary of its CPU type when §6.4 updates it today (`update_efi = yes`, a normal boot and
  a packaged binary of that type), otherwise its own bytes.
- **Slot:** when the binary is enrolled and §2 applies, the hash of the limine.conf text the run leaves behind. That
  is the new text, or the current text when the run writes none. Otherwise the slot stays as it is.
- **Signature:** when the binary is signed, sbctl signs the result. Otherwise it gets none.

The binary is rewritten when content or slot differ from the binary on the ESP. The signature is ignored in that
comparison. So:

- a limine package update rewrites the binary, as today, now enrolled and signed again
- a limine.conf change rewrites every enrolled binary
- with no change, nothing is rewritten

My call: with `update_efi = no`, and in the commands that write limine.conf in a snapshot boot (rollback), enrolled
binaries are still enrolled again, from their own bytes. Otherwise limen's own write to limine.conf would stop the
next boot. `update_efi = no` keeps turning off only the update from the packaged binaries.

The comparison that ignores the signature is the builder's to design. It must:

- leave out what sbctl's signing adds or changes: the certificate table, the security directory entry, the PE
  checksum if sbctl sets it, and any padding before the table
- be checked against a binary that the real sbctl signed, in the VM
- still detect a limine package update

### 5. With the switch on: order and the window between the renames

- All new binaries are prepared first, each as a temporary file in its own directory: content, slot, signature,
  synced. If anything fails, including sbctl, the run stops before renaming anything. It removes its temporary
  files, and the message says that nothing was changed. The kernels' entries boot store copies, so a run that
  changes nothing always leaves a state that boots.
- Then the binaries are renamed, then limine.conf, as today. A power cut can only land between those renames and
  their directory syncs.
- A two-phase run (SPEC §12.1) writes limine.conf twice. Each write is preceded by the binaries enrolled for its
  text. Outside the windows between renames, the enrolled binaries always match limine.conf on the ESP. The builder
  decides whether both sets are prepared up front.
- A power cut inside the window leaves the binaries enrolled for the new text and limine.conf at the old one.
  Limine stops at the next boot with the checksum mismatch, with Secure Boot on or off. Recovery, for SPEC and not
  the README: boot something else (the firmware's boot menu, another system, a live USB), enter the system with
  chroot and run `limen sync`. It signs with the system's own keys and sees the snapshots.

### 6. With the switch on: store copies for the installed kernels

- The kernels block names store copies, as the snapshots block does: `path: boot():/limen/store/<32 hex>#<128 hex>`
  and the same for `module_path`. Each run copies each installed kernel's vmlinuz and initramfs from the ESP root
  into the store when their digests have no copy yet. Copies are named by content, so a snapshot of the same kernel
  shares them. On the user's machine the store already holds exactly the current pair.
- A rebuild outside limen's hooks leaves the entry on the previous copy until limen's next run. That run copies the
  new file and renders the new digest.
- The store copies of the installed kernels come first in the space guard (SPEC §8.5). Snapshot entries are pruned
  before them. When even that cannot make room, the run fails with nothing changed, and the previous copies keep
  booting. How the copies are tracked (records, or the kernels block itself) and freed is the builder's call. A copy
  that no entry names is deleted as store files are today.
- Each run hashes every kernel and initramfs in the ESP root, as capture already does for a new snapshot. This is
  measured in the VM. Caching digests stays out (SPEC §15) unless it is slow.
- Invariant 4 ("live kernel paths never get a hash suffix") becomes: with the switch off, never.
- Turning the switch off: the next sync renders the entries with the ESP root files again, and copies that nothing
  names any more are deleted. An enrolled binary then hits the refusal of §3, so the user resets enrollment first.
  SPEC describes this, and the README does not.

### 7. With the switch on: commands that replace kernel files

`restore-kernels`, `rollback`, `rollback --undo` and `rollback --finish` write `<esp>/vmlinuz-*` and
`<esp>/initramfs-*.img`. Before each reports success, three things hold:

- the kernels block names store copies of the files the next normal boot should use
- every hash in limen's blocks matches its file
- the enrolled binaries match limine.conf

Their restores already come from store copies. `restore-kernels` writes no limine.conf today, so it starts to with the
switch on. The builder works out how. A rollback from a snapshot boot runs under Secure Boot in the VM.

### 8. With the switch on: signing with sbctl

- limen runs `sbctl sign` on the temporary file, in place or with `-o`, and never with `-s`, so that the temporary
  path never enters sbctl's database. The builder picks the form.
- sbctl is found through `PATH`. When `PATH` is empty or unset, as it can be in hooks, a short fixed list of the
  usual directories is tried. The builder confirms what the snapper plugin and the package hooks get.
- After signing, limen checks that the file is signed and that its content and slot are what it prepared.
- When sbctl is missing, not set up or fails, the run fails with nothing changed. The message names the binary and
  gives sbctl's own error.
- sbctl's keys roll back with the root. A rollback to a snapshot from before Secure Boot was set up leaves a root
  without them, and every run that needs signing then fails with nothing changed. That is safe, and the README tells
  the user to keep a copy of the keys, as sbctl's docs do.
- With `--root`, sbctl would sign with the running system's keys, so a `--root` run that needs signing fails, saying
  so. The recovery of §5 uses chroot instead.
- A `--dry-run` says which binaries it would enroll and sign, and runs nothing.

### 9. verify

- An enrolled binary (§2) whose hash does not match limine.conf is a problem, with the switch on or off. Limine stops
  at the next boot. With the switch on, the next sync enrolls the binary again. With it off, the message names the
  switch. This check runs in a snapshot boot too, since it does not depend on `efi_dir`.
- With the switch on, the store copies of the installed kernels are checked like every store file (SPEC §8.10), and
  repaired the same way.
- With the switch on and a binary both enrolled and signed, each path outside limen's blocks that has no hash gets a
  warning. The `efi` protocol, wallpapers and fonts are exempt. The builder takes the list of path options from
  Limine's CONFIG.md.
- With the switch on, `verify --repair` enrolls again wherever it already repairs EFI binaries.
- limen does not check that a signature is valid. That would need the firmware's keys.

### 10. Messages and log

The plan fixes the exact text. Suggested shapes, besides those of §3:

- `limen: enrolled limine.conf in /boot/EFI/limine/limine_x64.efi and signed it`, or without `and signed it` for an
  unsigned binary.
- A binary updated from the packaged one at the same time: `limen: updated /boot/EFI/limine/limine_x64.efi from
  /usr/share/limine/BOOTX64.EFI, enrolled limine.conf and signed it`.
- A signing failure: `limen: could not sign /boot/EFI/limine/limine_x64.efi with sbctl: <sbctl's error>, nothing was
  changed`.
- The log line counts these with the EFI updates or beside them. The builder decides.

### 11. SPEC, README, release note

- **SPEC:**
  - goal 4 and invariants 4, 7 and 9
  - §6.3 and §6.4: the state per binary, both refusals, the comparison, the `update_efi = no` exception, the search
    order of §2
  - §7: kernel entries with the switch on
  - §8.5: the store copies of the installed kernels in the space guard
  - §8.9 and §8.11: kernel files with the switch on
  - §8.10: `verify`
  - §9: hooks and the plugin may run sbctl, and the rebuilds outside the hooks
  - §11: `secure_boot`
  - §12.1 and §13
  - §14: milestone M10, with a check on the user's machine
  - §15: config enrollment leaves "Later"
  - §2: parity with limine-entry-tool's enrollment
  - the recovery after a power cut in the window (§5), and turning the switch off (§6)
- **README:** a short "Secure Boot" section:
  - set it up with sbctl's own steps, which keep Microsoft's certificates (link sbctl's docs)
  - sign each Limine binary with `sbctl sign -s`, and enroll with `limine enroll-config <binary> $(b2sum
    limine.conf)`
  - set `secure_boot = yes` and run `limen sync`, and limen keeps it from then on
  - an initramfs rebuilt by a package without a kernel update, such as a graphics driver's, is booted from the next
    `limen sync` on, which a snapshot or kernel update also runs
  - keep a copy of sbctl's keys, as they roll back with the root
  - my call: Windows with BitLocker may ask for its recovery key once the firmware's keys change

  The CachyOS section gets a line: a Secure Boot setup from limine-entry-tool needs `secure_boot = yes`.
- **Release note:** Added. With `secure_boot = yes`, limen keeps enrolled and signed Limine binaries enrolled and
  signed, and the installed kernels' entries boot hashed store copies. With it off, limen refuses to break an enrolled
  or signed binary. `verify` reports an enrolled hash that does not match limine.conf.

### 12. Testing

- **Unit and golden tests.**
  - `test_support.peImage` grows an enrolled slot, a wider slot and a fake certificate table.
  - A signing seam with a fake signer keeps sbctl out of `zig build test`.
  - Switch off:
    - a signed binary is not updated, with the warning
    - a write blocked by an enrolled binary changes nothing
    - a run that writes nothing goes ahead
    - a plain ESP gives exactly today's output
  - Switch on:
    - enrolling again after a limine.conf change
    - no write when everything is current
    - a package update keeps enrollment and signature
    - a plain fallback beside an enrolled main stays plain
    - an enrolled binary that reads another config is left alone
    - a signing failure writes nothing
    - a wider slot refuses
    - `update_efi = no` still enrolls again
    - kernel entries name store copies, and a rebuilt initramfs is copied at the next run
    - the space guard prunes snapshot entries before the installed kernels' copies
    - each `verify` finding
    - `restore-kernels` and the rollback commands keep the hashes matching
  - Fuzz tests cover the slot, the certificate table and the comparison.
- **VM harness.** It can start a VM with `OVMF_CODE.secure.4m.fd`, `-machine q35,smm=on` and
  `-global driver=cfi.pflash01,property=secure,value=on`. Each run already copies its VARS file. Whether all
  scenarios move to the secure firmware, which stays in setup mode and so with Secure Boot off, is the builder's
  call. The Void and Arch images get sbctl. The user rebuilds both.
- **Void scenarios,** with `secure_boot = yes`.
  - A Secure Boot scenario. From setup mode, create and enroll keys inside the VM, then follow the README's steps.
    Reboot, and check that `SecureBoot` is 1 and that Limine started the system. Then check each of these:
    - a kernel reinstall through the hook, then a reboot
    - an initramfs rebuilt by the `initramfs-regenerate` path, then a reboot on the previous copy, then `limen
      sync` and a reboot on the new one
    - a snapshot, then booting its entry
    - a hand edit of limine.conf followed by `limen sync`, then a reboot
    - a hand edit without a sync: Limine stops, and the serial log shows the checksum mismatch
  - A rollback from a snapshot boot under Secure Boot, through `--finish`.
  - With sbctl missing, a sync that needs signing fails and leaves the ESP unchanged.
  - With the switch off and an enrolled binary, a sync that would write limine.conf refuses, and the system still
    boots.
  - The hash limen enrolls is the one Limine computes. The first scenario proves it.
- **Arch scenario.** A limine upgrade and an initramfs rebuild through pacman, with sbctl's pacman hook and snap-pac
  installed and the binary saved in sbctl's database. The binary stays enrolled and signed, the rebuilt initramfs is
  copied in the same transaction, and the system boots.
- **The user's machine (M10 check),** once, then the switch goes back off.
  - Before starting, have the BitLocker recovery key at hand.
  - Put the firmware into setup mode, and enroll keys with sbctl, including Microsoft's certificates.
  - Follow the README, and boot.
  - Check that Windows boots from Limine's `efi` entry.
  - Run a sync, take a snapshot and boot its entry, then reboot.
  - Undo it: reset the enrollment, set the switch off, sync, and turn Secure Boot off in the firmware if wanted.

## Left to the builder

- The exact messages and log lines (§3, §10).
- The comparison that ignores the signature (§4).
- How the store copies of the installed kernels are tracked and freed (§6).
- How `restore-kernels` and the rollback commands keep the kernels block current (§7).
- How sbctl is run and found (§8).
- The signing seam for tests.
- Whether the two phases are prepared up front (§5).
- The list of path options for `verify` (§9).
- The harness changes, and whether every scenario runs on the secure firmware (§12).

## Calls made while writing this up

- Enrolled binaries whose Limine would read another limine.conf are left alone, with a warning (§2).
- With the switch off, a signed binary is skipped with a warning and the run goes on, while a write blocked by an
  enrolled binary fails the run (§3).
- `update_efi = no` and rollback in a snapshot boot still enroll again, from the binary's own bytes (§4).
- Every Limine binary on the ESP counts, also one with no packaged binary of its type (§4).
- A wider slot refuses with the switch on (§1).
- `--root` refuses signing, and the recovery after a power cut uses chroot (§5, §8).
- sbctl's keys rolling back with the root is handled by failing safely, plus a README line (§8).
- `verify` warns about paths without a hash outside limen's blocks only while a binary is enrolled and signed (§9).
- The README mentions BitLocker's recovery key (§11).
- One Arch scenario for sbctl's pacman hook and snap-pac, on top of the Void scenarios (§12).

## Appendix: sources

- Limine v12.11.3 (https://github.com/limine-bootloader/limine): `common/lib/config.c` (`init_config`, the slot
  and the checksum panic), `host/limine.c` (`enroll_config`), `common/lib/uri.c` (path hashes), `common/entry.s3.c`
  (Secure Boot detection), `CONFIG.md` ("Paths", "Location of the config file", `editor_enabled`), `USAGE.md`
  ("Secure Boot") and `ChangeLog` (11.2.0, 11.2.1, 12.0.0). Trunk's `host/limine.c` for the wider slot.
- limine-entry-tool master 1.41.1 (https://gitlab.com/Zesko/limine-entry-tool): `limine-common-functions`
  (`enroll_config`, `reset_enroll_config`, `sb_sign`), the hooks `post.d/90-limine-enroll-config` and
  `pre.d/10-limine-reset-enroll`, and `limine-entry-tool.conf`.
- sbctl master (https://github.com/Foxboron/sbctl): `contrib/pacman/ZZ-sbctl.hook`, `cmd/sbctl/sign.go`, the
  `enroll-keys` man page and the FAQ on option ROMs.
- The CachyOS wiki, "Secure Boot setup", Limine tab.
- edk2 `OvmfPkg/README` ("Secure Boot", "SMM support"). Void's `edk2-ovmf` ships `OVMF_CODE.secure.4m.fd`.
- Void's `xbps-triggers` 0.131: `/usr/libexec/xbps-triggers/initramfs-regenerate` and `dkms`. `nvidia-dkms` declares
  both triggers.
- The user's machine, read on 2026-12-14:
  - the `SecureBoot` variable is 0 and `SetupMode` is 0, so a platform key is enrolled and Secure Boot is off
  - `EFI/limine/BOOTX64.EFI` is neither enrolled nor signed
  - the initramfs carries nvidia 620.85.02's modules and firmware
  - the ESP is 4 GB with 3.8 GB free, and limen's store holds exactly the current kernel pair
