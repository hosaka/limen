const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const state = @import("state.zig");
const plan = @import("plan.zig");
const efi_binary = @import("efi_binary.zig");
const enroll = @import("enroll.zig");
const esp = @import("esp.zig");
const sign = @import("sign.zig");
const store = @import("store.zig");
const record = @import("record.zig");
const restore = @import("restore.zig");
const rollback_marker = @import("rollback_marker.zig");
const test_support = @import("test_support.zig");

pub const Failure = struct {
    path: []const u8,
    err: anyerror,
    conf_replaced: bool,
    efi_written: usize,
    /// The failure came after limine.conf, while deleting what it no longer names.
    deleting: bool,
    /// The failure came after the deletions, while syncing the directories that held them.
    syncing: bool,
    /// limine.conf holds the plan's interim text: without the dropped entries and without the new ones.
    interim: bool,
    /// Copies that landed in the ESP root before a restore failed.
    restored: usize,
    /// Replaced files kept in the store before a keep or a restore failed, moved there or held there already.
    kept: usize,
    /// The failure came while moving a replaced file into the store.
    keeping: bool,
    /// The file at `path` was renamed into place and only a sync after the rename failed. It then also counts in
    /// `efi_written`, `restored`, `kept` or `binaries_published`.
    renamed: bool,
    /// How many writes of `Plan.binaries.interim`, then `.final`, were renamed into place.
    binaries_published: usize = 0,
    /// A binary enrolled for a limine.conf text that the run did not write yet is in place, so Limine stops at the
    /// next boot until a run enrolls it again.
    binaries_ahead: bool = false,
    /// Why a binary could not be prepared, null when staging it failed.
    signing: ?Signing = null,

    pub const Signing = union(enum) {
        /// The signer's own words.
        failed: []const u8,
        /// The signer's copy is unsigned, or differs from the prepared binary in more than its signature.
        not_signed,
        /// sbctl would sign with the running system's keys, not those of the system under `--root`.
        root,
    };

    /// How many restored copies came before the one that failed. A renamed failure of a restore counts its own copy
    /// in `restored`, so it implies `restored >= 1`.
    pub fn restoredBefore(self: Failure) usize {
        return if (self.renamed and !self.keeping) self.restored - 1 else self.restored;
    }
};

/// The binaries of both phases of a plan, staged beside the files they replace, signed where the plan says so, and
/// with them the limine.conf texts of the phases.
pub const Prepared = struct {
    interim: []store.Staged = &.{},
    final: []store.Staged = &.{},
    interim_conf: ?store.Staged = null,
    final_conf: ?store.Staged = null,

    /// Deletes the temporary files that were not published, and closes them all.
    pub fn discard(self: *Prepared, io: Io) void {
        for (self.interim) |*staged| staged.discard(io);
        for (self.final) |*staged| staged.discard(io);
        if (self.interim_conf) |*staged| staged.discard(io);
        if (self.final_conf) |*staged| staged.discard(io);
        self.* = .{};
    }
};

/// Stages every binary the plan writes, signed through `signer` where its copy on the ESP is signed, so that a run
/// that cannot sign fails before its first change. With them it stages each limine.conf text the plan writes and
/// copies limine.conf to limine.conf.old, so that only renames and syncs sit between a binary's rename and
/// limine.conf's. A failure leaves no temporary file, and sets `failure.path`, `failure.err` and `failure.signing`.
pub fn prepareBinaries(io: Io, arena: Allocator, target: state.Target, conf: state.Conf, p: plan.Plan, signer: sign.Signer, path_env: ?[]const u8, failure: *Failure) error{Failed}!Prepared {
    failure.signing = null;
    const phases = [_][]const enroll.Write{ p.binaries.interim, p.binaries.final };
    if (target.root_display.len != 0) for (phases) |writes| for (writes) |write| {
        if (!write.sign) continue;
        failure.signing = .root;
        return failAt(failure, arena, target, write.path, error.SigningRefused);
    };
    const signing: SignWith = .{ .signer = signer, .path_env = path_env };
    var prepared: Prepared = .{};
    errdefer prepared.discard(io);
    prepared.interim = try stagePhase(io, arena, target, p.binaries.interim, signing, failure);
    prepared.final = try stagePhase(io, arena, target, p.binaries.final, signing, failure);
    if (prepared.interim.len + prepared.final.len == 0) return prepared;
    const texts = confTexts(p);
    if (texts.interim) |text| prepared.interim_conf = try stageConf(io, arena, conf, text, failure);
    if (texts.final) |text| prepared.final_conf = try stageConf(io, arena, conf, text, failure);
    // The backup comes last, so that a failure before it leaves limine.conf.old as it was.
    if (texts.interim != null or texts.final != null) try backupConf(io, arena, conf, p.current_conf, failure);
    return prepared;
}

/// The texts a plan writes to limine.conf, null for a phase that leaves it as it is.
const ConfTexts = struct { interim: ?[]const u8, final: ?[]const u8 };

fn confTexts(p: plan.Plan) ConfTexts {
    const interim = p.interim_conf orelse return .{ .interim = null, .final = p.new_conf };
    const final = p.new_conf orelse p.current_conf;
    return .{
        .interim = if (std.mem.eql(u8, interim, p.current_conf)) null else interim,
        .final = if (std.mem.eql(u8, final, interim)) null else final,
    };
}

const SignWith = struct { signer: sign.Signer, path_env: ?[]const u8 };

fn stagePhase(io: Io, arena: Allocator, target: state.Target, writes: []const enroll.Write, signing: SignWith, failure: *Failure) error{Failed}![]store.Staged {
    if (writes.len == 0) return &.{};
    const staged = arena.alloc(store.Staged, writes.len) catch |err| return failAt(failure, arena, target, writes[0].path, err);
    for (writes, 0..) |write, i| {
        staged[i] = stageBinary(io, arena, target, write, signing, failure) catch |err| {
            for (staged[0..i]) |*done| done.discard(io);
            return err;
        };
    }
    return staged;
}

fn stageBinary(io: Io, arena: Allocator, target: state.Target, write: enroll.Write, signing: SignWith, failure: *Failure) error{Failed}!store.Staged {
    const bytes = if (write.sign) try signBinary(io, arena, target, write, signing, failure) else write.bytes;
    return store.stageInPlace(io, target.esp, write.path, bytes) catch |err| failAt(failure, arena, target, write.path, err);
}

fn signBinary(io: Io, arena: Allocator, target: state.Target, write: enroll.Write, signing: SignWith, failure: *Failure) error{Failed}![]const u8 {
    const result = signing.signer.sign(.{
        .io = io,
        .arena = arena,
        .root = target.root,
        .root_path = target.root_display,
        .path_env = signing.path_env,
        .bytes = write.bytes,
    }) catch |err| return failAt(failure, arena, target, write.path, err);
    switch (result) {
        .failed => |text| {
            failure.signing = .{ .failed = text };
            return failAt(failure, arena, target, write.path, error.SigningFailed);
        },
        .ok => |copy| {
            // What the firmware is handed must be what was planned, with nothing but a signature added.
            if (!efi_binary.isSigned(copy) or !efi_binary.sameIgnoringSignature(copy, write.bytes)) {
                failure.signing = .not_signed;
                return failAt(failure, arena, target, write.path, error.NotSigned);
            }
            return copy;
        },
    }
}

