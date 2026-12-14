const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const layout = @import("layout.zig");
const test_support = @import("test_support.zig");

pub const conf_search = [_][]const u8{ "EFI/limine/limine.conf", "EFI/BOOT/limine.conf", "limine/limine.conf", "limine.conf" };

fn exists(io: Io, dir: Dir, path: []const u8) !bool {
    dir.access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// Where Limine looks for its configuration after the directory of its own binary.
pub const limine_conf_search = [_][]const u8{ "boot/limine/limine.conf", "boot/limine.conf", "limine/limine.conf", "limine.conf" };

fn candidateExists(io: Io, esp: Dir, path: []const u8, failed: *[]const u8) !bool {
    return exists(io, esp, path) catch |err| {
        failed.* = path;
        return err;
    };
}

pub fn findLimineConf(io: Io, esp: Dir, override: ?[]const u8, failed: *[]const u8) !?[]const u8 {
    if (override) |path| return if (try candidateExists(io, esp, path, failed)) path else null;
    for (conf_search) |path| {
        if (try candidateExists(io, esp, path, failed)) return path;
    }
    return null;
}

/// The ESP path of the limine.conf that the Limine binary at `binary_path` reads, or null when there is none.
pub fn limineReads(io: Io, arena: Allocator, esp: Dir, binary_path: []const u8) !?[]const u8 {
    const beside = try std.fs.path.join(arena, &.{ std.fs.path.dirname(binary_path) orelse "", "limine.conf" });
    if (try exists(io, esp, beside)) return beside;
    for (limine_conf_search) |path| {
        if (try exists(io, esp, path)) return path;
    }
    return null;
}

/// FAT matches names without regard to case, and a path with empty or `.` segments names the same file. `..` is left
/// alone, as it cannot be resolved without the file system.
pub fn sameEspPath(a: []const u8, b: []const u8) bool {
    var left = pathSegments(a);
    var right = pathSegments(b);
    while (true) {
        const x = left.next();
        const y = right.next();
        if (x == null or y == null) return x == null and y == null;
        if (!std.ascii.eqlIgnoreCase(x.?, y.?)) return false;
    }
}

fn pathSegments(path: []const u8) SegmentIterator {
    return .{ .inner = std.mem.splitScalar(u8, path, '/') };
}

const SegmentIterator = struct {
    inner: std.mem.SplitIterator(u8, .scalar),

    fn next(self: *SegmentIterator) ?[]const u8 {
        while (self.inner.next()) |segment| {
            if (segment.len != 0 and !std.mem.eql(u8, segment, ".")) return segment;
        }
        return null;
    }
};

pub fn listFiles(io: Io, arena: Allocator, dir: Dir) ![]layout.EspFile {
    var files: std.ArrayList(layout.EspFile) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = try dir.statFile(io, entry.name, .{});
        try files.append(arena, .{ .name = try arena.dupe(u8, entry.name), .size = stat.size });
    }
    return files.items;
}

pub const Space = struct { free: u64, total: u64 };

// std exposes no statfs layout, so the x86_64 one is declared here.
const Statfs = extern struct {
    f_type: i64,
    f_bsize: i64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_namelen: i64,
    f_frsize: i64,
    f_flags: i64,
    f_spare: [4]i64,
};

pub fn space(dir: Dir) !Space {
    comptime if (builtin.os.tag != .linux or @sizeOf(usize) != 8)
        @compileError("the Statfs layout above is only valid for 64-bit Linux");
    var buf: Statfs = undefined;
    const rc = std.os.linux.syscall2(.fstatfs, @bitCast(@as(isize, dir.handle)), @intFromPtr(&buf));
    switch (std.os.linux.errno(rc)) {
        .SUCCESS => {},
        .ACCES, .PERM => return error.AccessDenied,
        .IO, .NOSYS, .NOENT, .NOTDIR, .FAULT, .LOOP => return error.FileSystem,
        else => return error.Unexpected,
    }
    const block_size: u64 = @intCast(buf.f_bsize);
    return .{ .free = buf.f_bavail * block_size, .total = buf.f_blocks * block_size };
}

// Isolated like space: std has no wrapper for posix_fadvise.
pub fn dropCachedPages(file: Io.File) error{CachedPagesKept}!void {
    const rc = std.os.linux.fadvise(file.handle, 0, 0, std.os.linux.POSIX_FADV.DONTNEED);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.CachedPagesKept;
}

pub fn syncDir(io: Io, dir: Dir) !void {
    const file: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try file.sync(io);
}

/// `renamed` is set once `name` holds the new bytes, so that a failure after it is not reported as an unchanged file.
pub fn writeAndRename(io: Io, dir: Dir, name: []const u8, bytes: []const u8, renamed: *bool) !void {
    var af = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, bytes);
    // The data must be on the device before the rename publishes it.
    try af.file.sync(io);
    // On FAT the rename leaves the moved file's start cluster and size in its inode until that inode is written, and
    // a directory sync does not write it. So the file is synced again after the rename, through the handle that
    // File.Atomic.replace would close.
    const temp_name = std.fmt.hex(af.file_basename_hex);
    try Dir.rename(af.dir, &temp_name, af.dir, af.dest_sub_path, io);
    af.file_exists = false;
    renamed.* = true;
    try af.file.sync(io);
}

