const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const build_options = @import("build_options");
const record = @import("record.zig");
const esp = @import("esp.zig");

pub const limen_dir = "limen";
pub const store_dir = "limen/store";
pub const records_dir = "limen/records";

pub const name_len = 32;
const chunk_len = 64 * 1024;

pub const Blake2b512 = std.crypto.hash.blake2.Blake2b512;

fn hexDigest(hasher: *Blake2b512) record.Digest {
    var raw: [Blake2b512.digest_length]u8 = undefined;
    hasher.final(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

pub fn digestBytes(bytes: []const u8) record.Digest {
    var hasher: Blake2b512 = .init(.{});
    hasher.update(bytes);
    return hexDigest(&hasher);
}

fn hashStream(io: Io, file: Io.File) !record.Digest {
    var hasher: Blake2b512 = .init(.{});
    var chunk: [chunk_len]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&chunk}, offset);
        if (n == 0) break;
        hasher.update(chunk[0..n]);
        offset += n;
    }
    return hexDigest(&hasher);
}

pub fn hashFile(io: Io, dir: Dir, name: []const u8) !record.Digest {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    return hashStream(io, file);
}

// A capture leaves its store files in the page cache, where a bit flipped on the device stays hidden from a plain read.
pub fn hashFromDevice(io: Io, dir: Dir, name: []const u8) !record.Digest {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    try esp.dropCachedPages(file);
    return hashStream(io, file);
}

// The copy is read back and hashed after the sync, before its content-addressed name is published, so that a write
// that did not land as hashed is caught. The read may come from the page cache, so what the device holds is left to
// Limine's hash check at boot.
pub fn copyVerified(io: Io, src: Dir, src_name: []const u8, store: Dir, expected: record.Digest, renamed: *bool) !u64 {
    return copyVerifiedTo(io, src, src_name, store, store, expected[0..name_len], expected, renamed);
}

pub fn copyVerifiedTo(io: Io, src: Dir, src_name: []const u8, staging: Dir, dest: Dir, dest_name: []const u8, expected: record.Digest, renamed: *bool) !u64 {
    var staged = try stage(io, src, src_name, staging, dest_name, expected);
    defer staged.discard(io);
    try publish(io, &staged, dest, renamed);
    return staged.size;
}

pub const Staged = struct {
    file: Io.File.Atomic,
    size: u64,
    /// The directory of a file staged by `stageInPlace`, opened for the syncs after its rename.
    syncable: ?Dir = null,

    /// Deletes the temporary unless it was published.
    pub fn discard(self: *Staged, io: Io) void {
        if (self.syncable) |dir| dir.close(io);
        self.file.deinit(io);
    }
};

