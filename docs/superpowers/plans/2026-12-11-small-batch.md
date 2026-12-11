# Small Batch Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let the user choose where the Limine EFI binary comes from and send the log line to syslog, and settle the four items parked after M3.

**Architecture:** Two new config keys: `efi_dir` replaces the hardcoded `/usr/share/limine`, and `log = file | syslog` picks where `appendLog` writes. The syslog writer is a new I/O module that sends one datagram to `/dev/log`. If that fails, it falls back to the file. The atomic-write helpers report a landed rename, so a sync that fails after it names the sync. The skipped-kernel warning names the modules directory under `--root`.

**Tech Stack:** Zig 0.17.1, std only, Linux syscalls through `std.os.linux`.

**Spec:** docs/SPEC.md. This batch has no section of its own, by the user's choice. The tasks update §5.4, §6.3, §6.4, §8.9, §8.10, §9.2, §9.3, §11 and §15. The user decided the open design choices on 2026-12-11:
- `efi_dir` is a directory, and files are matched by name as today.
- `log = syslog` falls back to the file and warns.
- The `restore-kernels --force` window stays, and SPEC says why.

## Global Constraints

- **Code:**
  - Zig 0.17.1, std only.
  - No libc, and limen never runs another program.
  - Pure modules stay pure, and I/O goes in I/O modules (SPEC §5.4 marks each).
  - The commit hook rejects `Void|VOID|xbps` anywhere under `src/`, tests included. Never spell those, and never split strings to dodge the hook.
- **Messages:**
  - Every message starts with `limen: `, and a warning starts with `limen: warning: `.
  - A message that needs root says "as root", never sudo.
  - Paths in messages carry the `--root` prefix (`root_display`), as the existing messages do.
- **Fuzz rule:** new pure code gets a fuzz test, one per file and at its end, named `fuzz: …`. It uses `fuzz_support.corpus(arena, @src())` and `fuzz_support.lines` or `testing.Smith`.
- **Comments:** only for a non-obvious why, never history.
- **Docs:** few semicolons, so use a comma or a full stop.
- **Commits:** Conventional Commits, with `git -c commit.gpgsign=false commit` because the signing card is out. `just lint` must pass. Never `--no-verify`.
- **Release notes:** a user-facing change gets `changie new --kind <Added|Fixed> --body "..."`, committed with the change.
- **Tests:** `zig build test --summary all` is the suite. Golden cases are `testdata/sync/*.case`, and their format is in the comment at the top of `src/sync_cases_test.zig`. No VM work is needed.

## Review Focus

1. **A configured `efi_dir` that does not exist.** A typo must not pass silently. sync warns and still updates limine.conf. Without the key, a missing `/usr/share/limine` stays silent, as today. Task 1 adds `efi-dir-missing.case`.
2. **A `/dev/log` with no daemon behind it.** The socket file is stale, or socklog is not running. The line goes to the file, with a warning naming the reason. Task 2 adds the "refused" send test and the fallback golden case.
3. **A `/dev/log` that is a stream socket**, as some syslog-ng setups have. limen retries as a stream and the line arrives. Task 2 adds the stream test.
4. **A syslog receiver that has stalled.** A hook or plugin call must never hang on it. limen sends without blocking and falls back to the file. Task 2 adds the full-queue test.
5. **An outcome text with a newline** must stay one syslog line. Task 2 adds the `formatMessage` test and the fuzz rule.

---

### Task 1: The `efi_dir` key

**Files:**
- Modify: `src/config.zig` (the key, its parse test, its fuzz lines)
- Modify: `src/state.zig:22,171-198,215` (drop `package_efi_dir`, read from the configured directory)
- Modify: `src/plan.zig:11` (`EfiBinary.source`), `plan.SyncInput` (`efi_dir_missing`)
- Modify: `src/report.zig:294,549` (the update messages), and the place that prints the skipped-kernel warnings (the missing-dir warning goes next to them)
- Modify: `src/verify.zig:28` and `src/verify_command.zig:128,152` (verify reads and names the configured directory)
- Modify: `src/sync_cases_test.zig:420` (the second-run check matches the new update message)
- Create: `testdata/sync/efi-dir.case` and `testdata/sync/efi-dir-missing.case`. Modify `testdata/sync/efi-update.case` (its stdout line).
- Modify: `dist/limen.conf`, `README.md:12`
- Modify: `docs/SPEC.md`:
  - §6.4 (line 493);
  - §8.10 (lines 1003-1006);
  - §11's sample (line 1551);
  - §15: delete the line "A config key for the source of the EFI binary…".

