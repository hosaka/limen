const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const efi_binary = @import("efi_binary.zig");
const record = @import("record.zig");
const snapshots = @import("snapshots.zig");
const store = @import("store.zig");

pub const stale_conf =
    "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n\n# BEGIN limen kernels\n" ++
    "/Old Title\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
    "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n# END limen kernels\n\n/Windows\n    protocol: efi\n";
pub const synced_conf =
    "timeout: 3\n\n${CMDLINE}=root=UUID=x rw\n\n# BEGIN limen kernels\n" ++
    "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
    "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n# END limen kernels\n\n/Windows\n    protocol: efi\n";
pub const conf_path = "boot/EFI/limine/limine.conf";

pub fn bindSocket(path: []const u8, sock_type: u32) !i32 {
    const rc = linux.socket(linux.AF.UNIX, sock_type | linux.SOCK.CLOEXEC, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(rc));
    const fd: i32 = @intCast(rc);
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(addr.path[0..path.len], path);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.bind(fd, @ptrCast(&addr), @intCast(@sizeOf(linux.sa_family_t) + path.len + 1))));
    return fd;
}

/// The absolute path of a socket named `log` in `tmp`, which a socket address needs.
pub fn tmpSocketPath(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(testing.io, &dir_buf)];
    return std.fmt.bufPrint(buf, "{s}/log", .{dir_path});
}

/// A PE image of which only the fields that the Limine check reads are set, with `tag` to tell two images apart.
pub fn peImage(arena: Allocator, machine: u16, limine: bool, tag: []const u8) Allocator.Error![]u8 {
    const pe_at = 0x40;
    var image: std.ArrayList(u8) = .empty;
    try image.appendNTimes(arena, 0, pe_at);
    @memcpy(image.items[0..2], "MZ");
    std.mem.writeInt(u32, image.items[0x3C..][0..4], pe_at, .little);
    try image.appendSlice(arena, "PE\x00\x00");
    try image.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(u16, machine)));
    try image.appendSlice(arena, tag);
    if (limine) try image.appendSlice(arena, efi_binary.marker);
    return image.items;
}

/// A boot image of which only the header fields that the version lookup reads are set.
pub fn bzImage(arena: Allocator, version: []const u8) Allocator.Error![]u8 {
    const image = try arena.alloc(u8, 0x600);
    @memset(image, 0);
    @memcpy(image[0x202..][0..4], "HdrS");
    std.mem.writeInt(u16, image[0x206..][0..2], 0x020F, .little);
    std.mem.writeInt(u16, image[0x20E..][0..2], 0x0300, .little);
    const text = std.fmt.bufPrint(image[0x500..], "{s} (builder@host) #1 SMP", .{version}) catch unreachable;
    image[0x500 + text.len] = 0;
    return image;
}

pub const Compression = enum { none, gzip, zstd, lz4 };
pub const ArchivePart = struct { compression: Compression, members: []const []const u8 };

/// An initramfs image of one newc archive per part, in order. A member ending in `/` is a directory, the others are
/// empty files.
pub fn initramfsImage(arena: Allocator, parts: []const ArchivePart) Allocator.Error![]u8 {
    var image: std.ArrayList(u8) = .empty;
    for (parts) |part| {
        const archive = try newcArchive(arena, part.members);
        switch (part.compression) {
            .none => try image.appendSlice(arena, archive),
            .gzip => try appendGzip(arena, &image, archive),
            .zstd => try appendZstd(arena, &image, archive),
            .lz4 => try image.appendSlice(arena, "\x02\x21\x4c\x18" ++ &@as([8]u8, @splat(0))),
        }
    }
    return image.items;
}

fn newcArchive(arena: Allocator, members: []const []const u8) Allocator.Error![]u8 {
    var archive: std.ArrayList(u8) = .empty;
    for (members, 1..) |member, ino| {
        if (std.mem.cutSuffix(u8, member, "/")) |dir| {
            try appendNewcEntry(arena, &archive, ino, 0o040755, dir);
        } else {
            try appendNewcEntry(arena, &archive, ino, 0o100644, member);
        }
    }
    try appendNewcEntry(arena, &archive, 0, 0, "TRAILER!!!");
    return archive.items;
}