/// Call `discard` on the result, published or not, as only it closes the file, and keep `dest_name` alive until then.
/// The temporary file lives in `staging`, so an interrupted copy leaves it where the store listing treats it as a
/// leftover, not in the directory it is published to.
pub fn stage(io: Io, src: Dir, src_name: []const u8, staging: Dir, dest_name: []const u8, expected: record.Digest) !Staged {
    const source = try src.openFile(io, src_name, .{});
    defer source.close(io);
    var af = try staging.createFileAtomic(io, dest_name, .{ .replace = true });
    errdefer af.deinit(io);

    var hasher: Blake2b512 = .init(.{});
    var chunk: [chunk_len]u8 = undefined;
    var written: u64 = 0;
    while (true) {
        const n = source.readStreaming(io, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        hasher.update(chunk[0..n]);
        try af.file.writeStreamingAll(io, chunk[0..n]);
        written += n;
    }
    const copied = hexDigest(&hasher);
    if (!std.mem.eql(u8, &copied, &expected)) return error.SourceChanged;
    try af.file.sync(io);
    const temp_name = std.fmt.hex(af.file_basename_hex);
    const copy = try staging.openFile(io, &temp_name, .{});
    defer copy.close(io);
    const read_back = try hashStream(io, copy);
    if (!std.mem.eql(u8, &read_back, &expected)) return error.CopyCorrupt;
    return .{ .file = af, .size = written };
}

/// `renamed` is set once the file is published, so that a failure in a sync after it is not reported as a missing file.
pub fn publish(io: Io, staged: *Staged, dest: Dir, renamed: *bool) !void {
    const af = &staged.file;
    const staging = af.dir;
    const temp_name = std.fmt.hex(af.file_basename_hex);
    // fsync on a directory needs a real handle, not the O_PATH one a caller may pass. Opening them before the rename
    // keeps a failure here from leaving a published file behind.
    var dest_syncable = try dest.openDir(io, ".", .{ .iterate = true });
    defer dest_syncable.close(io);
    const staging_syncable: ?Dir = if (staging.handle == dest.handle) null else try staging.openDir(io, ".", .{ .iterate = true });
    defer if (staging_syncable) |dir| dir.close(io);
    // Atomic.replace only renames within one directory. A failed rename leaves file_exists set so deinit removes the
    // temporary file.
    try Dir.rename(staging, &temp_name, dest, af.dest_sub_path, io);
    af.file_exists = false;
    renamed.* = true;
    // On FAT a temporary entry that outlives a power cut next to the published one names the same clusters, and the
    // next run frees them when it deletes the temporary as a leftover. So the directory holding the temporary is
    // synced before the file sync below puts the clusters into the published entry.
    try esp.syncDir(io, staging_syncable orelse dest_syncable);
    // On FAT the rename leaves the moved file's start cluster and size in its inode until that inode is written, and
    // a directory sync does not write it. So the file, still open, is synced again.
    try af.file.sync(io);
    if (staging_syncable != null) try esp.syncDir(io, dest_syncable);
}

/// Writes `bytes` to `dest_name` in `dest` through a temporary file in `staging`, published as `publish` does, so that
/// an interrupted write leaves the temporary where the store listing treats it as a leftover.
pub fn writeStaged(io: Io, staging: Dir, dest: Dir, dest_name: []const u8, bytes: []const u8, renamed: *bool) !void {
    var staged = try stageBytes(io, staging, dest_name, bytes);
    defer staged.discard(io);
    try publish(io, &staged, dest, renamed);
}

/// Writes `bytes` to a synced temporary file in the directory of `dest_name`, below `dir`. Call `discard` on the
/// result, published or not, and keep `dest_name` alive until then.
pub fn stageBytes(io: Io, dir: Dir, dest_name: []const u8, bytes: []const u8) !Staged {
    var af = try dir.createFileAtomic(io, dest_name, .{ .replace = true });
    errdefer af.deinit(io);
    try af.file.writeStreamingAll(io, bytes);
    // The data must be on the device before the rename publishes it.
    try af.file.sync(io);
    return .{ .file = af, .size = bytes.len };
}

/// `stageBytes` for `publishInPlace`, which then has only the rename and the syncs left to do.
pub fn stageInPlace(io: Io, dir: Dir, dest_name: []const u8, bytes: []const u8) !Staged {
    var staged = try stageBytes(io, dir, dest_name, bytes);
    errdefer staged.discard(io);
    // A directory fsync needs a real handle, which on this platform means opening it with iterate.
    staged.syncable = try staged.file.dir.openDir(io, ".", .{ .iterate = true });
    return staged;
}

/// Renames a file staged by `stageInPlace` over its destination in the same directory, then syncs the file before the
/// directory, the order SPEC 6.3 gives the EFI binaries and limine.conf: a power cut can leave the temporary's entry
/// naming the new file's clusters, but never the destination on the clusters its old content freed. `renamed` is set
/// as for `publish`.
pub fn publishInPlace(io: Io, staged: *Staged, renamed: *bool) !void {
    const af = &staged.file;
    const temp_name = std.fmt.hex(af.file_basename_hex);
    try Dir.rename(af.dir, &temp_name, af.dir, af.dest_sub_path, io);
    af.file_exists = false;
    renamed.* = true;
    try af.file.sync(io);
    try esp.syncDir(io, staged.syncable.?);
}

/// Moves `src_name` from `src` into the store under its digest, which the caller knows, without copying it.
/// `renamed` is set as for `publish`.
pub fn moveIn(io: Io, src: Dir, src_name: []const u8, store: Dir, digest: record.Digest, renamed: *bool) !void {
    // As in publish, the directories are opened for fsync before the rename.
    var src_syncable = try src.openDir(io, ".", .{ .iterate = true });
    defer src_syncable.close(io);
    var store_syncable = try store.openDir(io, ".", .{ .iterate = true });
    defer store_syncable.close(io);
    const file = try src.openFile(io, src_name, .{});
    defer file.close(io);
    try Dir.rename(src, src_name, store, digest[0..name_len], io);
    renamed.* = true;
    // On FAT the source entry, if it outlived a power cut next to the store's, would name the same clusters, which
    // the copy that takes over the source's name then frees. So the source directory is synced before the file sync
    // puts the clusters into the store's entry, as in publish.
    try esp.syncDir(io, src_syncable);
    try file.sync(io);
    try esp.syncDir(io, store_syncable);
}

pub const StoreFile = struct { name: []const u8, size: u64 };

// A store file of the same size is taken to be the same file, so the common capture writes nothing (spec 8.4).
pub fn hasFile(files: []const StoreFile, name: []const u8, size: u64) bool {
    for (files) |f| {
        if (std.mem.eql(u8, f.name, name) and f.size == size) return true;
    }
    return false;
}
pub const Listing = struct { files: []const StoreFile, temporary: []const []const u8 };

pub fn isStoreName(name: []const u8) bool {
    if (name.len != name_len) return false;
    for (name) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
    return true;
}

pub fn listStore(io: Io, arena: Allocator, esp_dir: Dir) !Listing {
    var files: std.ArrayList(StoreFile) = .empty;
    var temporary: std.ArrayList([]const u8) = .empty;
    var dir = esp_dir.openDir(io, store_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .files = &.{}, .temporary = &.{} },
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const name = try arena.dupe(u8, entry.name);
        if (isStoreName(name)) {
            const stat = try dir.statFile(io, name, .{});
            try files.append(arena, .{ .name = name, .size = stat.size });
        } else {
            try temporary.append(arena, name);
        }
    }
    return .{ .files = files.items, .temporary = temporary.items };
}

