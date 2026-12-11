const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");

pub const Mount = struct {
    dev: []const u8,
    root: []const u8,
    mount_point: []const u8,
    fstype: []const u8,
    source: []const u8,
    subvol: ?[]const u8,
};

const pre_separator_fields = 6;

pub fn parse(arena: Allocator, text: []const u8) Allocator.Error![]const Mount {
    var mounts: std.ArrayList(Mount) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields: [pre_separator_fields]?[]const u8 = @splat(null);
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        var count: usize = 0;
        while (count < pre_separator_fields) : (count += 1) {
            fields[count] = it.next() orelse break;
        }
        if (count < pre_separator_fields) continue;
        // Field 7 onwards are optional tags up to the lone "-".
        var fstype: ?[]const u8 = null;
        while (it.next()) |token| {
            if (std.mem.eql(u8, token, "-")) {
                fstype = it.next();
                break;
            }
        }
        const type_name = fstype orelse continue;
        const source = it.next() orelse continue;
        try mounts.append(arena, .{
            .dev = try arena.dupe(u8, fields[2].?),
            .root = try unescape(arena, fields[3].?),
            .mount_point = try unescape(arena, fields[4].?),
            .fstype = try arena.dupe(u8, type_name),
            .source = try unescape(arena, source),
            .subvol = try subvolOption(arena, it.next() orelse ""),
        });
    }
    return mounts.items;
}

fn subvolOption(arena: Allocator, super_options: []const u8) Allocator.Error!?[]const u8 {
    var value: ?[]const u8 = null;
    var options = std.mem.splitScalar(u8, super_options, ',');
    while (options.next()) |option| {
        if (std.mem.startsWith(u8, option, "subvol=")) value = option["subvol=".len..];
    }
    return if (value) |escaped| try unescape(arena, escaped) else null;
}

fn unescape(arena: Allocator, field: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < field.len) {
        if (field[i] == '\\' and i + 4 <= field.len) {
            if (std.fmt.parseInt(u8, field[i + 1 .. i + 4], 8)) |byte| {
                try out.append(arena, byte);
                i += 4;
                continue;
            } else |_| {}
        }
        try out.append(arena, field[i]);
        i += 1;
    }
    return out.items;
}

fn isUnder(mount_point: []const u8, path: []const u8) bool {
    const prefix = std.mem.trimEnd(u8, mount_point, "/");
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return path.len == prefix.len or path[prefix.len] == '/';
}

pub fn containing(mounts: []const Mount, path: []const u8) ?Mount {
    var best: ?Mount = null;
    for (mounts) |mount| {
        if (!isUnder(mount.mount_point, path)) continue;
        if (best == null or mount.mount_point.len >= best.?.mount_point.len) best = mount;
    }
    return best;
}

pub fn subvolumePath(arena: Allocator, mount: Mount, path: []const u8) Allocator.Error![]const u8 {
    const below = std.mem.trim(u8, path[std.mem.trimEnd(u8, mount.mount_point, "/").len..], "/");
    const root = std.mem.trimEnd(u8, mount.root, "/");
    if (below.len == 0) return if (root.len == 0) "/" else root;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ root, below });
}

const target_lines =
    \\28 1 0:26 /@ / rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=256,subvol=/@
    \\33 28 259:6 / /boot rw,relatime - vfat /dev/nvme1n1p1 rw,utf8
    \\35 28 0:26 /@snapshots /.snapshots rw,noatime - btrfs /dev/nvme1n1p3 rw,subvolid=259,subvol=/@snapshots
    \\
;

test "parses the target system's lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mounts = try parse(arena_state.allocator(), target_lines);
    try testing.expectEqual(3, mounts.len);
    try testing.expectEqualStrings("0:26", mounts[0].dev);
    try testing.expectEqualStrings("/@", mounts[0].root);
    try testing.expectEqualStrings("/", mounts[0].mount_point);
    try testing.expectEqualStrings("btrfs", mounts[0].fstype);
    try testing.expectEqualStrings("vfat", mounts[1].fstype);
    try testing.expectEqualStrings("/boot", mounts[1].mount_point);
}

test "decodes octal escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mounts = try parse(arena_state.allocator(), "1 0 0:1 / /mnt/my\\040disk\\134x rw - ext4 /dev/x rw\n");
    try testing.expectEqual(1, mounts.len);
    try testing.expectEqualStrings("/mnt/my disk\\x", mounts[0].mount_point);
}

test "the source and the subvol option come after the separator" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mounts = try parse(arena_state.allocator(),
        \\29 1 0:27 /@ / rw,noatime - btrfs /dev/vda2 rw,compress=zstd:3,discard=async,space_cache=v2,subvolid=256,subvol=/@
        \\29 1 0:27 /@.broken / rw,noatime - btrfs /dev/vda2 rw,compress=zstd:3,discard=async,space_cache=v2,subvolid=256,subvol=/@.broken
        \\33 28 254:1 / /boot rw - vfat /dev/vda1 rw,fmask=0022
        \\34 28 254:1 / /x rw - btrfs
        \\
    );
    try testing.expectEqual(3, mounts.len);
    try testing.expectEqualStrings("/dev/vda2", mounts[0].source);
    try testing.expectEqualStrings("/@", mounts[0].subvol.?);
    try testing.expectEqualStrings("/dev/vda2", mounts[1].source);
    try testing.expectEqualStrings("/@.broken", mounts[1].subvol.?);
    try testing.expectEqualStrings("/dev/vda1", mounts[2].source);
    try testing.expectEqual(null, mounts[2].subvol);
}