/// Carries out the plan. `prepared` holds the plan's binaries, from `prepareBinaries`.
pub fn execute(io: Io, arena: Allocator, target: state.Target, conf: state.Conf, p: plan.Plan, prepared: *Prepared, failure: *Failure) error{Failed}!void {
    failure.conf_replaced = false;
    failure.efi_written = 0;
    failure.deleting = false;
    failure.syncing = false;
    failure.interim = false;
    failure.restored = 0;
    failure.kept = 0;
    failure.keeping = false;
    failure.renamed = false;
    failure.binaries_published = 0;
    failure.binaries_ahead = false;
    std.debug.assert(prepared.interim.len == p.binaries.interim.len and prepared.final.len == p.binaries.final.len);
    if (p.interim_conf != null) {
        try executeFreeingFirst(io, arena, target, conf, p, prepared, failure);
    } else {
        // limine.conf may only name files that exist (invariant 12.1.3): what it will name lands first, what it
        // no longer names goes last.
        // A replaced file must be gone before its restore is copied, which only the two-phase order does.
        std.debug.assert(p.store_replaces.len == 0);
        try writeStore(io, arena, target, p, failure);
        try writeEfi(io, arena, target, p, failure);
        try publishBinaries(io, arena, target, p.binaries.final, prepared.final, p.new_conf != null, failure);
        if (p.new_conf) |new_conf| try writeConf(io, arena, conf, p.current_conf, new_conf, true, &prepared.final_conf, failure);
        try deleteUnreferenced(io, arena, target, p, failure);
        try deleteOldKernelCopies(io, arena, target, p, failure);
    }
    // The marker records the rollback until the run that ends it has done everything else.
    if (p.delete_marker) {
        failure.deleting = true;
        try deleteMarker(io, arena, target, failure);
    }
}

// Copying the new store files before deleting the freed ones would let free space dip below the reserve by up to
// the freed bytes on the way (invariant 12.1.5), so the space is freed first: limine.conf stops naming the dropped
// entries without naming the new ones yet, the files it no longer names are deleted, and only then are the new
// files copied and named. limine.conf never names a missing file in between (invariant 12.1.3).
fn executeFreeingFirst(io: Io, arena: Allocator, target: state.Target, conf: state.Conf, p: plan.Plan, prepared: *Prepared, failure: *Failure) error{Failed}!void {
    try writeEfi(io, arena, target, p, failure);
    const texts = confTexts(p);
    try publishBinaries(io, arena, target, p.binaries.interim, prepared.interim, texts.interim != null, failure);
    if (texts.interim) |interim| {
        try writeConf(io, arena, conf, p.current_conf, interim, true, &prepared.interim_conf, failure);
        failure.interim = true;
    }
    try deleteUnreferenced(io, arena, target, p, failure);
    // A FAT file sync writes the allocation table but not the directory entry of a deleted file. Without this
    // sync a power cut could leave a deleted name pointing at clusters a copy now uses, and the next run would
    // free them twice.
    try syncDeletions(io, arena, target, p.esp_deletes.len > 0, failure);
    failure.deleting = false;

    try writeStore(io, arena, target, p, failure);
    try publishBinaries(io, arena, target, p.binaries.final, prepared.final, texts.final != null, failure);
    // limine.conf.old keeps the text from before the run, so only the first write copies it.
    if (texts.final) |final| try writeConf(io, arena, conf, p.current_conf, final, texts.interim == null, &prepared.final_conf, failure);
    try deleteOldKernelCopies(io, arena, target, p, failure);
}

fn writeStore(io: Io, arena: Allocator, target: state.Target, p: plan.Plan, failure: *Failure) error{Failed}!void {
    if (p.store_copies.len > 0) try copyIntoStore(io, arena, target, p.store_copies, failure);
    for (p.record_writes) |stored| {
        var renamed = false;
        store.writeRecord(io, target.esp, stored.num, stored.record, &renamed) catch |err| {
            failure.renamed = renamed;
            return failAt(failure, arena, target, try recordPath(arena, stored.num, failure), err);
        };
    }
}

// Binaries land before limine.conf so an interrupted run never leaves a new conf paired with old binaries.
fn writeEfi(io: Io, arena: Allocator, target: state.Target, p: plan.Plan, failure: *Failure) error{Failed}!void {
    for (p.efi_updates) |binary| {
        var renamed = false;
        writeBinary(io, target.esp, binary, &renamed) catch |err| {
            failure.renamed = renamed;
            if (renamed) failure.efi_written += 1;
            return failAt(failure, arena, target, binary.path, err);
        };
        failure.efi_written += 1;
    }
}

// A phase's binaries are enrolled for the text its limine.conf write puts in place, and land right before that write,
// which is staged already. So they disagree with limine.conf only for the renames and syncs in between, and a failure
// there leaves limine.conf as it was, for the next run to enroll them for. `conf_follows` says the phase writes
// limine.conf after them.
fn publishBinaries(io: Io, arena: Allocator, target: state.Target, writes: []const enroll.Write, staged: []store.Staged, conf_follows: bool, failure: *Failure) error{Failed}!void {
    for (writes, staged) |write, *file| {
        var renamed = false;
        store.publishInPlace(io, file, &renamed) catch |err| {
            failure.renamed = renamed;
            if (renamed) notePublished(failure, write, conf_follows);
            return failAt(failure, arena, target, write.path, err);
        };
        notePublished(failure, write, conf_follows);
    }
}

fn notePublished(failure: *Failure, write: enroll.Write, conf_follows: bool) void {
    failure.binaries_published += 1;
    if (write.enrolled and conf_follows) failure.binaries_ahead = true;
}

// The write goes through the binary's own directory, as only a sync of that directory makes the rename durable.
fn writeBinary(io: Io, esp_dir: Io.Dir, binary: plan.EfiBinary, renamed: *bool) !void {
    // A directory fsync needs a real handle, which on this platform means opening it with iterate.
    var dir = try esp_dir.openDir(io, std.fs.path.dirname(binary.path) orelse ".", .{ .iterate = true });
    defer dir.close(io);
    try esp.writeAtomic(io, dir, std.fs.path.basename(binary.path), binary.package_bytes, renamed);
}

/// Puts `new_text` in place of limine.conf, from `staged` when `prepareBinaries` staged it, which copied limine.conf to
/// limine.conf.old then too. Otherwise it copies `old_text` to limine.conf.old first where `backup` says so.
fn writeConf(io: Io, arena: Allocator, conf: state.Conf, old_text: []const u8, new_text: []const u8, backup: bool, staged: *?store.Staged, failure: *Failure) error{Failed}!void {
    if (staged.*) |*file| return publishConf(io, arena, conf, file, failure);
    if (backup) try backupConf(io, arena, conf, old_text, failure);
    var file = try stageConf(io, arena, conf, new_text, failure);
    defer file.discard(io);
    try publishConf(io, arena, conf, &file, failure);
}

fn backupConf(io: Io, arena: Allocator, conf: state.Conf, text: []const u8, failure: *Failure) error{Failed}!void {
    const backup_name = std.mem.concat(arena, u8, &.{ conf.name, ".old" }) catch |err|
        return fail(failure, arena, &.{conf.display}, err);
    var renamed = false;
    esp.writeAtomic(io, conf.dir, backup_name, text, &renamed) catch |err| {
        failure.renamed = renamed;
        return fail(failure, arena, &.{ conf.display, ".old" }, err);
    };
}

fn stageConf(io: Io, arena: Allocator, conf: state.Conf, text: []const u8, failure: *Failure) error{Failed}!store.Staged {
    return store.stageInPlace(io, conf.dir, conf.name, text) catch |err| fail(failure, arena, &.{conf.display}, err);
}

fn publishConf(io: Io, arena: Allocator, conf: state.Conf, staged: *store.Staged, failure: *Failure) error{Failed}!void {
    var renamed = false;
    const published = store.publishInPlace(io, staged, &renamed);
    if (renamed) {
        failure.conf_replaced = true;
        failure.interim = false;
        failure.binaries_ahead = false;
    }
    published catch |err| return fail(failure, arena, &.{conf.display}, err);
}