pub const Stored = struct { num: u32, record: record.Record };

pub fn findRecord(records: []const Stored, num: u32) ?record.Record {
    for (records) |stored| {
        if (stored.num == num) return stored.record;
    }
    return null;
}
pub const Records = struct { records: []const Stored, temporary: []const []const u8 };

/// The number that `name` spells in canonical decimal, without a sign, leading zeros or underscores.
pub fn canonicalNumber(name: []const u8) ?u32 {
    const num = std.fmt.parseInt(u32, name, 10) catch return null;
    var buf: [10]u8 = undefined;
    const canonical = std.fmt.bufPrint(&buf, "{d}", .{num}) catch return null;
    return if (std.mem.eql(u8, canonical, name)) num else null;
}

fn byNumber(_: void, a: Stored, b: Stored) bool {
    return a.num < b.num;
}

pub fn readRecords(io: Io, arena: Allocator, esp_dir: Dir, malformed: *u32) !Records {
    var records: std.ArrayList(Stored) = .empty;
    var temporary: std.ArrayList([]const u8) = .empty;
    var dir = esp_dir.openDir(io, records_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .records = &.{}, .temporary = &.{} },
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const num = canonicalNumber(entry.name) orelse {
            try temporary.append(arena, try arena.dupe(u8, entry.name));
            continue;
        };
        const text = try dir.readFileAlloc(io, entry.name, arena, .limited(max_record_len));
        const parsed = record.parse(text) catch |err| {
            malformed.* = num;
            return err;
        };
        try records.append(arena, .{ .num = num, .record = parsed });
    }
    std.mem.sort(Stored, records.items, {}, byNumber);
    return .{ .records = records.items, .temporary = temporary.items };
}

pub const max_record_len = 64 * 1024;

/// Creates `path` below `esp_dir` and makes the new directory entries durable. A directory that already exists
/// costs one open and no fsync.
pub fn ensureDir(io: Io, esp_dir: Dir, path: []const u8) !void {
    if (esp_dir.openDir(io, path, .{})) |existing| {
        existing.close(io);
        return;
    } else |err| if (err != error.FileNotFound) return err;
    try esp_dir.createDirPath(io, path);
    // Each parent holds the entry of the directory below it: the ESP root holds limen/, limen/ holds store/.
    var parent_len: usize = 0;
    while (true) {
        const parent = try esp_dir.openDir(io, if (parent_len == 0) "." else path[0..parent_len], .{ .iterate = true });
        defer parent.close(io);
        try esp.syncDir(io, parent);
        const next = std.mem.indexOfScalarPos(u8, path, parent_len + @intFromBool(parent_len != 0), '/') orelse return;
        parent_len = next;
    }
}

