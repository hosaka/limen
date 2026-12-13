const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const testing = std.testing;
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