// A deletion lost in a crash is planned again by the next run, so the directories are not synced after it. For the
// kernel files that `rollback --finish` deletes, that run is another `rollback --finish`, as a sync only warns about
// them.
fn deleteUnreferenced(io: Io, arena: Allocator, target: state.Target, p: plan.Plan, failure: *Failure) error{Failed}!void {
    failure.deleting = true;
    for (p.esp_deletes) |name| try deleteFromEsp(io, arena, target, name, failure);
    for (p.record_deletes) |num| try deleteFromEsp(io, arena, target, try recordPath(arena, num, failure), failure);
    for (p.store_deletes) |name| try deleteFromEsp(io, arena, target, try storePath(arena, name, failure), failure);
    for (p.store_replaces) |name| try deleteFromEsp(io, arena, target, try storePath(arena, name, failure), failure);
    for (p.temporary_deletes) |path| try deleteFromEsp(io, arena, target, path, failure);
}

// Every phase's limine.conf names the current kernels block's copies, so they go only after the final one. A deletion
// lost in a crash would leave a copy that no kernels block names, which only a planned snapshots block collects, so
// the store directory is synced after them.
fn deleteOldKernelCopies(io: Io, arena: Allocator, target: state.Target, p: plan.Plan, failure: *Failure) error{Failed}!void {
    if (p.kernel_store_deletes.len == 0) return;
    failure.deleting = true;
    for (p.kernel_store_deletes) |name| try deleteFromEsp(io, arena, target, try storePath(arena, name, failure), failure);
    failure.syncing = true;
    // A directory fsync needs a real handle, which on this platform means opening it with iterate.
    var dir = target.esp.openDir(io, store.store_dir, .{ .iterate = true }) catch |err|
        return failAt(failure, arena, target, store.store_dir, err);
    defer dir.close(io);
    esp.syncDir(io, dir) catch |err| return failAt(failure, arena, target, store.store_dir, err);
    failure.syncing = false;
}

fn syncDeletions(io: Io, arena: Allocator, target: state.Target, deleted_in_esp_root: bool, failure: *Failure) error{Failed}!void {
    failure.syncing = true;
    if (deleted_in_esp_root) esp.syncDir(io, target.esp) catch |err| return fail(failure, arena, &.{target.esp_display}, err);
    for ([_][]const u8{ store.store_dir, store.records_dir }) |path| {
        // A directory fsync needs a real handle, which on this platform means opening it with iterate.
        var dir = target.esp.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return failAt(failure, arena, target, path, err),
        };
        defer dir.close(io);
        esp.syncDir(io, dir) catch |err| return failAt(failure, arena, target, path, err);
    }
    failure.syncing = false;
}

fn recordPath(arena: Allocator, num: u32, failure: *Failure) error{Failed}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{d}", .{ store.records_dir, num }) catch |err|
        fail(failure, arena, &.{store.records_dir}, err);
}

fn storePath(arena: Allocator, name: []const u8, failure: *Failure) error{Failed}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ store.store_dir, name }) catch |err|
        fail(failure, arena, &.{store.store_dir}, err);
}

fn copyIntoStore(io: Io, arena: Allocator, target: state.Target, copies: []const plan.StoreCopy, failure: *Failure) error{Failed}!void {
    store.ensureDir(io, target.esp, store.store_dir) catch |err| return failAt(failure, arena, target, store.store_dir, err);
    var store_dir = target.esp.openDir(io, store.store_dir, .{ .iterate = true }) catch |err|
        return failAt(failure, arena, target, store.store_dir, err);
    defer store_dir.close(io);
    for (copies) |copy| {
        var renamed = false;
        _ = store.copyVerified(io, target.esp, copy.source, store_dir, copy.digest, &renamed) catch |err| {
            failure.renamed = renamed;
            return failAt(failure, arena, target, try storePath(arena, copy.digest[0..store.name_len], failure), err);
        };
    }
}

fn deleteFromEsp(io: Io, arena: Allocator, target: state.Target, path: []const u8, failure: *Failure) error{Failed}!void {
    target.esp.deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return failAt(failure, arena, target, path, err),
    };
}

/// Copies each store file into the ESP root, keeping the file it replaces first where `keeps` names it.
pub fn restoreFiles(io: Io, arena: Allocator, target: state.Target, copies: []const restore.Copy, keeps: []const restore.Kept, failure: *Failure) error{Failed}!void {
    failure.restored = 0;
    failure.kept = 0;
    failure.keeping = false;
    failure.renamed = false;
    var store_dir = target.esp.openDir(io, store.store_dir, .{}) catch |err|
        return failAt(failure, arena, target, store.store_dir, err);
    defer store_dir.close(io);
    for (copies) |copy| {
        var staged = store.stage(io, store_dir, copy.digest[0..store.name_len], store_dir, copy.name, copy.digest) catch |err|
            return failAt(failure, arena, target, copy.name, restoreError(err));
        defer staged.discard(io);
        // The replaced file moves only once its successor is staged, which keeps its name empty for the shortest time.
        for (keeps) |kept| {
            if (std.mem.eql(u8, kept.name, copy.name)) try keep(io, arena, target, store_dir, kept, failure);
        }
        var renamed = false;
        store.publish(io, &staged, target.esp, &renamed) catch |err| {
            failure.renamed = renamed;
            if (renamed) failure.restored += 1;
            return failAt(failure, arena, target, copy.name, err);
        };
        failure.restored += 1;
    }
}

/// Writes the rollback marker, staged in `store_dir` so that the store listing finds an interrupted write's temporary
/// file. When it fails, `failure.renamed` tells whether the marker is in place.
pub fn writeMarker(io: Io, arena: Allocator, target: state.Target, store_dir: Io.Dir, entries: []const rollback_marker.Entry, failure: *Failure) error{Failed}!void {
    failure.renamed = false;
    const text = rollback_marker.format(arena, entries) catch |err| return failAt(failure, arena, target, rollback_marker.path, err);
    var dir = target.esp.openDir(io, std.fs.path.dirname(rollback_marker.path).?, .{}) catch |err|
        return failAt(failure, arena, target, rollback_marker.path, err);
    defer dir.close(io);
    var renamed = false;
    store.writeStaged(io, store_dir, dir, std.fs.path.basename(rollback_marker.path), text, &renamed) catch |err| {
        failure.renamed = renamed;
        return failAt(failure, arena, target, rollback_marker.path, err);
    };
}

/// Deletes the rollback marker and syncs its directory. An absent marker, or an absent `limen/`, changes nothing. When
/// it fails, `failure.syncing` tells whether only the sync after the deletion failed.
pub fn deleteMarker(io: Io, arena: Allocator, target: state.Target, failure: *Failure) error{Failed}!void {
    failure.syncing = false;
    const dir_path = std.fs.path.dirname(rollback_marker.path).?;
    // A directory fsync needs a real handle, which on this platform means opening it with iterate.
    var dir = target.esp.openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return failAt(failure, arena, target, dir_path, err),
    };
    defer dir.close(io);
    dir.deleteFile(io, std.fs.path.basename(rollback_marker.path)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return failAt(failure, arena, target, rollback_marker.path, err),
    };
    failure.syncing = true;
    esp.syncDir(io, dir) catch |err| return failAt(failure, arena, target, dir_path, err);
    failure.syncing = false;
}

