const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const linux = std.os.linux;
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");
const test_support = @import("test_support.zig");

pub const TopLevel = struct {
    mount: std.posix.fd_t,
    dir: Io.Dir,

    pub fn close(self: TopLevel) void {
        _ = linux.close(self.dir.handle);
        _ = linux.close(self.mount);
    }
};

pub fn mountTopLevel(source: [*:0]const u8) !TopLevel {
    const context = try checkFd(linux.fsopen("btrfs", .{ .CLOEXEC = true }));
    defer _ = linux.close(context);
    try check(linux.fsconfig(context, .SET_STRING, "source", source, 0));
    try check(linux.fsconfig(context, .SET_STRING, "subvolid", "5", 0));
    try check(linux.fsconfig(context, .CREATE, null, null, 0));
    const mount = try checkFd(linux.fsmount(context, .{ .CLOEXEC = true }, @bitCast(@as(u32, 0))));
    errdefer _ = linux.close(mount);
    // fsmount gives an O_PATH fd, which ioctls and syncfs refuse.
    const dir = try checkFd(linux.openat(mount, ".", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0));
    return .{ .mount = mount, .dir = .{ .handle = dir } };
}

pub const Child = struct { id: u64, path: []const u8 };

/// The subvolumes nested in the one that holds `dir` and lying below `dir`, with paths relative to it.
pub fn childSubvolumes(arena: Allocator, dir: Io.Dir) ![]const Child {
    var children: std.ArrayList(Child) = .empty;
    var refs = std.mem.zeroes(GetSubvolRootrefArgs);
    while (true) {
        // EOVERFLOW means more remain, and the kernel has moved min_treeid past those it gave.
        const more = if (ioctl(dir, ioc.get_subvol_rootref, &refs)) |_| false else |err| switch (err) {
            error.Overflow => true,
            else => return err,
        };
        for (refs.rootref[0..refs.num_items]) |ref| {
            var lookup = std.mem.zeroes(InoLookupUserArgs);
            lookup.dirid = ref.dirid;
            lookup.treeid = ref.treeid;
            ioctl(dir, ioc.ino_lookup_user, &lookup) catch |err| switch (err) {
                // The kernel refuses to name a subvolume that is not below dir.
                error.AccessDenied => continue,
                else => return err,
            };
            try children.append(arena, .{ .id = ref.treeid, .path = try childPath(arena, &lookup) });
        }
        if (!more) return children.items;
    }
}

fn childPath(arena: Allocator, lookup: *const InoLookupUserArgs) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ std.mem.sliceTo(&lookup.path, 0), std.mem.sliceTo(&lookup.name, 0) });
}

pub fn defaultSubvolume(dir: Io.Dir) !u64 {
    var search = std.mem.zeroes(SearchArgs);
    search.key = .{
        .tree_id = root_tree_objectid,
        .min_objectid = root_tree_dir_objectid,
        .max_objectid = root_tree_dir_objectid,
        .min_offset = 0,
        .max_offset = std.math.maxInt(u64),
        .min_transid = 0,
        .max_transid = std.math.maxInt(u64),
        .min_type = dir_item_key,
        .max_type = dir_item_key,
        .nr_items = std.math.maxInt(u32),
    };
    try ioctl(dir, ioc.tree_search, &search);
    return defaultFromSearch(&search.buf, search.key.nr_items) orelse fs_tree_objectid;
}

pub fn defaultFromSearch(buf: []const u8, nr_items: u32) ?u64 {
    var rest = buf;
    for (0..nr_items) |_| {
        if (rest.len < @sizeOf(SearchHeader)) return null;
        const header = std.mem.bytesToValue(SearchHeader, rest[0..@sizeOf(SearchHeader)]);
        rest = rest[@sizeOf(SearchHeader)..];
        if (rest.len < header.len) return null;
        const item = rest[0..header.len];
        rest = rest[header.len..];
        if (header.type != dir_item_key) continue;
        if (defaultLocation(item)) |location| return location;
    }
    return null;
}

fn defaultLocation(dir_item: []const u8) ?u64 {
    if (dir_item.len < dir_item_size) return null;
    const name_len = std.mem.readInt(u16, dir_item[dir_item_name_len_at..][0..2], .little);
    const name = dir_item[dir_item_size..];
    if (name.len < name_len or !std.mem.eql(u8, name[0..name_len], "default")) return null;
    return std.mem.readInt(u64, dir_item[0..8], .little);
}