**Interfaces:**
- Produces:
  - `config.Config.efi_dir: ?[]const u8 = null`. It is null when the key is absent.
  - `config.default_efi_dir = "/usr/share/limine"`.
  - `plan.EfiBinary` gains `source: []const u8`, the display path of the file it is copied from, for example `/usr/share/limine/BOOTX64.EFI`.
  - `plan.SyncInput` gains `efi_dir_missing: ?[]const u8 = null`, the display path of a configured `efi_dir` that does not exist.
  - `state.readEfiBinaries` takes the config's `efi_dir` (`?[]const u8`) after `conf`. It returns `state.EfiRead = struct { binaries: []const plan.EfiBinary, missing_dir: ?[]const u8 }`.

- [ ] **Step 1: Write the failing tests**

In `src/config.zig`:
- Extend the existing parse tests so that `efi_dir = /opt/limine/bin/` parses to `"/opt/limine/bin"`, with the trailing `/` trimmed as for `esp`.
- An absent key gives `null`.
- Add `.{ .text = "efi_dir = opt", .line = 1, .message = "invalid value 'opt' for 'efi_dir', expected an absolute path" }` to the invalid list.
- Add `"efi_dir = /opt/limine/bin"` and `"efi_dir = opt"` to the fuzz lines.

Golden cases, each starting from `efi-update.case`'s tree and limine.conf:
- `efi-dir.case`:
  - config `efi_dir = /opt/limine/bin`;
  - tree adds `opt/limine/bin/BOOTX64.EFI <<< custom`, keeping `usr/share/limine/BOOTX64.EFI <<< new`;
  - `--- expected boot/EFI/limine/BOOTX64.EFI` is `custom`;
  - stdout's first line is `limen: updated /boot/EFI/limine/BOOTX64.EFI from /opt/limine/bin/BOOTX64.EFI`.
- `efi-dir-missing.case`:
  - the same config, without `opt/`;
  - stderr is `limen: warning: efi_dir /opt/limine/bin does not exist, the EFI binary was not updated`;
  - `--- expected boot/EFI/limine/BOOTX64.EFI` stays `old`;
  - limine.conf is still updated.
- `efi-update.case`: its stdout's first line becomes `limen: updated /boot/EFI/limine/BOOTX64.EFI from /usr/share/limine/BOOTX64.EFI`.

In `src/verify.zig`, the existing "differs from" test expects the same text. Its `test_paths` field is renamed from `package` to `efi_dir` and keeps `/usr/share/limine`. Add a verify_command or verify test showing a configured `efi_dir` named in `differs from /opt/limine/bin/BOOTX64.EFI`.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `zig build test --summary all`
Expected: FAIL. There is an unknown key `efi_dir`, and the golden cases show the old "from the limine package" text.

- [ ] **Step 3: Implement**

- `efi_dir` joins the `esp, snapshots_dir, snapper_subvolume` branch of `config.zig`: it must be absolute, and trailing `/` are trimmed (`/` alone stays `/`).
- `readEfiBinaries` opens `efi_dir orelse default_efi_dir` relative to the root, as `esp` is.
- A missing directory gives no binaries in either case. Only a configured one also sets `missing_dir`.
- Any other open or read error stays the read failure it is today.
- The messages become:
  - `limen: updated {conf_dir}/{name} from {source}`;
  - `limen: would update {conf_dir}/{name} from {source}`.