/// Moves each kept file that the store lacks into the store. One the store holds already stays for the copy over
/// it to replace.
pub fn keepReplaced(io: Io, arena: Allocator, target: state.Target, store_dir: Io.Dir, keeps: []const restore.Kept, failure: *Failure) error{Failed}!void {
    failure.kept = 0;
    failure.keeping = false;
    failure.renamed = false;
    for (keeps) |kept| try keep(io, arena, target, store_dir, kept, failure);
}

fn keep(io: Io, arena: Allocator, target: state.Target, store_dir: Io.Dir, kept: restore.Kept, failure: *Failure) error{Failed}!void {
    if (!kept.in_store) {
        var renamed = false;
        store.moveIn(io, target.esp, kept.name, store_dir, kept.digest, &renamed) catch |err| {
            failure.keeping = true;
            failure.renamed = renamed;
            if (renamed) failure.kept += 1;
            return failAt(failure, arena, target, kept.name, err);
        };
    }
    failure.kept += 1;
}

fn restoreError(err: anyerror) anyerror {
    return if (err == error.SourceChanged) error.StoreFileDamaged else err;
}

/// Stages every copy in the store, so that `publishRestores` has only renames left to do.
pub fn stageRestores(io: Io, arena: Allocator, target: state.Target, store_dir: Io.Dir, copies: []const restore.Copy, failure: *Failure) error{Failed}![]store.Staged {
    var staged = arena.alloc(store.Staged, copies.len) catch |err| return fail(failure, arena, &.{store.store_dir}, err);
    for (copies, 0..) |copy, i| {
        staged[i] = store.stage(io, store_dir, copy.digest[0..store.name_len], store_dir, copy.name, copy.digest) catch |err| {
            for (staged[0..i]) |*done| done.discard(io);
            return failAt(failure, arena, target, copy.name, restoreError(err));
        };
    }
    return staged;
}

pub fn publishRestores(io: Io, arena: Allocator, target: state.Target, copies: []const restore.Copy, staged: []store.Staged, failure: *Failure) error{Failed}!void {
    failure.restored = 0;
    failure.keeping = false;
    failure.renamed = false;
    for (copies, staged) |copy, *file| {
        var renamed = false;
        store.publish(io, file, target.esp, &renamed) catch |err| {
            failure.renamed = renamed;
            if (renamed) failure.restored += 1;
            return failAt(failure, arena, target, copy.name, err);
        };
        failure.restored += 1;
    }
}

fn failAt(failure: *Failure, arena: Allocator, target: state.Target, esp_path: []const u8, err: anyerror) error{Failed} {
    failure.path = state.espDisplayPath(arena, target, esp_path) catch esp_path;
    failure.err = err;
    return error.Failed;
}

fn fail(failure: *Failure, arena: Allocator, path_parts: []const []const u8, err: anyerror) error{Failed} {
    failure.path = std.mem.concat(arena, u8, path_parts) catch path_parts[0];
    failure.err = err;
    return error.Failed;
}

const test_conf_display = "/boot/EFI/limine/limine.conf";
// The plans of these tests write no Limine binary.
var no_binaries: Prepared = .{};

fn testTarget(tmp: *testing.TmpDir) state.Target {
    return .{
        .root = tmp.dir,
        .root_display = "",
        .esp = tmp.dir,
        .esp_display = "/boot",
        .conf = .{ .dir = tmp.dir, .name = "limine.conf", .display = test_conf_display, .esp_path = "EFI/limine/limine.conf" },
    };
}

fn testPlan(efi: []const plan.EfiBinary, new_conf: ?[]const u8) plan.Plan {
    return .{ .efi_updates = efi, .current_conf = "old\n", .new_conf = new_conf, .kernels = &.{}, .skipped = &.{} };
}

test "EFI first, then the backup, then the new limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try test_support.writeFile(tmp.dir, "EFI/BOOT/BOOTX64.EFI", "efi-old");
    const target = testTarget(&tmp);
    const efi = [_]plan.EfiBinary{.{ .path = "EFI/BOOT/BOOTX64.EFI", .source = "/usr/share/limine/BOOTX64.EFI", .package_bytes = "efi-new", .differs = true }};
    var failure: Failure = undefined;
    try execute(io, arena_state.allocator(), target, target.conf.?, testPlan(&efi, "new\n"), &no_binaries, &failure);

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf.old", &buf));
    try testing.expectEqualStrings("efi-new", try tmp.dir.readFile(io, "EFI/BOOT/BOOTX64.EFI", &buf));
    try testing.expectEqual(3, try countEntries(tmp.dir, "."));
    try testing.expectEqual(1, try countEntries(tmp.dir, "EFI/BOOT"));
}

fn countEntries(dir: Io.Dir, path: []const u8) !usize {
    var sub = try dir.openDir(testing.io, path, .{ .iterate = true });
    defer sub.close(testing.io);
    var it = sub.iterate();
    var count: usize = 0;
    while (try it.next(testing.io)) |_| count += 1;
    return count;
}

test "nothing to do touches nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    const target = testTarget(&tmp);
    var failure: Failure = undefined;
    try execute(io, arena_state.allocator(), target, target.conf.?, testPlan(&.{}, null), &no_binaries, &failure);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "limine.conf.old", .{}));
}

test "a failed EFI update leaves limine.conf unchanged" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    const target = testTarget(&tmp);
    const efi = [_]plan.EfiBinary{.{ .path = "EFI/missing/BOOTX64.EFI", .source = "/usr/share/limine/BOOTX64.EFI", .package_bytes = "efi-new", .differs = true }};
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target, target.conf.?, testPlan(&efi, "new\n"), &no_binaries, &failure));
    try testing.expectEqualStrings("/boot/EFI/missing/BOOTX64.EFI", failure.path);
    try testing.expect(!failure.conf_replaced);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

test "a failed backup leaves limine.conf unchanged" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try tmp.dir.createDir(io, "limine.conf.old", .default_dir);
    const target = testTarget(&tmp);
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target, target.conf.?, testPlan(&.{}, "new\n"), &no_binaries, &failure));
    try testing.expectEqualStrings(test_conf_display ++ ".old", failure.path);
    try testing.expect(!failure.conf_replaced);
    try testing.expectEqual(0, failure.efi_written);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

