const std = @import("std");
const Dir = std.Io.Dir;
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