/// The snapshot is writable, as `flags` leaves out `BTRFS_SUBVOL_RDONLY`.
pub fn snapshot(source: Io.Dir, parent: Io.Dir, name: []const u8) !void {
    var args = std.mem.zeroes(VolArgsV2);
    args.fd = source.handle;
    _ = try nameZ(&args.name, name);
    try ioctl(parent, ioc.snap_create_v2, &args);
}

pub fn exchange(parent: Io.Dir, a: []const u8, b: []const u8) !void {
    var a_buf: [subvol_name_max + 1]u8 = undefined;
    var b_buf: [subvol_name_max + 1]u8 = undefined;
    try check(linux.renameat2(parent.handle, try nameZ(&a_buf, a), parent.handle, try nameZ(&b_buf, b), .{ .EXCHANGE = true }));
}

pub fn syncFileSystem(dir: Io.Dir) !void {
    try check(linux.syncfs(dir.handle));
}

pub fn destroy(parent: Io.Dir, name: []const u8) !void {
    var args = std.mem.zeroes(VolArgsV2);
    _ = try nameZ(&args.name, name);
    try ioctl(parent, ioc.snap_destroy_v2, &args);
}

fn nameZ(buf: *[subvol_name_max + 1]u8, name: []const u8) error{ BadPathName, NameTooLong }![:0]const u8 {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
        std.mem.findAny(u8, name, "/\x00") != null) return error.BadPathName;
    if (name.len > subvol_name_max) return error.NameTooLong;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return buf[0..name.len :0];
}

fn ioctl(dir: Io.Dir, request: u32, args: anytype) !void {
    try check(linux.ioctl(dir.handle, request, @intFromPtr(args)));
}

fn checkFd(rc: usize) !linux.fd_t {
    try check(rc);
    return @intCast(rc);
}