test "the last subvol option wins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mounts = try parse(arena_state.allocator(), "1 0 0:1 / / rw - btrfs /dev/x subvol=/a,subvol=/b\n");
    try testing.expectEqualStrings("/b", mounts[0].subvol.?);
}

test "escaped sources and subvolumes are unescaped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mounts = try parse(arena_state.allocator(), "1 0 0:1 / / rw - btrfs /dev/disk/by-label/my\\040disk rw,subvol=/a\\054b\n");
    try testing.expectEqualStrings("/dev/disk/by-label/my disk", mounts[0].source);
    try testing.expectEqualStrings("/a,b", mounts[0].subvol.?);
}

test "skips lines without a separator or enough fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mounts = try parse(arena_state.allocator(), "garbage\n1 0 0:1 / / rw\n\n1 0 0:1 / / rw - \n");
    try testing.expectEqual(0, mounts.len);
}

test "flat layout" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mounts = try parse(arena, target_lines);
    const mount = containing(mounts, "/.snapshots").?;
    try testing.expectEqualStrings("/@snapshots", try subvolumePath(arena, mount, "/.snapshots"));
}

test "nested layout" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mounts = try parse(arena, "28 1 0:26 /@ / rw - btrfs /dev/x rw\n");
    const mount = containing(mounts, "/.snapshots").?;
    try testing.expectEqualStrings("/@/.snapshots", try subvolumePath(arena, mount, "/.snapshots"));
}

test "prefixes are compared by component" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mounts = try parse(arena_state.allocator(),
        \\1 0 0:1 / / rw - btrfs /dev/x rw
        \\2 1 0:2 / /.snap rw - btrfs /dev/x rw
        \\
    );
    try testing.expectEqualStrings("/", containing(mounts, "/.snapshots").?.mount_point);
    try testing.expectEqualStrings("/.snap", containing(mounts, "/.snap/1").?.mount_point);
}

test "the later of two mounts on one point wins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mounts = try parse(arena_state.allocator(),
        \\1 0 0:1 / /mnt rw - ext4 /dev/a rw
        \\2 1 0:2 / /mnt rw - xfs /dev/b rw
        \\
    );
    try testing.expectEqualStrings("xfs", containing(mounts, "/mnt/x").?.fstype);
}

test "a snapshot boot's overlay root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const mounts = try parse(arena_state.allocator(),
        \\40 1 0:40 / / rw,relatime - overlay LiveOS_rootfs rw,lowerdir=/run/rootfsbase,upperdir=/run/overlayfs/root,workdir=/run/overlayfs/work
        \\
    );
    try testing.expectEqualStrings("overlay", containing(mounts, "/").?.fstype);
}

test "fuzz: mountinfo gives whole mounts and the mount a path lies under" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzMountinfo, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzMountinfo(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text_buf: [4096]u8 = undefined;
    const text = fuzz_support.lines(smith, &text_buf, &.{
        "28 1 0:26 /@ / rw,noatime - btrfs /dev/x rw,subvol=/@",
        "35 28 0:26 /@snapshots /.snapshots rw - btrfs /dev/x rw",
        "33 28 259:6 / /boot rw - vfat /dev/y rw",
        "40 28 0:26 /with\\040space /mnt/a\\134b rw - btrfs /dev/x rw",
        "41 28 0:26 /x /y rw shared:1 - btrfs /dev/x rw",
        "42 28 0:26 /@ /z rw - btrfs /dev/disk/by-label/my\\040disk rw,subvol=/a\\054b,subvolid=5,subvol=/@",
        "43 28 0:26 /@ /w rw - btrfs /dev/x rw,subvolid=5",
        "1 2 3 4 5 6",
        "1 2 3 4 5 6 -",
        "\\\\\\ \\0 \\08 \\777",
    });

    const known_paths = [_][]const u8{ "/", "/.snapshots", "/.snapshots/4/snapshot", "/boot", "/with space", "/mnt/a\\b", "/y/z" };
    var random_path: [64]u8 = undefined;
    const path = if (smith.value(bool))
        known_paths[smith.index(known_paths.len)]
    else
        random_path[0..smith.slice(&random_path)];

    const mounts = try parse(arena, text);
    for (mounts) |mount| {
        try testing.expect(mount.dev.len > 0 and mount.root.len > 0);
        try testing.expect(mount.mount_point.len > 0 and mount.fstype.len > 0);
        try testing.expect(mount.source.len > 0);
        if (std.mem.indexOf(u8, text, "subvol=") == null) try testing.expectEqual(null, mount.subvol);
    }
    const mount = containing(mounts, path) orelse return;
    try testing.expect(std.mem.startsWith(u8, path, std.mem.trimEnd(u8, mount.mount_point, "/")));
    try testing.expect((try subvolumePath(arena, mount, path)).len > 0);
}