test "a failed backup after an EFI update counts the written binary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "BOOTX64.EFI", .data = "efi-old" });
    try tmp.dir.createDir(io, "limine.conf.old", .default_dir);
    const target = testTarget(&tmp);
    const efi = [_]plan.EfiBinary{.{ .path = "BOOTX64.EFI", .source = "/usr/share/limine/BOOTX64.EFI", .package_bytes = "efi-new", .differs = true }};
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target, target.conf.?, testPlan(&efi, "new\n"), &no_binaries, &failure));
    try testing.expectEqualStrings(test_conf_display ++ ".old", failure.path);
    try testing.expect(!failure.conf_replaced);
    try testing.expectEqual(1, failure.efi_written);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("efi-new", try tmp.dir.readFile(io, "BOOTX64.EFI", &buf));
    try testing.expectEqualStrings("old\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

const record_3: plan.Plan = .{ .efi_updates = &.{}, .current_conf = "old\n", .new_conf = "new\n", .kernels = &.{}, .skipped = &.{}, .record_deletes = &.{3} };
const unreferenced_name: [32]u8 = @splat('a');
const leftover = "limen/store/0123456789abcdef";

fn populateLimen(dir: Io.Dir) !void {
    const io = testing.io;
    try dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try dir.createDirPath(io, store.records_dir);
    try dir.createDirPath(io, store.store_dir);
    try dir.writeFile(io, .{ .sub_path = store.records_dir ++ "/3", .data = "record" });
    try dir.writeFile(io, .{ .sub_path = store.store_dir ++ "/" ++ &unreferenced_name, .data = "a" });
    try dir.writeFile(io, .{ .sub_path = leftover, .data = "partial" });
    try dir.writeFile(io, .{ .sub_path = "vmlinuz-6.18.67_1", .data = "kernel" });
}

fn exists(dir: Io.Dir, path: []const u8) !bool {
    dir.access(testing.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn snapshotPlan(arena: Allocator, digest: record.Digest) !plan.Plan {
    var p = record_3;
    p.store_copies = try arena.dupe(plan.StoreCopy, &.{.{ .source = "vmlinuz-6.18.67_1", .digest = digest }});
    p.store_deletes = &.{&unreferenced_name};
    p.temporary_deletes = &.{leftover};
    return p;
}

test "store copies and records land before limine.conf, unreferenced files go after it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    const target = testTarget(&tmp);
    const digest = try store.hashFile(io, tmp.dir, "vmlinuz-6.18.67_1");
    var p = try snapshotPlan(arena, digest);
    const written = [_]store.Stored{.{ .num = 7, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digest, .initramfs = digest } }};
    p.record_writes = &written;
    var failure: Failure = undefined;
    try execute(io, arena, target, target.conf.?, p, &no_binaries, &failure);

    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "limine.conf", &buf));
    try testing.expectEqualStrings("kernel", try tmp.dir.readFile(io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ store.store_dir, digest[0..32] }), &buf));
    try testing.expect(std.mem.startsWith(u8, try tmp.dir.readFile(io, store.records_dir ++ "/7", &buf), "limen 1\nkernel 6.18.67_1\n"));
    try testing.expect(!try exists(tmp.dir, store.records_dir ++ "/3"));
    try testing.expect(!try exists(tmp.dir, store.store_dir ++ "/" ++ &unreferenced_name));
    try testing.expect(!try exists(tmp.dir, leftover));
}

test "a failed limine.conf write deletes nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    try tmp.dir.createDir(io, "limine.conf.old", .default_dir);
    const target = testTarget(&tmp);
    const digest = try store.hashFile(io, tmp.dir, "vmlinuz-6.18.67_1");
    var failure: Failure = undefined;
    const arena = arena_state.allocator();
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, try snapshotPlan(arena, digest), &no_binaries, &failure));
    try testing.expect(!failure.deleting);
    try testing.expect(try exists(tmp.dir, store.store_dir ++ "/" ++ digest[0..32]));
    try testing.expect(try exists(tmp.dir, store.records_dir ++ "/3"));
    try testing.expect(try exists(tmp.dir, store.store_dir ++ "/" ++ &unreferenced_name));
    try testing.expect(try exists(tmp.dir, leftover));
}

test "a failed deletion is reported after limine.conf was replaced" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    try tmp.dir.deleteFile(io, store.records_dir ++ "/3");
    try tmp.dir.createDirPath(io, store.records_dir ++ "/3/x");
    const target = testTarget(&tmp);
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena_state.allocator(), target, target.conf.?, record_3, &no_binaries, &failure));
    try testing.expect(failure.deleting);
    try testing.expect(failure.conf_replaced);
    try testing.expectEqualStrings("/boot/limen/records/3", failure.path);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("new\n", try tmp.dir.readFile(io, "limine.conf", &buf));
}

fn readOrMissing(arena: Allocator, dir: Io.Dir, path: []const u8) ![]const u8 {
    return dir.readFileAlloc(testing.io, path, arena, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => "(missing)",
        else => err,
    };
}

const zeros_name: [32]u8 = @splat('0');

fn twoPhasePlan(arena: Allocator, digest: record.Digest) !plan.Plan {
    var p = try snapshotPlan(arena, digest);
    p.interim_conf = "interim\n";
    p.record_writes = try arena.dupe(store.Stored, &.{.{ .num = 7, .record = .{ .kernel = "6.18.67_1", .vmlinuz = digest, .initramfs = digest } }});
    return p;
}

test "a capture that frees store files deletes them before it copies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    const target = testTarget(&tmp);
    // A digest the source does not have makes the copy fail, which shows what had happened before it.
    var p = try twoPhasePlan(arena, @splat('0'));
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, p, &no_binaries, &failure));
    try testing.expectEqualStrings("interim\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expectEqualStrings("old\n", try readOrMissing(arena, tmp.dir, "limine.conf.old"));
    try testing.expect(!try exists(tmp.dir, store.records_dir ++ "/3"));
    try testing.expect(!try exists(tmp.dir, store.store_dir ++ "/" ++ &unreferenced_name));
    try testing.expect(!try exists(tmp.dir, leftover));
    try testing.expect(!try exists(tmp.dir, store.records_dir ++ "/7"));
    try testing.expect(failure.interim);
    try testing.expect(failure.conf_replaced);
    try testing.expect(!failure.deleting);
    try testing.expectEqualStrings("/boot/limen/store/" ++ zeros_name, failure.path);

    // Run again with the source's digest: the second phase lands, and limine.conf.old still holds the first text.
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try tmp.dir.deleteFile(io, "limine.conf.old");
    p = try twoPhasePlan(arena, try store.hashFile(io, tmp.dir, "vmlinuz-6.18.67_1"));
    try execute(io, arena, target, target.conf.?, p, &no_binaries, &failure);
    try testing.expectEqualStrings("new\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expectEqualStrings("old\n", try readOrMissing(arena, tmp.dir, "limine.conf.old"));
    try testing.expect(try exists(tmp.dir, store.records_dir ++ "/7"));
    try testing.expect(!failure.interim);
}

test "kernel files the plan deletes go after limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const target = testTarget(&tmp);
    var failure: Failure = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "vmlinuz-x", .data = "kernel" });
    var p = testPlan(&.{}, "new\n");
    p.esp_deletes = &.{"vmlinuz-x"};

    try tmp.dir.createDir(io, "limine.conf.old", .default_dir);
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, p, &no_binaries, &failure));
    try testing.expect(try exists(tmp.dir, "vmlinuz-x"));

    try tmp.dir.deleteDir(io, "limine.conf.old");
    try execute(io, arena, target, target.conf.?, p, &no_binaries, &failure);
    try testing.expectEqualStrings("new\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expect(!try exists(tmp.dir, "vmlinuz-x"));

    // The interim limine.conf keeps the new kernels block, which names no deleted kernel, so the first phase deletes
    // the kernel files. A digest the source does not have makes the copy fail, which shows what happened before it.
    try populateLimen(tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "vmlinuz-x", .data = "kernel" });
    var two_phase = try twoPhasePlan(arena, @splat('0'));
    two_phase.esp_deletes = &.{"vmlinuz-x"};
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, two_phase, &no_binaries, &failure));
    try testing.expect(failure.interim);
    try testing.expectEqualStrings("interim\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expect(!try exists(tmp.dir, "vmlinuz-x"));
}