fn check(rc: usize) !void {
    return switch (linux.errno(rc)) {
        .SUCCESS => {},
        .PERM => error.PermissionDenied,
        .ACCES => error.AccessDenied,
        .NOENT => error.FileNotFound,
        .EXIST => error.PathAlreadyExists,
        .NOTEMPTY => error.DirNotEmpty,
        .NOTTY => error.NotBtrfs,
        .NOSPC => error.NoSpaceLeft,
        .ROFS => error.ReadOnlyFileSystem,
        .BUSY => error.DeviceBusy,
        .NODEV => error.NoDevice,
        .OVERFLOW => error.Overflow,
        .IO => error.FileSystem,
        .NAMETOOLONG => error.NameTooLong,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

const root_tree_objectid = 1;
const fs_tree_objectid = 5;
const root_tree_dir_objectid = 6;
const dir_item_key = 84;

// struct btrfs_dir_item is packed, so no extern struct matches it: the location key's objectid comes first,
// name_len is at byte 27, and the name follows the item's 30 bytes.
const dir_item_size = 30;
const dir_item_name_len_at = 27;

const subvol_name_max = 4039;

// std has no btrfs ioctls, so these match their structs in include/uapi/linux/btrfs.h.
const VolArgsV2 = extern struct {
    fd: i64,
    transid: u64,
    flags: u64,
    unused: [4]u64,
    name: [subvol_name_max + 1]u8,
};

const GetSubvolRootrefArgs = extern struct {
    min_treeid: u64,
    rootref: [255]extern struct { treeid: u64, dirid: u64 },
    num_items: u8,
    @"align": [7]u8,
};

const InoLookupUserArgs = extern struct {
    dirid: u64,
    treeid: u64,
    name: [256]u8,
    path: [3824]u8,
};

const SearchKey = extern struct {
    tree_id: u64,
    min_objectid: u64,
    max_objectid: u64,
    min_offset: u64,
    max_offset: u64,
    min_transid: u64,
    max_transid: u64,
    min_type: u32,
    max_type: u32,
    nr_items: u32,
    unused: u32 = 0,
    unused1: u64 = 0,
    unused2: u64 = 0,
    unused3: u64 = 0,
    unused4: u64 = 0,
};

const SearchArgs = extern struct {
    key: SearchKey,
    buf: [3992]u8,
};

const SearchHeader = extern struct {
    transid: u64,
    objectid: u64,
    offset: u64,
    type: u32,
    len: u32,
};

comptime {
    assert(@sizeOf(VolArgsV2) == 4096);
    assert(@sizeOf(GetSubvolRootrefArgs) == 4096);
    assert(@sizeOf(InoLookupUserArgs) == 4096);
    assert(@sizeOf(SearchKey) == 104);
    assert(@sizeOf(SearchArgs) == 4096);
    assert(@sizeOf(SearchHeader) == 32);
}

const ioc = struct {
    const magic = 0x94;
    const tree_search = linux.IOCTL.IOWR(magic, 17, SearchArgs);
    const snap_create_v2 = linux.IOCTL.IOW(magic, 23, VolArgsV2);
    const get_subvol_rootref = linux.IOCTL.IOWR(magic, 61, GetSubvolRootrefArgs);
    const ino_lookup_user = linux.IOCTL.IOWR(magic, 62, InoLookupUserArgs);
    const snap_destroy_v2 = linux.IOCTL.IOW(magic, 63, VolArgsV2);
};

test "the ioctl numbers are the kernel's" {
    try testing.expectEqual(0x50009417, ioc.snap_create_v2);
    try testing.expectEqual(0x5000943f, ioc.snap_destroy_v2);
    try testing.expectEqual(0xd000943d, ioc.get_subvol_rootref);
    try testing.expectEqual(0xd000943e, ioc.ino_lookup_user);
    try testing.expectEqual(0xd0009411, ioc.tree_search);
}

const TestDirItem = struct { name: []const u8, location: u64, len: ?u32 = null };

fn putDirItem(out: []u8, item: TestDirItem) []const u8 {
    const len = item.len orelse dir_item_size + item.name.len;
    const header: SearchHeader = .{ .transid = 7, .objectid = root_tree_dir_objectid, .offset = 0, .type = dir_item_key, .len = @intCast(len) };
    @memcpy(out[0..@sizeOf(SearchHeader)], std.mem.asBytes(&header));
    const dir_item = out[@sizeOf(SearchHeader)..];
    @memset(dir_item[0..dir_item_size], 0);
    std.mem.writeInt(u64, dir_item[0..8], item.location, .little);
    std.mem.writeInt(u16, dir_item[dir_item_name_len_at..][0..2], @intCast(item.name.len), .little);
    @memcpy(dir_item[dir_item_size..][0..item.name.len], item.name);
    return out[0 .. @sizeOf(SearchHeader) + dir_item_size + item.name.len];
}

test "the default subvolume is the location of the default dir item" {
    var buf: [256]u8 = undefined;
    const other = putDirItem(&buf, .{ .name = "other", .location = 300 });
    const default = putDirItem(buf[other.len..], .{ .name = "default", .location = 256 });
    try testing.expectEqual(256, defaultFromSearch(buf[0 .. other.len + default.len], 2));
    try testing.expectEqual(null, defaultFromSearch(other, 1));
    const cut = putDirItem(&buf, .{ .name = "default", .location = 256, .len = dir_item_size + 6 });
    try testing.expectEqual(null, defaultFromSearch(cut, 1));
}

test "child paths join the lookup's path and name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lookup = std.mem.zeroes(InoLookupUserArgs);
    @memcpy(lookup.path[0..4], "a/b/");
    @memcpy(lookup.name[0..1], "c");
    try testing.expectEqualStrings("a/b/c", try childPath(arena, &lookup));
    @memset(&lookup.path, 0);
    try testing.expectEqualStrings("c", try childPath(arena, &lookup));
}

test "a name is one component that fits the kernel's buffer" {
    var buf: [subvol_name_max + 1]u8 = undefined;
    const long: [subvol_name_max + 1]u8 = @splat('x');
    try testing.expectEqualStrings("@.broken", try nameZ(&buf, "@.broken"));
    try testing.expectEqual(subvol_name_max, (try nameZ(&buf, long[0..subvol_name_max])).len);
    for ([_][]const u8{ "", ".", "..", "a/b", "a\x00b" }) |name| {
        try testing.expectError(error.BadPathName, nameZ(&buf, name));
    }
    try testing.expectError(error.NameTooLong, nameZ(&buf, &long));
}

test "a failed writeback and an overlong name are errors with words" {
    const failed = struct {
        fn rc(err: linux.E) usize {
            return @bitCast(-@as(isize, @backingInt(err)));
        }
    }.rc;
    try testing.expectError(error.FileSystem, check(failed(.IO)));
    try testing.expectError(error.NameTooLong, check(failed(.NAMETOOLONG)));
}

test "exchanging two names swaps them" {
    // A real fd, not O_PATH: syncfs refuses an O_PATH fd.
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try test_support.writeFile(tmp.dir, "a/from-a", "");
    try test_support.writeFile(tmp.dir, "b/from-b", "");
    try exchange(tmp.dir, "a", "b");
    try tmp.dir.access(testing.io, "a/from-b", .{});
    try tmp.dir.access(testing.io, "b/from-a", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "a/from-a", .{}));
    try syncFileSystem(tmp.dir);
}