/// `renamed` is set as for `writeAndRename`, and stays set when the directory sync after it fails.
pub fn writeAtomic(io: Io, dir: Dir, name: []const u8, bytes: []const u8, renamed: *bool) !void {
    try writeAndRename(io, dir, name, bytes, renamed);
    // The rename itself is only durable once the directory entry is synced.
    try syncDir(io, dir);
}

test "limine.conf search order and override" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var failed: []const u8 = "";
    try testing.expectEqual(@as(?[]const u8, null), try findLimineConf(io, tmp.dir, null, &failed));
    try test_support.writeFile(tmp.dir, "limine.conf", "");
    try test_support.writeFile(tmp.dir, "EFI/BOOT/limine.conf", "");
    try testing.expectEqualStrings("EFI/BOOT/limine.conf", (try findLimineConf(io, tmp.dir, null, &failed)).?);
    try test_support.writeFile(tmp.dir, "EFI/limine/limine.conf", "");
    try testing.expectEqualStrings("EFI/limine/limine.conf", (try findLimineConf(io, tmp.dir, null, &failed)).?);
    try testing.expectEqualStrings("limine.conf", (try findLimineConf(io, tmp.dir, "limine.conf", &failed)).?);
    try testing.expectEqual(@as(?[]const u8, null), try findLimineConf(io, tmp.dir, "nope.conf", &failed));
}

test "dropping the cached pages of a file succeeds" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_support.writeFile(tmp.dir, "a", "abc");
    const file = try tmp.dir.openFile(testing.io, "a", .{});
    defer file.close(testing.io);
    try dropCachedPages(file);
}

test "listFiles returns regular files with sizes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.writeFile(tmp.dir, "a", "abc");
    try tmp.dir.createDirPath(testing.io, "vmlinuz-x");
    const files = try listFiles(testing.io, arena_state.allocator(), tmp.dir);
    try testing.expectEqual(@as(usize, 1), files.len);
    try testing.expectEqualStrings("a", files[0].name);
    try testing.expectEqual(@as(u64, 3), files[0].size);
}

test "space reports free and total bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try space(tmp.dir);
    try testing.expect(s.total > 0);
    try testing.expect(s.free <= s.total);
}

test "writeAtomic replaces the content and leaves no temporary file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    var renamed = false;
    try writeAtomic(io, tmp.dir, "x", "a", &renamed);
    try writeAtomic(io, tmp.dir, "x", "b", &renamed);
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("b", try tmp.dir.readFile(io, "x", &buf));
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| : (count += 1) try testing.expectEqualStrings("x", entry.name);
    try testing.expectEqual(1, count);
}

test "writeAndRename reports the rename only once the name holds the new bytes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "x");
    var renamed = false;
    try testing.expectError(error.IsDir, writeAndRename(io, tmp.dir, "x", "a", &renamed));
    try testing.expect(!renamed);
    try test_support.writeFile(tmp.dir, "y", "old");
    try writeAndRename(io, tmp.dir, "y", "new", &renamed);
    try testing.expect(renamed);
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("new", try tmp.dir.readFile(io, "y", &buf));
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| count += 1;
    try testing.expectEqual(2, count);
}

test "Limine reads limine.conf next to its binary first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_support.writeFile(tmp.dir, "EFI/limine/limine.conf", "");
    try test_support.writeFile(tmp.dir, "limine.conf", "");
    try testing.expectEqualStrings("EFI/limine/limine.conf", (try limineReads(testing.io, arena_state.allocator(), tmp.dir, "EFI/limine/BOOTX64.EFI")).?);
}

test "Limine falls back to the ESP root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_support.writeFile(tmp.dir, "limine.conf", "");
    try testing.expectEqualStrings("limine.conf", (try limineReads(testing.io, arena_state.allocator(), tmp.dir, "EFI/BOOT/BOOTX64.EFI")).?);
}

test "Limine tries boot/limine before the root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_support.writeFile(tmp.dir, "boot/limine/limine.conf", "");
    try test_support.writeFile(tmp.dir, "limine.conf", "");
    try testing.expectEqualStrings("boot/limine/limine.conf", (try limineReads(testing.io, arena_state.allocator(), tmp.dir, "EFI/BOOT/BOOTX64.EFI")).?);
}

test "no limine.conf anywhere gives null" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectEqual(@as(?[]const u8, null), try limineReads(testing.io, arena_state.allocator(), tmp.dir, "EFI/BOOT/BOOTX64.EFI"));
}

test "ESP paths compare without case" {
    try testing.expect(sameEspPath("EFI/Limine/limine.conf", "efi/limine/LIMINE.CONF"));
    try testing.expect(!sameEspPath("EFI/limine/limine.conf", "limine.conf"));
}

test "ESP paths compare without dot and empty segments" {
    try testing.expect(sameEspPath("./EFI//limine/limine.conf", "EFI/limine/limine.conf"));
    try testing.expect(sameEspPath("EFI/./Limine/limine.conf/", "efi/limine/LIMINE.CONF"));
    try testing.expect(!sameEspPath("EFI/limine/limine.conf", "EFI/limine"));
    try testing.expect(!sameEspPath("EFI/../limine.conf", "limine.conf"));
}