pub fn writeRecord(io: Io, esp_dir: Dir, num: u32, r: record.Record, renamed: *bool) !void {
    var text_buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&text_buf);
    try record.format(&w, r);
    var name_buf: [10]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "{d}", .{num});
    try ensureDir(io, esp_dir, records_dir);
    // fsync on a directory handle needs it opened as a real directory, not an O_PATH one.
    var dir = try esp_dir.openDir(io, records_dir, .{ .iterate = true });
    defer dir.close(io);
    try esp.writeAtomic(io, dir, name, w.buffered(), renamed);
}

const limen_expected_digest = "b7637f1b42d3e2c7930fa2b7d6ef54e516e127c6b54df1bbabc92b9e4428973f52afa1cb98902f8687d14542999f5cefa84016df2d762728d30c601a76f2ec59";

fn openHashDir() !Dir {
    return Dir.cwd().openDir(testing.io, build_options.testdata_dir ++ "/hash", .{});
}

test "digests match b2sum" {
    var dir = try openHashDir();
    defer dir.close(testing.io);
    const digest = try hashFile(testing.io, dir, "limen.txt");
    try testing.expectEqualStrings(limen_expected_digest, &digest);
}

test "hashing from the device gives the file's digest" {
    var dir = try openHashDir();
    defer dir.close(testing.io);
    const digest = try hashFromDevice(testing.io, dir, "limen.txt");
    try testing.expectEqualStrings(limen_expected_digest, &digest);
}

test "a verified copy lands under its prefix" {
    var src = try openHashDir();
    defer src.close(testing.io);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var expected: record.Digest = undefined;
    @memcpy(&expected, limen_expected_digest);
    var renamed = false;
    try testing.expectEqual(@as(u64, 6), try copyVerified(testing.io, src, "limen.txt", tmp.dir, expected, &renamed));
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("limen\n", try tmp.dir.readFile(testing.io, limen_expected_digest[0..32], &buf));
    try testing.expectEqual(@as(usize, 1), try countEntries(tmp.dir));
}

test "a verified copy works into a store opened without iterate" {
    var src = try openHashDir();
    defer src.close(testing.io);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try tmp.dir.openDir(testing.io, ".", .{});
    defer store.close(testing.io);
    var expected: record.Digest = undefined;
    @memcpy(&expected, limen_expected_digest);
    var renamed = false;
    try testing.expectEqual(@as(u64, 6), try copyVerified(testing.io, src, "limen.txt", store, expected, &renamed));
}

test "a source that changed leaves nothing behind" {
    var src = try openHashDir();
    defer src.close(testing.io);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const wrong: record.Digest = @splat('0');
    var renamed = false;
    try testing.expectError(error.SourceChanged, copyVerified(testing.io, src, "limen.txt", tmp.dir, wrong, &renamed));
    try testing.expect(!renamed);
    try testing.expectEqual(@as(usize, 0), try countEntries(tmp.dir));
}

test "a staged copy is published under its name in another directory" {
    var src = try openHashDir();
    defer src.close(testing.io);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, store_dir);
    var staging = try tmp.dir.openDir(testing.io, store_dir, .{ .iterate = true });
    defer staging.close(testing.io);
    var expected: record.Digest = undefined;
    @memcpy(&expected, limen_expected_digest);
    var renamed = false;
    try testing.expectEqual(@as(u64, 6), try copyVerifiedTo(testing.io, src, "limen.txt", staging, tmp.dir, "vmlinuz-6.18.60_1", expected, &renamed));
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("limen\n", try tmp.dir.readFile(testing.io, "vmlinuz-6.18.60_1", &buf));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const listing = try listStore(testing.io, arena_state.allocator(), tmp.dir);
    try testing.expectEqual(@as(usize, 0), listing.files.len);
    try testing.expectEqual(@as(usize, 0), listing.temporary.len);
}