test "every kernel call compiles though only the VM makes it" {
    testing.refAllDecls(@This());
    testing.refAllDecls(TopLevel);
}

test "fuzz: the default subvolume comes only from a whole default dir item" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzDefaultFromSearch, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzDefaultFromSearch(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    var count: u32 = 0;
    while (!smith.eos()) : (count += 1) {
        var item_buf: [@sizeOf(SearchHeader) + dir_item_size + 16]u8 = undefined;
        const item = drawSearchItem(smith, &item_buf);
        if (len + item.len > buf.len) break;
        @memcpy(buf[len..][0..item.len], item);
        len += item.len;
    }
    const bytes = buf[0..if (smith.value(bool)) len else smith.index(len + 1)];
    const nr_items = if (smith.value(bool)) count else smith.value(u32);
    const found = defaultFromSearch(bytes, nr_items);
    if (nr_items > 0) if (wholeDefaultItemAt(bytes, 0)) |first| try testing.expectEqual(first, found);
    const location = found orelse return;
    try testing.expect(nr_items > 0);
    try testing.expect(holdsDefaultItem(bytes, location));
}

fn drawSearchItem(smith: *testing.Smith, out: []u8) []const u8 {
    const names = [_][]const u8{ "default", "defaul", "defaults", "other" };
    var random_name: [16]u8 = undefined;
    const name = if (smith.value(bool)) names[smith.index(names.len)] else random_name[0..smith.slice(&random_name)];
    const whole_len: u32 = @intCast(dir_item_size + name.len);
    const header: SearchHeader = .{
        .transid = smith.value(u64),
        .objectid = smith.value(u64),
        .offset = smith.value(u64),
        .type = if (smith.value(bool)) dir_item_key else smith.value(u32),
        .len = if (smith.value(bool)) whole_len else smith.value(u8),
    };
    @memcpy(out[0..@sizeOf(SearchHeader)], std.mem.asBytes(&header));
    const dir_item = out[@sizeOf(SearchHeader)..];
    smith.bytes(dir_item[0..dir_item_size]);
    const name_len: u16 = if (smith.value(bool)) @intCast(name.len) else smith.value(u16);
    std.mem.writeInt(u16, dir_item[dir_item_name_len_at..][0..2], name_len, .little);
    @memcpy(dir_item[dir_item_size..][0..name.len], name);
    return out[0 .. @sizeOf(SearchHeader) + whole_len];
}

/// Tries every offset rather than walking the items as `defaultFromSearch` does.
fn holdsDefaultItem(bytes: []const u8, location: u64) bool {
    for (0..bytes.len) |at| {
        if (wholeDefaultItemAt(bytes, at) == location) return true;
    }
    return false;
}

/// The location of the item whose search header starts at `at`, when it is a dir item that holds the whole name
/// `default` and the bytes hold all of it.
fn wholeDefaultItemAt(bytes: []const u8, at: usize) ?u64 {
    const name = "default";
    if (bytes.len - at < @sizeOf(SearchHeader) + dir_item_size + name.len) return null;
    const header = std.mem.bytesToValue(SearchHeader, bytes[at..][0..@sizeOf(SearchHeader)]);
    const dir_item = bytes[at + @sizeOf(SearchHeader) ..];
    if (header.type != dir_item_key or header.len < dir_item_size + name.len or dir_item.len < header.len) return null;
    if (std.mem.readInt(u16, dir_item[dir_item_name_len_at..][0..2], .little) != name.len) return null;
    if (!std.mem.eql(u8, dir_item[dir_item_size..][0..name.len], name)) return null;
    return std.mem.readInt(u64, dir_item[0..8], .little);
}