test "old kernel copies go after the final limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const target = testTarget(&tmp);
    var failure: Failure = undefined;
    const old_copy: [32]u8 = @splat('b');
    const old_copy_path = store.store_dir ++ "/" ++ old_copy;
    try populateLimen(tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = old_copy_path, .data = "old kernel" });

    var p = testPlan(&.{}, "new\n");
    p.kernel_store_deletes = &.{&old_copy};
    try tmp.dir.createDir(io, "limine.conf.old", .default_dir);
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, p, &no_binaries, &failure));
    try testing.expect(try exists(tmp.dir, old_copy_path));
    try tmp.dir.deleteDir(io, "limine.conf.old");
    try execute(io, arena, target, target.conf.?, p, &no_binaries, &failure);
    try testing.expectEqualStrings("new\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expect(!try exists(tmp.dir, old_copy_path));

    // The interim limine.conf names the old copies, so the first phase keeps them. A digest the source does not have
    // makes the copy fail, which shows what happened before it.
    try populateLimen(tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = old_copy_path, .data = "old kernel" });
    var two_phase = try twoPhasePlan(arena, @splat('0'));
    two_phase.kernel_store_deletes = &.{&old_copy};
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, two_phase, &no_binaries, &failure));
    try testing.expect(failure.interim);
    try testing.expect(try exists(tmp.dir, old_copy_path));

    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    two_phase = try twoPhasePlan(arena, try store.hashFile(io, tmp.dir, "vmlinuz-6.18.67_1"));
    two_phase.kernel_store_deletes = &.{&old_copy};
    try execute(io, arena, target, target.conf.?, two_phase, &no_binaries, &failure);
    try testing.expectEqualStrings("new\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expect(!try exists(tmp.dir, old_copy_path));
}

test "a failed deletion of an old kernel copy is reported after limine.conf was replaced" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const target = testTarget(&tmp);
    const old_copy: [32]u8 = @splat('b');
    try populateLimen(tmp.dir);
    try tmp.dir.createDirPath(io, store.store_dir ++ "/" ++ old_copy ++ "/x");
    var p = testPlan(&.{}, "new\n");
    p.kernel_store_deletes = &.{&old_copy};
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, p, &no_binaries, &failure));
    try testing.expect(failure.deleting);
    try testing.expect(!failure.syncing);
    try testing.expect(failure.conf_replaced);
    try testing.expectEqualStrings("/boot/limen/store/" ++ old_copy, failure.path);
}

test "an interim text equal to limine.conf leaves the backup to the final write" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    const target = testTarget(&tmp);
    var p = try twoPhasePlan(arena, try store.hashFile(io, tmp.dir, "vmlinuz-6.18.67_1"));
    p.interim_conf = "old\n";
    var failure: Failure = undefined;
    try execute(io, arena, target, target.conf.?, p, &no_binaries, &failure);
    try testing.expectEqualStrings("new\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expectEqualStrings("old\n", try readOrMissing(arena, tmp.dir, "limine.conf.old"));
    try testing.expect(!try exists(tmp.dir, store.store_dir ++ "/" ++ &unreferenced_name));
}

fn restorePlan(copies: []const plan.StoreCopy, replaces: []const []const u8) plan.Plan {
    var p = testPlan(&.{}, "new\n");
    p.interim_conf = "interim\n";
    p.store_replaces = replaces;
    p.store_copies = copies;
    return p;
}

test "a restore replaces a damaged store file in two phases" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "initramfs-6.18.67_1.img", .data = "initramfs\n" });
    const digest = try store.hashFile(io, tmp.dir, "initramfs-6.18.67_1.img");
    const name = digest[0..store.name_len];
    try tmp.dir.createDirPath(io, store.store_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = try storePath(arena, name, undefined), .data = "damaged\n" });
    const target = testTarget(&tmp);
    const copies = [_]plan.StoreCopy{.{ .source = "initramfs-6.18.67_1.img", .digest = digest }};
    const replaces = [_][]const u8{name};
    var failure: Failure = undefined;
    try execute(io, arena, target, target.conf.?, restorePlan(&copies, &replaces), &no_binaries, &failure);

    try testing.expectEqualStrings("initramfs\n", try readOrMissing(arena, tmp.dir, try storePath(arena, name, undefined)));
    try testing.expectEqualStrings("new\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expectEqualStrings("old\n", try readOrMissing(arena, tmp.dir, "limine.conf.old"));
    var store_dir = try tmp.dir.openDir(io, store.store_dir, .{ .iterate = true });
    defer store_dir.close(io);
    var it = store_dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| count += 1;
    try testing.expectEqual(1, count);
}

test "a failed restore leaves limine.conf without the repaired entries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "initramfs-6.18.67_1.img", .data = "initramfs\n" });
    const digest = try store.hashFile(io, tmp.dir, "initramfs-6.18.67_1.img");
    try tmp.dir.deleteFile(io, "initramfs-6.18.67_1.img");
    const name = digest[0..store.name_len];
    const path = try storePath(arena, name, undefined);
    try tmp.dir.createDirPath(io, store.store_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "damaged\n" });
    const target = testTarget(&tmp);
    const copies = [_]plan.StoreCopy{.{ .source = "initramfs-6.18.67_1.img", .digest = digest }};
    const replaces = [_][]const u8{name};
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, restorePlan(&copies, &replaces), &no_binaries, &failure));
    try testing.expectEqual(error.FileNotFound, failure.err);
    try testing.expect(failure.interim);
    try testing.expectEqualStrings("interim\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expect(!try exists(tmp.dir, path));
}

test "restoreFiles copies store files into the ESP root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const kernel = try test_support.writeStoreFile(tmp.dir, "kernel");
    const initrd = try test_support.writeStoreFile(tmp.dir, "initrd");
    const copies = [_]restore.Copy{
        .{ .name = "vmlinuz-6.18.60_1", .digest = kernel, .size = 6, .replaced = null },
        .{ .name = "initramfs-6.18.60_1.img", .digest = initrd, .size = 6, .replaced = null },
    };
    var failure: Failure = undefined;
    try restoreFiles(io, arena_state.allocator(), testTarget(&tmp), &copies, &.{}, &failure);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("kernel", try tmp.dir.readFile(io, "vmlinuz-6.18.60_1", &buf));
    try testing.expectEqualStrings("initrd", try tmp.dir.readFile(io, "initramfs-6.18.60_1.img", &buf));
}

test "restoreFiles names a damaged store file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const kernel = try test_support.writeStoreFile(tmp.dir, "kernel");
    const initrd = try test_support.writeStoreFile(tmp.dir, "initrd");
    var dir = try tmp.dir.openDir(io, store.store_dir, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = initrd[0..store.name_len], .data = "damaged" });
    const copies = [_]restore.Copy{
        .{ .name = "vmlinuz-6.18.60_1", .digest = kernel, .size = 6, .replaced = null },
        .{ .name = "initramfs-6.18.60_1.img", .digest = initrd, .size = 6, .replaced = null },
    };
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, restoreFiles(io, arena_state.allocator(), testTarget(&tmp), &copies, &.{}, &failure));
    try testing.expectEqual(error.StoreFileDamaged, failure.err);
    try testing.expect(std.mem.endsWith(u8, failure.path, "/initramfs-6.18.60_1.img"));
    try testing.expectEqual(1, failure.restored);
}

test "deleting the rollback marker accepts an absent one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var failure: Failure = undefined;
    try deleteMarker(io, arena_state.allocator(), testTarget(&tmp), &failure);
    try tmp.dir.createDirPath(io, "limen");
    try deleteMarker(io, arena_state.allocator(), testTarget(&tmp), &failure);
    try tmp.dir.writeFile(io, .{ .sub_path = rollback_marker.path, .data = "limen rollback 1\n" });
    try deleteMarker(io, arena_state.allocator(), testTarget(&tmp), &failure);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, rollback_marker.path, .{}));
}

test "a plan that deletes the rollback marker deletes it after limine.conf and the unreferenced files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = rollback_marker.path, .data = "limen rollback 1\n" });
    const target = testTarget(&tmp);
    var p = record_3;
    p.store_deletes = &.{&unreferenced_name};
    p.delete_marker = true;
    var failure: Failure = undefined;
    try execute(io, arena, target, target.conf.?, p, &no_binaries, &failure);
    try testing.expect(!try exists(tmp.dir, rollback_marker.path));
    try testing.expect(!try exists(tmp.dir, store.store_dir ++ "/" ++ &unreferenced_name));

    // A marker that cannot be deleted fails the run after everything else is done.
    try populateLimen(tmp.dir);
    try tmp.dir.createDirPath(io, rollback_marker.path ++ "/in-the-way");
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, p, &no_binaries, &failure));
    try testing.expect(failure.deleting);
    try testing.expect(failure.conf_replaced);
    try testing.expect(!failure.syncing);
    try testing.expectEqualStrings("/boot/limen/rollback", failure.path);
    try testing.expect(!try exists(tmp.dir, store.store_dir ++ "/" ++ &unreferenced_name));
}