fn appendNewcEntry(arena: Allocator, archive: *std.ArrayList(u8), ino: usize, mode: u32, name: []const u8) Allocator.Error!void {
    // ino, mode, uid, gid, nlink, mtime, filesize, devmajor, devminor, rdevmajor, rdevminor, namesize, check
    const fields = [_]usize{ ino, mode, 0, 0, 1, 0, 0, 0, 0, 0, 0, name.len + 1, 0 };
    try archive.appendSlice(arena, "070701");
    for (fields) |field| try archive.print(arena, "{x:0>8}", .{field});
    try archive.appendSlice(arena, name);
    try archive.append(arena, 0);
    try archive.appendSlice(arena, "\x00\x00\x00"[0 .. std.mem.alignForward(usize, archive.items.len, 4) - archive.items.len]);
}

fn appendLittle(arena: Allocator, list: *std.ArrayList(u8), comptime T: type, value: T) Allocator.Error!void {
    var bytes: [@divExact(@typeInfo(T).int.bits, 8)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try list.appendSlice(arena, &bytes);
}

/// A gzip member of stored deflate blocks.
fn appendGzip(arena: Allocator, image: *std.ArrayList(u8), data: []const u8) Allocator.Error!void {
    try image.appendSlice(arena, &.{ 0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 0x03 });
    var rest = data;
    while (true) {
        const block = rest[0..@min(rest.len, std.math.maxInt(u16))];
        rest = rest[block.len..];
        // BFINAL is the lowest bit and BTYPE 00 (stored) the next two, the rest of the byte is padding.
        try image.append(arena, @intFromBool(rest.len == 0));
        try appendLittle(arena, image, u16, @intCast(block.len));
        try appendLittle(arena, image, u16, ~@as(u16, @intCast(block.len)));
        try image.appendSlice(arena, block);
        if (rest.len == 0) break;
    }
    try appendLittle(arena, image, u32, std.hash.Crc32.hash(data));
    try appendLittle(arena, image, u32, @truncate(data.len));
}

/// A zstd frame of raw blocks.
fn appendZstd(arena: Allocator, image: *std.ArrayList(u8), data: []const u8) Allocator.Error!void {
    try appendLittle(arena, image, u32, 0xFD2FB528);
    // Single_Segment with an 8-byte Frame_Content_Size, which makes the content its own window.
    try image.append(arena, 0xE0);
    try appendLittle(arena, image, u64, data.len);
    var rest = data;
    while (true) {
        const block = rest[0..@min(rest.len, std.compress.zstd.block_size_max)];
        rest = rest[block.len..];
        // Last_Block is the lowest bit, Block_Type 0 (raw) the next two, Block_Size the rest.
        try appendLittle(arena, image, u24, @as(u24, @intFromBool(rest.len == 0)) | @as(u24, @intCast(block.len)) << 3);
        try image.appendSlice(arena, block);
        if (rest.len == 0) break;
    }
}

pub fn writeFile(dir: Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

/// Writes `bytes` into the store of the ESP root `esp` and returns their digest.
pub fn writeStoreFile(esp: Dir, bytes: []const u8) !record.Digest {
    try esp.createDirPath(testing.io, store.store_dir);
    var dir = try esp.openDir(testing.io, store.store_dir, .{});
    defer dir.close(testing.io);
    var hasher: store.Blake2b512 = .init(.{});
    hasher.update(bytes);
    var raw: [store.Blake2b512.digest_length]u8 = undefined;
    hasher.final(&raw);
    const digest = std.fmt.bytesToHex(raw, .lower);
    try dir.writeFile(testing.io, .{ .sub_path = digest[0..store.name_len], .data = bytes });
    return digest;
}

pub fn populate(dir: Dir, with_run: bool, with_log: bool) !void {
    try writeFile(dir, "boot/vmlinuz-6.18.67_1", "k");
    try writeFile(dir, "boot/initramfs-6.18.67_1.img", "i");
    try writeFile(dir, "usr/lib/modules/6.18.67_1/modules.builtin", "");
    try writeFile(dir, conf_path, stale_conf);
    if (with_run) try dir.createDirPath(testing.io, "run");
    if (with_log) try dir.createDirPath(testing.io, "var/log");
}

pub const active_live: snapshots.Live = .{
    .mountinfo = "28 1 0:26 /@ / rw - btrfs /dev/sda3 rw,subvol=/@\n35 28 0:26 /@snapshots /.snapshots rw - btrfs /dev/sda3 rw,subvol=/@snapshots\n",
    .cmdline = "root=UUID=x rw\n",
};
