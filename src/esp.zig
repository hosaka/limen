const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const layout = @import("layout.zig");

pub const conf_search = [_][]const u8{ "EFI/limine/limine.conf", "EFI/BOOT/limine.conf", "limine/limine.conf", "limine.conf" };

fn exists(io: Io, dir: Dir, path: []const u8) !bool {
    dir.access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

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

pub fn syncDir(io: Io, dir: Dir) !void {
    const file: Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    try file.sync(io);
}

pub fn writeAndRename(io: Io, dir: Dir, name: []const u8, bytes: []const u8) !void {
    var af = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, bytes);
    // File.Atomic.replace does not fsync: the data must be durable before the rename publishes it.
    try af.file.sync(io);
    try af.replace(io);
}

pub fn writeAtomic(io: Io, dir: Dir, name: []const u8, bytes: []const u8) !void {
    try writeAndRename(io, dir, name, bytes);
    // The rename itself is only durable once the directory entry is synced.
    try syncDir(io, dir);
}

fn put(dir: Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

test "limine.conf search order and override" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var failed: []const u8 = "";
    try testing.expectEqual(@as(?[]const u8, null), try findLimineConf(io, tmp.dir, null, &failed));
    try put(tmp.dir, "limine.conf", "");
    try put(tmp.dir, "EFI/BOOT/limine.conf", "");
    try testing.expectEqualStrings("EFI/BOOT/limine.conf", (try findLimineConf(io, tmp.dir, null, &failed)).?);
    try put(tmp.dir, "EFI/limine/limine.conf", "");
    try testing.expectEqualStrings("EFI/limine/limine.conf", (try findLimineConf(io, tmp.dir, null, &failed)).?);
    try testing.expectEqualStrings("limine.conf", (try findLimineConf(io, tmp.dir, "limine.conf", &failed)).?);
    try testing.expectEqual(@as(?[]const u8, null), try findLimineConf(io, tmp.dir, "nope.conf", &failed));
}

test "listFiles returns regular files with sizes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try put(tmp.dir, "a", "abc");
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
    try writeAtomic(io, tmp.dir, "x", "a");
    try writeAtomic(io, tmp.dir, "x", "b");
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("b", try tmp.dir.readFile(io, "x", &buf));
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| : (count += 1) try testing.expectEqualStrings("x", entry.name);
    try testing.expectEqual(1, count);
}