- The missing-dir warning is printed wherever the skipped-kernel warnings are, after them, and also in a dry run.
- verify's `Paths` field `package` becomes `efi_dir`, filled from the same configured value.
- The second-run check in `sync_cases_test.zig` looks for `"limen: updated "` in place of `"from the limine package"`.

Docs:
- **SPEC §6.4:** `/usr/share/limine/<same name>` becomes "`<efi_dir>/<same name>` (`efi_dir`, default `/usr/share/limine`)". Add one sentence: a configured `efi_dir` that does not exist gets the warning above, and the rest of the sync goes on.
- **SPEC §8.10:** "its counterpart in `efi_dir`".
- **SPEC §11's sample:**
  - `# update_efi = yes                    # copy BOOT*.EFI from efi_dir next to limine.conf`;
  - the new line `# efi_dir = /usr/share/limine        # for example a custom Limine build's bin directory`.
- **`dist/limen.conf`:** the same two comments, in its style.
- **README.md:12:** "refreshes the Limine EFI binary next to it" gets ", from `/usr/share/limine` or the directory `efi_dir` names in `/etc/limen.conf`".

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test --summary all` and `just lint`.
Expected: every test passes, and every hook says Passed.

- [ ] **Step 5: Release note and commit**

```bash
changie new --kind Added --body "The efi_dir setting names the directory the Limine EFI binary is copied from, for example a custom Limine build."
git add -A src testdata dist docs/SPEC.md README.md .changes
git -c commit.gpgsign=false commit -m "feat: add efi_dir to choose where the Limine EFI binary comes from"
```

### Task 2: Logging through syslog

**Files:**
- Create: `src/syslog.zig` (I/O)
- Modify: `src/config.zig` (`log` key)
- Modify: `src/context.zig` (`syslog_socket`)
- Modify: `src/commands.zig:105,122-129` (`appendLog` takes the exit code and picks the target)
- Modify: `src/reason.zig` (words for the new errors)
- Modify: `src/main.zig` (test import)
- Modify: `src/sync_cases_test.zig` (the runner sets `syslog_socket`)
- Create: `testdata/sync/log-syslog-fallback.case`
- Modify: `dist/limen.conf`, `README.md:88,264`
- Modify: `docs/SPEC.md`:
  - §5.4 (a line after `src/log.zig`);
  - §9.2 (lines 1355 and 1363);
  - §9.3;
  - §11's sample;
  - §15: delete "Logging through syslog instead of a file."

**Interfaces:**
- Consumes: `log.formatLine` and `log.append` as they are.
- Produces:
  - `config.LogTarget = enum { file, syslog }` and `config.Config.log: LogTarget = .file`.
  - `syslog.socket_path = "/dev/log"`.
  - `syslog.Severity = enum(u3) { err = 3, info = 6 }`.
  - `syslog.formatMessage(w: *Io.Writer, pid: i32, severity: Severity, command: []const u8, outcome: []const u8) Io.Writer.Error!void`, which is pure.
  - `syslog.send(socket: []const u8, message: []const u8) !void`.
  - `context.Context.syslog_socket: []const u8 = syslog.socket_path`.

- [ ] **Step 1: Write the failing tests**

In `src/syslog.zig`:
- **`formatMessage`:**
  - `(42, .info, "sync", "limine.conf unchanged")` gives `<14>limen[42]: sync: limine.conf unchanged`.
  - `(42, .err, "capture", "error: a\nb")` gives `<11>limen[42]: capture: error: a b`.
  - The priority is facility user (1) × 8 plus the severity. There is no timestamp and no trailing newline.
- **"send delivers one datagram":**
  - bind a `SOCK_DGRAM` Unix socket at `<tmp realPath>/log`;
  - `send` the message, `recv` it, and expect exactly the message bytes.
  - `scan_command.zig:252` shows how to get the tmp dir's absolute path.
- **"send retries a stream socket":** bind and listen a `SOCK_STREAM` socket there, accept, read, and expect the message followed by one NUL byte.
- **"send to a socket nobody receives on":** bind a datagram socket, close it, and `send` fails with `error.ConnectionRefused`.
- **"send to a missing socket":** fails with `error.FileNotFound`.
- **"send does not wait for a full receiver":** bind a datagram socket that never receives. Send 1 KiB messages in a loop bounded at 100000, and expect `error.WouldBlock` before the bound.
- **`fuzz: a syslog message is one line with its priority`:** for any severity, command and outcome from the Smith, the output starts with `<`, holds no `\n`, and ends with the outcome with each `\n` replaced by a space.

Elsewhere:
- **In `src/config.zig`:** `log = syslog` parses to `.syslog`, the default is `.file`, and `.{ .text = "log = both", .line = 1, .message = "invalid value 'both' for 'log', expected file or syslog" }` is invalid. Add `"log = syslog"` and `"log = both"` to the fuzz lines.
- **In `src/reason.zig`:**
  - `error.ConnectionRefused` → `"connection refused"`;
  - `error.WouldBlock` → `"the receiver is not keeping up"`.
- **In `src/commands.zig`:** a test that runs `appendLog` with `config.log = .syslog` and `syslog_socket` naming a bound datagram socket in a tmp dir. The datagram arrives as `formatMessage` builds it, and `var/log/limen.log` is not created.
- **The golden case `log-syslog-fallback.case`:**
  - `efi-update.case`'s tree and limine.conf, with config `log = syslog`;
  - stderr is `limen: warning: could not send the log line to /nonexistent/limen-test/log: no such file or directory, wrote it to /var/log/limen.log`;
  - `--- log` holds the usual line.
  - The runner sets `syslog_socket = "/nonexistent/limen-test/log"` for every case, so no case can reach the host's `/dev/log`.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `zig build test --summary all`
Expected: FAIL. `syslog.zig` is not imported yet, and the `log` key is unknown.

- [ ] **Step 3: Implement**

- **`send`:**
  - It works through `std.os.linux`: `socket(AF.UNIX, SOCK.DGRAM | SOCK.CLOEXEC)`, `connect` to `socket`, then `sendto` or `send` with `MSG.DONTWAIT | MSG.NOSIGNAL`.
  - When `connect` gives `EPROTOTYPE`, it retries once with `SOCK.STREAM | SOCK.CLOEXEC` and sends the message plus one NUL byte, as glibc's `syslog` does.
  - errno maps to Zig errors: `ENOENT` → `FileNotFound`, `ECONNREFUSED` → `ConnectionRefused`, `EAGAIN` → `WouldBlock`, `EACCES` → `AccessDenied`, `ENAMETOOLONG` (a path that does not fit `sun_path`) → `NameTooLong`. Anything else becomes `Unexpected`.
  - The socket is always closed.
- **`formatMessage`:** the code says why there is no timestamp. The receiver stamps each line itself, and an RFC 3164 timestamp would have to be local time.
- **`appendLog(ctx, command, outcome, exit)`:**
  - The severity is `.info` when `exit == .ok`, `.err` otherwise. The pid comes from `std.os.linux.getpid()`.
  - With `.syslog`, it sends to `ctx.syslog_socket`. On success the file is not written.
  - On any error it warns `limen: warning: could not send the log line to {socket}: {reason}, wrote it to {root_display}/var/log/limen.log`, then appends to the file as today. The existing file-write warning still applies if that fails too.
  - Both callers (`commands.zig:91` and `refuseInBoot`) pass their exit.
  - The socket is the running system's `/dev/log`, also under `--root`, because the logger that matters runs on this system.

Docs:
- **SPEC §5.4:** `src/syslog.zig       log lines to /dev/log (I/O)`.
- **SPEC §9.3:** add a paragraph covering:
  - `log = syslog` sends the line to `/dev/log` instead, as `<PRI>limen[PID]: <command>: <outcome>`;
  - facility user, severity info for a run that exits 0 and err otherwise, no timestamp (with the reason);
  - the running system's socket, also under `--root`;
  - the file and a warning when nothing receives it, never a wait.
- **SPEC §9.2:** "is in `/var/log/limen.log`" becomes "is in limen's log ([section 9.3](#93-logging))", twice.
- **SPEC §11's sample:** `# log = file                          # file (/var/log/limen.log) | syslog (/dev/log)`.
- **`dist/limen.conf`:** the same, in its style.
- **README.md:88:** add "With `log = syslog` in `/etc/limen.conf` the line goes to the system logger through `/dev/log` instead, and to the file when nothing receives it there."
- **README.md:264:** "the reason is in `/var/log/limen.log`" becomes "the reason is in limen's log (`/var/log/limen.log`, or the system log with `log = syslog`)".

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test --summary all` and `just lint`.
Expected: every test passes, and every hook says Passed.

- [ ] **Step 5: Planted-bug check of the new fuzz test**

Plant this in `formatMessage`: drop the newline replacement. Run `FUZZ_OUT=<scratch dir> just fuzz run 200K`. The fuzz test must crash on it. Remove the plant, and record the crash line in the report.

- [ ] **Step 6: Release note and commit**

```bash
changie new --kind Added --body "With log = syslog, limen sends its log line to the system logger instead of /var/log/limen.log."
git add -A src testdata dist docs/SPEC.md README.md .changes
git -c commit.gpgsign=false commit -m "feat: log through syslog with log = syslog"
```

### Task 3: Name the sync that failed after a landed rename

When the rename has landed and only a sync after it fails, the file is in place. Today the messages say it was not written, or that nothing was changed.

**Files:**
- Modify: `src/esp.zig:107-112` (`writeAtomic`)
- Modify: `src/store.zig:55-64,108-130,232-243` (`copyVerified`, `copyVerifiedTo`, `publish`, `writeRecord`)
- Modify: `src/execute.zig` (`Failure.renamed`, the callers at lines 83, 93, 150, 173, 197, and `execute`'s reset)
- Modify: `src/report.zig:131-149` (`failWrite`)
- Modify: `src/restore_command.zig:179-185` (`failCopy`)
- Modify: `src/rollback_command.zig:144-145`
- Modify: `src/reason.zig` (`error.InputOutput`)

**Interfaces:**
- Produces:
  - `esp.writeAtomic(io, dir, name, bytes, renamed: *bool) !void`;
  - `store.publish(io, staged, dest, renamed: *bool) !void`;
  - `store.copyVerified(..., renamed: *bool)` and `store.copyVerifiedTo(..., renamed: *bool)`, with the parameter last;
  - `store.writeRecord(io, esp_dir, num, r, renamed: *bool) !void`.
  - Each sets `renamed.* = true` right after its rename returns, as `esp.writeAndRename` already does.
  - `execute.Failure.renamed: bool`: the file at `failure.path` was renamed into place, and only a sync after the rename failed. When it is set, that file also counts in `efi_written` or `restored`.

- [ ] **Step 1: Write the failing tests**

- **`src/reason.zig`:** `error.InputOutput` → `"input/output error"`.
- **`src/report.zig`,** next to the test at line 736, failures with `.renamed = true` and `.err = error.InputOutput`:
  - path `/boot/EFI/limine/BOOTX64.EFI`, not interim and not deleting: `limen: could not sync /boot/EFI/limine/BOOTX64.EFI after writing it: input/output error, /boot/EFI/limine/limine.conf is unchanged, run limen sync again`;
  - path `/boot/limen/records/4` with `.interim = true`: `limen: could not sync /boot/limen/records/4 after writing it: input/output error, /boot/EFI/limine/limine.conf was updated without the new entries, run limen sync again`.
- **`src/restore_command.zig`:**
  - `failCopy` with `restored = 1`, `renamed = true` and path `/boot/vmlinuz-6.18.67_1` prints `limen: could not sync /boot/vmlinuz-6.18.67_1 after restoring it: input/output error, /boot/EFI/limine/limine.conf is unchanged`. It never says "nothing was changed".
  - With `restored = 2` and the second copy's path, the message adds `, restored /boot/vmlinuz-6.18.67_1 already` before `, … is unchanged`. That names only the copies before the failed one.
- **`src/rollback_command.zig`:** wherever its tests check `swapped.fail`'s text, a renamed failure reads `could not sync {path} after restoring it: {reason}`, and the copies passed on include that file.

No test makes `fsync` fail after a real rename, because the batch adds no I/O seam. So `Failure.renamed` is set by reading the code, and the review checks each caller.

- [ ] **Step 2: Run the tests to verify they fail**

Run: `zig build test --summary all`
Expected: FAIL. `renamed` is not a field of `Failure`, and `InputOutput` prints as its error name.

- [ ] **Step 3: Implement**

- Thread `renamed` through the helpers above. Every caller passes a local flag. When the call fails with the flag set, it sets `failure.renamed` and counts the file, as listed.
- `execute()`, `restoreFiles` and `publishRestores` reset `failure.renamed = false` with the other fields.
- **`failWrite`:** outside the `deleting` and `conf_replaced` branches, "could not write {path}" becomes "could not sync {path} after writing it" when `renamed` is set. The rest of each message stays.
- **`failCopy`:**
  - With `renamed`, the message is "could not sync {path} after restoring it: …".
  - The "restored … already" part lists `copies[0..restored - 1]`.
  - The "nothing was changed" branch applies only to `restored == 0`.
- **rollback:** the same verb choice in its `swapped.fail` call.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test --summary all` and `just lint`.
Expected: every test passes, and every hook says Passed.