test "a staged copy has its name only once published" {
    var src = try openHashDir();
    defer src.close(testing.io);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, store_dir);
    var staging = try tmp.dir.openDir(testing.io, store_dir, .{ .iterate = true });
    defer staging.close(testing.io);
    var expected: record.Digest = undefined;
    @memcpy(&expected, limen_expected_digest);
    var staged = try stage(testing.io, src, "limen.txt", staging, "vmlinuz-6.18.60_1", expected);
    defer staged.discard(testing.io);
    try testing.expectEqual(@as(u64, 6), staged.size);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "vmlinuz-6.18.60_1", .{}));
    try testing.expectEqual(@as(usize, 1), try countEntries(staging));
    var renamed = false;
    try publish(testing.io, &staged, tmp.dir, &renamed);
    try testing.expect(renamed);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("limen\n", try tmp.dir.readFile(testing.io, "vmlinuz-6.18.60_1", &buf));
    try testing.expectEqual(@as(usize, 0), try countEntries(staging));
}

test "a discarded staged copy leaves no file" {
    var src = try openHashDir();
    defer src.close(testing.io);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, store_dir);
    var staging = try tmp.dir.openDir(testing.io, store_dir, .{ .iterate = true });
    defer staging.close(testing.io);
    var expected: record.Digest = undefined;
    @memcpy(&expected, limen_expected_digest);
    var staged = try stage(testing.io, src, "limen.txt", staging, "vmlinuz-6.18.60_1", expected);
    staged.discard(testing.io);
    try testing.expectEqual(@as(usize, 0), try countEntries(staging));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "vmlinuz-6.18.60_1", .{}));
}

test "a staged copy that was never published is a temporary in the store listing" {
    var src = try openHashDir();
    defer src.close(testing.io);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, store_dir);
    var staging = try tmp.dir.openDir(testing.io, store_dir, .{ .iterate = true });
    defer staging.close(testing.io);
    var expected: record.Digest = undefined;
    @memcpy(&expected, limen_expected_digest);
    const staged = try stage(testing.io, src, "limen.txt", staging, "vmlinuz-6.18.60_1", expected);
    defer staged.file.file.close(testing.io);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const listing = try listStore(testing.io, arena_state.allocator(), tmp.dir);
    try testing.expectEqual(@as(usize, 0), listing.files.len);
    try testing.expectEqual(@as(usize, 1), listing.temporary.len);
}

test "a copy that does not match leaves the destination alone" {
    var src = try openHashDir();
    defer src.close(testing.io);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, store_dir);
    var staging = try tmp.dir.openDir(testing.io, store_dir, .{ .iterate = true });
    defer staging.close(testing.io);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "present", .data = "old" });
    const wrong: record.Digest = @splat('0');
    var renamed = false;
    try testing.expectError(error.SourceChanged, copyVerifiedTo(testing.io, src, "limen.txt", staging, tmp.dir, "present", wrong, &renamed));
    try testing.expectError(error.SourceChanged, copyVerifiedTo(testing.io, src, "limen.txt", staging, tmp.dir, "absent", wrong, &renamed));
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("old", try tmp.dir.readFile(testing.io, "present", &buf));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "absent", .{}));
    try testing.expectEqual(@as(usize, 0), try countEntries(staging));
}

fn countEntries(dir: Dir) !usize {
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(testing.io)) |_| count += 1;
    return count;
}

test "a file moved in leaves its directory for the store, opened without iterate" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, store_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "initramfs-6.18.60_1.img", .data = "limen\n" });
    var store = try tmp.dir.openDir(io, store_dir, .{});
    defer store.close(io);
    var digest: record.Digest = undefined;
    @memcpy(&digest, limen_expected_digest);
    var renamed = false;
    try moveIn(io, tmp.dir, "initramfs-6.18.60_1.img", store, digest, &renamed);
    try testing.expect(renamed);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "initramfs-6.18.60_1.img", .{}));
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("limen\n", try store.readFile(io, limen_expected_digest[0..name_len], &buf));
}

test "a staged write lands under its name and leaves no temporary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, store_dir);
    var store = try tmp.dir.openDir(io, store_dir, .{});
    defer store.close(io);
    var dest = try tmp.dir.openDir(io, limen_dir, .{});
    defer dest.close(io);
    var renamed = false;
    try writeStaged(io, store, dest, "rollback", "limen rollback 1\n", &renamed);
    try testing.expect(renamed);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("limen rollback 1\n", try dest.readFile(io, "rollback", &buf));
    try testing.expectEqual(0, (try listStore(io, arena_state.allocator(), tmp.dir)).temporary.len);

    try dest.createDirPath(io, "taken/in-the-way");
    renamed = false;
    try testing.expectError(error.IsDir, writeStaged(io, store, dest, "taken", "x", &renamed));
    try testing.expect(!renamed);
    try testing.expectEqual(0, (try listStore(io, arena_state.allocator(), tmp.dir)).temporary.len);
}