test "restores are staged together and published together" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const kernel = try test_support.writeStoreFile(tmp.dir, "kernel");
    const initrd = try test_support.writeStoreFile(tmp.dir, "initrd");
    var store_dir = try tmp.dir.openDir(io, store.store_dir, .{ .iterate = true });
    defer store_dir.close(io);
    const copies = [_]restore.Copy{
        .{ .name = "vmlinuz-6.18.60_1", .digest = kernel, .size = 6, .replaced = null },
        .{ .name = "initramfs-6.18.60_1.img", .digest = initrd, .size = 6, .replaced = null },
    };
    const target = testTarget(&tmp);
    var failure: Failure = undefined;
    const staged = try stageRestores(io, arena, target, store_dir, &copies, &failure);
    defer for (staged) |*file| file.discard(io);
    try testing.expect(!try exists(tmp.dir, "vmlinuz-6.18.60_1"));
    try testing.expect(!try exists(tmp.dir, "initramfs-6.18.60_1.img"));
    try publishRestores(io, arena, target, &copies, staged, &failure);
    try testing.expectEqual(2, failure.restored);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("kernel", try tmp.dir.readFile(io, "vmlinuz-6.18.60_1", &buf));
    try testing.expectEqualStrings("initrd", try tmp.dir.readFile(io, "initramfs-6.18.60_1.img", &buf));
    const listing = try store.listStore(io, arena, tmp.dir);
    try testing.expectEqual(0, listing.temporary.len);
    try testing.expectEqual(2, listing.files.len);

    try store_dir.writeFile(io, .{ .sub_path = initrd[0..store.name_len], .data = "damaged" });
    try testing.expectError(error.Failed, stageRestores(io, arena, target, store_dir, &copies, &failure));
    try testing.expectEqual(error.StoreFileDamaged, failure.err);
    try testing.expect(std.mem.endsWith(u8, failure.path, "/initramfs-6.18.60_1.img"));
    try testing.expectEqual(0, (try store.listStore(io, arena, tmp.dir)).temporary.len);
}

test "restoredBefore leaves out the copy whose sync failed after its rename" {
    var failure: Failure = undefined;
    failure.restored = 3;
    failure.renamed = true;
    try testing.expectEqual(@as(usize, 2), failure.restoredBefore());
    failure.renamed = false;
    try testing.expectEqual(@as(usize, 3), failure.restoredBefore());
}

/// Answers each signing call with the next of `answers`, and counts the calls.
const TestSigner = struct {
    answers: []const Answer,
    calls: usize = 0,

    const Answer = enum { sign, fail, unsigned, tampered };

    fn signer(self: *TestSigner) sign.Signer {
        return .{ .context = self, .signFn = signFn };
    }

    fn signFn(self_opaque: ?*anyopaque, request: sign.Request) Allocator.Error!sign.Signed {
        const self: *TestSigner = @ptrCast(@alignCast(self_opaque.?));
        const answer = self.answers[self.calls];
        self.calls += 1;
        return switch (answer) {
            .sign => .{ .ok = try test_support.fakeSign(request.arena, request.bytes) },
            .fail => .{ .failed = "key not found" },
            .unsigned => .{ .ok = request.bytes },
            .tampered => .{ .ok = try test_support.fakeSign(request.arena, try std.mem.concat(request.arena, u8, &.{ request.bytes, "x" })) },
        };
    }
};

fn enrolledImage(arena: Allocator, conf_text: []const u8, signed: bool) ![]u8 {
    return test_support.peImageWith(arena, 0x8664, "v1", .{ .limine = true, .slot = .{ .enrolled = conf_text }, .signed = signed });
}

fn enrolledWrite(arena: Allocator, path: []const u8, conf_text: []const u8) !enroll.Write {
    return .{ .path = path, .bytes = try enrolledImage(arena, conf_text, false), .sign = true, .source = null, .enrolled = true };
}

fn binaryPlan(final: []const enroll.Write) plan.Plan {
    var p = testPlan(&.{}, "new\n");
    p.binaries = .{ .final = final };
    return p;
}

test "a signed binary is staged before the run and lands before limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try test_support.writeFile(tmp.dir, "EFI/limine/BOOTX64.EFI", try enrolledImage(arena, "old\n", true));
    const target = testTarget(&tmp);
    const writes = [_]enroll.Write{try enrolledWrite(arena, "EFI/limine/BOOTX64.EFI", "new\n")};
    const p = binaryPlan(&writes);

    var signer: TestSigner = .{ .answers = &.{.sign} };
    var failure: Failure = undefined;
    var prepared = try prepareBinaries(io, arena, target, target.conf.?, p, signer.signer(), null, &failure);
    defer prepared.discard(io);
    try testing.expectEqual(1, signer.calls);
    try testing.expectEqual(2, try countEntries(tmp.dir, "EFI/limine"));
    try testing.expectEqualStrings(try enrolledImage(arena, "old\n", true), try readOrMissing(arena, tmp.dir, "EFI/limine/BOOTX64.EFI"));

    try execute(io, arena, target, target.conf.?, p, &prepared, &failure);
    try testing.expectEqualStrings(try enrolledImage(arena, "new\n", true), try readOrMissing(arena, tmp.dir, "EFI/limine/BOOTX64.EFI"));
    try testing.expectEqualStrings("new\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expectEqual(1, failure.binaries_published);
    try testing.expectEqual(1, try countEntries(tmp.dir, "EFI/limine"));
}

test "a signing failure on the second binary leaves no temporary file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try test_support.writeFile(tmp.dir, "EFI/a/BOOTX64.EFI", try enrolledImage(arena, "old\n", true));
    try test_support.writeFile(tmp.dir, "EFI/b/BOOTX64.EFI", try enrolledImage(arena, "old\n", true));
    const writes = [_]enroll.Write{
        try enrolledWrite(arena, "EFI/a/BOOTX64.EFI", "new\n"),
        try enrolledWrite(arena, "EFI/b/BOOTX64.EFI", "new\n"),
    };
    var signer: TestSigner = .{ .answers = &.{ .sign, .fail } };
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, prepareBinaries(io, arena, testTarget(&tmp), testTarget(&tmp).conf.?, binaryPlan(&writes), signer.signer(), null, &failure));
    try testing.expectEqualStrings("/boot/EFI/b/BOOTX64.EFI", failure.path);
    try testing.expectEqualStrings("key not found", failure.signing.?.failed);
    try testing.expectEqual(1, try countEntries(tmp.dir, "EFI/a"));
    try testing.expectEqual(1, try countEntries(tmp.dir, "EFI/b"));
}

test "a signer's copy that is unsigned or changed beyond its signature is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try test_support.writeFile(tmp.dir, "EFI/limine/BOOTX64.EFI", try enrolledImage(arena, "old\n", true));
    const writes = [_]enroll.Write{try enrolledWrite(arena, "EFI/limine/BOOTX64.EFI", "new\n")};
    for ([_]TestSigner.Answer{ .unsigned, .tampered }) |answer| {
        var signer: TestSigner = .{ .answers = &.{answer} };
        var failure: Failure = undefined;
        try testing.expectError(error.Failed, prepareBinaries(io, arena, testTarget(&tmp), testTarget(&tmp).conf.?, binaryPlan(&writes), signer.signer(), null, &failure));
        try testing.expect(failure.signing.? == .not_signed);
        try testing.expectEqual(1, try countEntries(tmp.dir, "EFI/limine"));
    }
}