- [ ] **Step 5: Release note and commit**

```bash
changie new --kind Fixed --body "When a sync fails right after a file was renamed into place, limen says it could not sync that file, instead of saying it was not written or that nothing was changed."
git add -A src .changes
git -c commit.gpgsign=false commit -m "fix: name the sync that failed after a file was renamed into place"
```

### Task 4: The skipped-kernel warning under `--root`, and two SPEC reasons

**Files:**
- Modify: `src/report.zig:399-402` (`printKernelWarnings`)
- Modify: `docs/SPEC.md`:
  - §6.3 step 4 (the records' reason);
  - §8.9, after the staging paragraph (the `--force` window).

**Interfaces:** none new.

- [ ] **Step 1: Write the failing test**

In `src/report.zig`, add "the skipped warning names the modules directory under --root". Use a target whose `root_display` is `/mnt` and whose `esp_display` is `/mnt/boot`, with one skipped kernel `6.1.0`:
- the warning is `limen: warning: skipped /mnt/boot/vmlinuz-6.1.0: no modules for 6.1.0 in /mnt/usr/lib/modules`;
- with `root_display` `""`, it stays `limen: warning: skipped /boot/vmlinuz-6.1.0: no modules for 6.1.0`.

- [ ] **Step 2: Run the test to verify it fails**

Run: `zig build test --summary all`
Expected: FAIL. The text lacks ` in /mnt/usr/lib/modules`.

- [ ] **Step 3: Implement**

When `target.root_display` is not empty, append ` in {root_display}/{layout.modules_dir}`.

SPEC §6.3 step 4: after "The file goes first here, for the EFI binary and for the records", add the records' reason: an empty `records/N` fails every later run ([section 8.4](#84-capture-and-eliminate)).

SPEC §8.9, after the paragraph that ends with the staging in the store, add:
> With `--force` over an existing file, FAT reuses that file's directory entry for the rename. So between the store directory sync and the file sync, a power cut leaves the entry naming the clusters the old file freed, and fsck.fat empties it. The window lasts milliseconds, and no order closes it ([section 6.3](#63-writing)). Deleting the old file first would trade it for a window in which limine.conf names a missing file.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test --summary all` and `just lint`.
Expected: every test passes, and every hook says Passed.

- [ ] **Step 5: Release note and commit**

```bash
changie new --kind Fixed --body "Under --root, the warning about a kernel without modules names the modules directory of the mounted system."
git add -A src docs/SPEC.md .changes
git -c commit.gpgsign=false commit -m "fix: name the modules directory in the skipped-kernel warning under --root"
```