test "bytes staged beside a file replace it in place, and discarded leave it alone" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "EFI/limine");
    try tmp.dir.writeFile(io, .{ .sub_path = "EFI/limine/BOOTX64.EFI", .data = "old" });
    var sub = try tmp.dir.openDir(io, "EFI/limine", .{ .iterate = true });
    defer sub.close(io);

    var discarded = try stageInPlace(io, tmp.dir, "EFI/limine/BOOTX64.EFI", "unused");
    try testing.expectEqual(@as(usize, 2), try countEntries(sub));
    discarded.discard(io);
    try testing.expectEqual(@as(usize, 1), try countEntries(sub));

    var staged = try stageInPlace(io, tmp.dir, "EFI/limine/BOOTX64.EFI", "new");
    defer staged.discard(io);
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("old", try sub.readFile(io, "BOOTX64.EFI", &buf));
    var renamed = false;
    try publishInPlace(io, &staged, &renamed);
    try testing.expect(renamed);
    try testing.expectEqualStrings("new", try sub.readFile(io, "BOOTX64.EFI", &buf));
    try testing.expectEqual(@as(usize, 1), try countEntries(sub));
}

test "listing separates temporary files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, store_dir);
    var store = try tmp.dir.openDir(testing.io, store_dir, .{});
    defer store.close(testing.io);
    const hex32 = "0123456789abcdef0123456789abcdef";
    try store.writeFile(testing.io, .{ .sub_path = hex32, .data = "abc" });
    try store.writeFile(testing.io, .{ .sub_path = "tmpAbCd", .data = "" });
    try store.writeFile(testing.io, .{ .sub_path = "0123", .data = "" });
    const listing = try listStore(testing.io, arena_state.allocator(), tmp.dir);
    try testing.expectEqual(@as(usize, 1), listing.files.len);
    try testing.expectEqualStrings(hex32, listing.files[0].name);
    try testing.expectEqual(@as(u64, 3), listing.files[0].size);
    try testing.expectEqual(@as(usize, 2), listing.temporary.len);
}

test "listing an absent store is empty" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const listing = try listStore(testing.io, arena_state.allocator(), tmp.dir);
    try testing.expectEqual(@as(usize, 0), listing.files.len);
    try testing.expectEqual(@as(usize, 0), listing.temporary.len);
}

test "records round-trip on disk" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const r: record.Record = .{ .kernel = "6.18.67_1", .vmlinuz = @splat('a'), .initramfs = @splat('b') };
    var renamed = false;
    try writeRecord(testing.io, tmp.dir, 7, r, &renamed);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = records_dir ++ "/tmpXyz", .data = "" });
    var malformed: u32 = 0;
    const found = try readRecords(testing.io, arena_state.allocator(), tmp.dir, &malformed);
    try testing.expectEqual(@as(usize, 1), found.records.len);
    try testing.expectEqual(@as(u32, 7), found.records[0].num);
    try testing.expectEqualStrings("6.18.67_1", found.records[0].record.kernel);
    try testing.expectEqualSlices(u8, &r.initramfs, &found.records[0].record.initramfs);
    try testing.expectEqual(@as(usize, 1), found.temporary.len);
}

test "a malformed record reports its number" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, records_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = records_dir ++ "/4", .data = "junk\n" });
    var malformed: u32 = 0;
    try testing.expectError(error.Malformed, readRecords(testing.io, arena_state.allocator(), tmp.dir, &malformed));
    try testing.expectEqual(@as(u32, 4), malformed);
}

test "ensureDir creates missing parents and accepts an existing directory" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try ensureDir(testing.io, tmp.dir, store_dir);
    try ensureDir(testing.io, tmp.dir, store_dir);
    try ensureDir(testing.io, tmp.dir, records_dir);
    var store = try tmp.dir.openDir(testing.io, store_dir, .{});
    store.close(testing.io);
    var records = try tmp.dir.openDir(testing.io, records_dir, .{});
    records.close(testing.io);
}