test "with --root a binary that needs signing fails before the signer runs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try test_support.writeFile(tmp.dir, "EFI/limine/BOOTX64.EFI", try enrolledImage(arena, "old\n", false));
    var target = testTarget(&tmp);
    target.root_display = "/mnt";
    target.esp_display = "/mnt/boot";
    var writes = [_]enroll.Write{try enrolledWrite(arena, "EFI/limine/BOOTX64.EFI", "new\n")};
    var signer: TestSigner = .{ .answers = &.{} };
    var failure: Failure = undefined;
    try testing.expectError(error.Failed, prepareBinaries(io, arena, target, target.conf.?, binaryPlan(&writes), signer.signer(), null, &failure));
    try testing.expect(failure.signing.? == .root);
    try testing.expectEqualStrings("/mnt/boot/EFI/limine/BOOTX64.EFI", failure.path);
    try testing.expectEqual(0, signer.calls);

    // An unsigned binary is only enrolled, which needs no keys.
    writes[0].sign = false;
    var prepared = try prepareBinaries(io, arena, target, target.conf.?, binaryPlan(&writes), signer.signer(), null, &failure);
    defer prepared.discard(io);
    try testing.expectEqual(1, prepared.final.len);
}

test "a plan that writes no binary prepares nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var target = testTarget(&tmp);
    target.root_display = "/mnt";
    var signer: TestSigner = .{ .answers = &.{} };
    var failure: Failure = undefined;
    const prepared = try prepareBinaries(testing.io, arena_state.allocator(), target, target.conf.?, testPlan(&.{}, "new\n"), signer.signer(), null, &failure);
    try testing.expectEqual(0, prepared.interim.len + prepared.final.len);
    try testing.expectEqual(0, signer.calls);
}

test "each phase's binaries land before its own limine.conf" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    try test_support.writeFile(tmp.dir, "EFI/limine/BOOTX64.EFI", try enrolledImage(arena, "old\n", true));
    const target = testTarget(&tmp);
    // A digest the source does not have makes the copy fail in the second phase, after the first one landed.
    var p = try twoPhasePlan(arena, @splat('0'));
    const interim_writes = [_]enroll.Write{try enrolledWrite(arena, "EFI/limine/BOOTX64.EFI", "interim\n")};
    const final_writes = [_]enroll.Write{try enrolledWrite(arena, "EFI/limine/BOOTX64.EFI", "new\n")};
    p.binaries = .{ .interim = &interim_writes, .final = &final_writes };
    var signer: TestSigner = .{ .answers = &.{ .sign, .sign } };
    var failure: Failure = undefined;
    var prepared = try prepareBinaries(io, arena, target, target.conf.?, p, signer.signer(), null, &failure);
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, p, &prepared, &failure));
    prepared.discard(io);
    try testing.expectEqualStrings("interim\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expectEqualStrings(try enrolledImage(arena, "interim\n", true), try readOrMissing(arena, tmp.dir, "EFI/limine/BOOTX64.EFI"));
    try testing.expectEqual(1, failure.binaries_published);
    try testing.expect(!failure.binaries_ahead);
    try testing.expectEqual(1, try countEntries(tmp.dir, "EFI/limine"));
}

test "a binary enrolled for a limine.conf that did not land is flagged" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try test_support.writeFile(tmp.dir, "EFI/limine/BOOTX64.EFI", try enrolledImage(arena, "old\n", true));
    const target = testTarget(&tmp);
    const writes = [_]enroll.Write{try enrolledWrite(arena, "EFI/limine/BOOTX64.EFI", "new\n")};
    const p = binaryPlan(&writes);
    var signer: TestSigner = .{ .answers = &.{.sign} };
    var failure: Failure = undefined;
    var prepared = try prepareBinaries(io, arena, target, target.conf.?, p, signer.signer(), null, &failure);
    defer prepared.discard(io);
    // Only the rename of limine.conf is left after the binary's, and a staged file gone from under it fails that rename.
    try tmp.dir.deleteFile(io, &std.fmt.hex(prepared.final_conf.?.file.file_basename_hex));
    try testing.expectError(error.Failed, execute(io, arena, target, target.conf.?, p, &prepared, &failure));
    try testing.expect(!failure.conf_replaced);
    try testing.expectEqual(1, failure.binaries_published);
    try testing.expect(failure.binaries_ahead);
    try testing.expectEqualStrings("old\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
}

test "limine.conf's texts and backup are written with the binaries, before any of them lands" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try populateLimen(tmp.dir);
    const binary = try enrolledImage(arena, "old\n", true);
    try test_support.writeFile(tmp.dir, "EFI/limine/BOOTX64.EFI", binary);
    const target = testTarget(&tmp);
    var p = try twoPhasePlan(arena, try store.hashFile(io, tmp.dir, "vmlinuz-6.18.67_1"));
    const interim_writes = [_]enroll.Write{try enrolledWrite(arena, "EFI/limine/BOOTX64.EFI", "interim\n")};
    const final_writes = [_]enroll.Write{try enrolledWrite(arena, "EFI/limine/BOOTX64.EFI", "new\n")};
    p.binaries = .{ .interim = &interim_writes, .final = &final_writes };
    const entries = try countEntries(tmp.dir, ".");

    var signer: TestSigner = .{ .answers = &.{ .sign, .sign, .sign, .sign } };
    var failure: Failure = undefined;
    var prepared = try prepareBinaries(io, arena, target, target.conf.?, p, signer.signer(), null, &failure);
    try testing.expectEqualStrings("old\n", try readOrMissing(arena, tmp.dir, "limine.conf.old"));
    // The two texts of limine.conf beside it, and its backup.
    try testing.expectEqual(entries + 3, try countEntries(tmp.dir, "."));
    try execute(io, arena, target, target.conf.?, p, &prepared, &failure);
    prepared.discard(io);
    try testing.expectEqualStrings("new\n", try readOrMissing(arena, tmp.dir, "limine.conf"));
    try testing.expectEqualStrings("old\n", try readOrMissing(arena, tmp.dir, "limine.conf.old"));
    try testing.expectEqualStrings(try enrolledImage(arena, "new\n", true), try readOrMissing(arena, tmp.dir, "EFI/limine/BOOTX64.EFI"));
    try testing.expectEqual(1, try countEntries(tmp.dir, "EFI/limine"));

    // A backup that cannot be written fails before the binary or anything else changes, and leaves no temporary file.
    try tmp.dir.deleteFile(io, "limine.conf.old");
    try tmp.dir.createDir(io, "limine.conf.old", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "limine.conf", .data = "old\n" });
    try test_support.writeFile(tmp.dir, "EFI/limine/BOOTX64.EFI", binary);
    const before = try countEntries(tmp.dir, ".");
    try testing.expectError(error.Failed, prepareBinaries(io, arena, target, target.conf.?, p, signer.signer(), null, &failure));
    try testing.expectEqualStrings(test_conf_display ++ ".old", failure.path);
    try testing.expect(failure.signing == null);
    try testing.expectEqual(before, try countEntries(tmp.dir, "."));
    try testing.expectEqual(1, try countEntries(tmp.dir, "EFI/limine"));
    try testing.expectEqualStrings(binary, try readOrMissing(arena, tmp.dir, "EFI/limine/BOOTX64.EFI"));
}
