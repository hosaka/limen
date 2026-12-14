const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const layout = @import("layout.zig");
const record = @import("record.zig");
const store = @import("store.zig");
const fuzz_support = @import("fuzz_support.zig");

const entries_directory = "other kernels";
const store_prefix = "boot():/" ++ store.store_dir ++ "/";
const path_keys = [_][]const u8{ "path:", "module_path:" };

/// The digests of a kernel's files, whose store copies its entry boots.
pub const KernelDigests = struct { vmlinuz: record.Digest, initramfs: ?record.Digest };

/// With `digests`, one per kernel, each entry boots the store copies of its kernel's files, checked by their hashes.
pub fn renderEntries(
    w: *std.Io.Writer,
    title: []const u8,
    macro_name: []const u8,
    kernels: []const layout.Kernel,
    digests: ?[]const KernelDigests,
) std.Io.Writer.Error!void {
    std.debug.assert(kernels.len > 0);
    if (digests) |all| std.debug.assert(all.len == kernels.len);
    const newest = kernels[0];
    try w.print("/{s}\n    comment: kernel {s}", .{ title, newest.version });
    if (newest.package) |package| try w.print(" ({s})", .{package});
    try w.writeByte('\n');
    try renderBody(w, "    ", macro_name, newest, if (digests) |all| all[0] else null);
    if (kernels.len == 1) return;

    try w.print("/{s} ({s})\n", .{ title, entries_directory });
    for (kernels[1..], 1..) |kernel, i| {
        try w.print("//{s}\n", .{kernel.package orelse kernel.version});
        if (kernel.package != null) try w.print("    comment: kernel {s}\n", .{kernel.version});
        try renderBody(w, "    ", macro_name, kernel, if (digests) |all| all[i] else null);
    }
}

fn renderBody(w: *std.Io.Writer, indent: []const u8, macro_name: []const u8, kernel: layout.Kernel, digests: ?KernelDigests) std.Io.Writer.Error!void {
    try w.print("{s}protocol: linux\n", .{indent});
    try renderPath(w, indent, "path", kernel.vmlinuz.name, if (digests) |d| d.vmlinuz else null);
    if (kernel.initramfs) |initramfs| try renderPath(w, indent, "module_path", initramfs.name, if (digests) |d| d.initramfs.? else null);
    try w.print("{s}cmdline: ${{{s}}}\n", .{ indent, macro_name });
}

fn renderPath(w: *std.Io.Writer, indent: []const u8, key: []const u8, name: []const u8, digest: ?record.Digest) std.Io.Writer.Error!void {
    const d = digest orelse return w.print("{s}{s}: boot():/{s}\n", .{ indent, key, name });
    try w.print("{s}{s}: {s}{s}#{s}\n", .{ indent, key, store_prefix, d[0..store.name_len], &d });
}

/// The store names that the `path:` and `module_path:` lines of `block` name, each once, as slices of `block`.
pub fn storeNames(arena: Allocator, block: []const u8) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, block, '\n');
    while (lines.next()) |line| {
        const name = storeName(line) orelse continue;
        for (names.items) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else try names.append(arena, name);
    }
    return names.items;
}

/// A store copy that a line of the kernels block names with the hash Limine checks it against, in the form limen
/// renders: the name is the start of the hash.
pub const HashedCopy = struct { name: []const u8, digest: record.Digest, role: layout.FileRole };

/// The store copies that the `path:` and `module_path:` lines of `block` name with their hash, each once.
pub fn hashedCopies(arena: Allocator, block: []const u8) Allocator.Error![]const HashedCopy {
    var copies: std.ArrayList(HashedCopy) = .empty;
    var lines = std.mem.splitScalar(u8, block, '\n');
    while (lines.next()) |line| {
        const copy = hashedCopy(line) orelse continue;
        for (copies.items) |known| {
            if (std.mem.eql(u8, known.name, copy.name)) break;
        } else try copies.append(arena, copy);
    }
    return copies.items;
}

fn hashedCopy(line: []const u8) ?HashedCopy {
    const found = storePath(line) orelse return null;
    const hash = std.mem.cutPrefix(u8, found.after, "#") orelse return null;
    if (hash.len < record.digest_len) return null;
    const digest = record.parseDigest(hash[0..record.digest_len]) catch return null;
    if (std.mem.trim(u8, hash[record.digest_len..], " \t\r").len != 0) return null;
    if (!std.mem.eql(u8, digest[0..store.name_len], found.name)) return null;
    return .{ .name = found.name, .digest = digest, .role = found.role };
}

const StorePath = struct { name: []const u8, role: layout.FileRole, after: []const u8 };

fn storePath(line: []const u8) ?StorePath {
    const option = std.mem.trimStart(u8, line, " \t");
    const roles = [path_keys.len]layout.FileRole{ .vmlinuz, .initramfs };
    const value, const role = for (path_keys, roles) |key, role| {
        if (std.ascii.startsWithIgnoreCase(option, key)) break .{ option[key.len..], role };
    } else return null;
    const rest = std.mem.cutPrefix(u8, std.mem.trimStart(u8, value, " \t"), store_prefix) orelse return null;
    if (rest.len < store.name_len or !store.isStoreName(rest[0..store.name_len])) return null;
    const after = rest[store.name_len..];
    if (after.len > 0 and std.mem.findScalar(u8, "# \t\r", after[0]) == null) return null;
    return .{ .name = rest[0..store.name_len], .role = role, .after = after };
}

fn storeName(line: []const u8) ?[]const u8 {
    return (storePath(line) orelse return null).name;
}

fn k(comptime version: []const u8, comptime with_initramfs: bool) layout.Kernel {
    return .{
        .version = version,
        .vmlinuz = .{ .name = "vmlinuz-" ++ version, .size = 1 },
        .initramfs = if (with_initramfs) .{ .name = "initramfs-" ++ version ++ ".img", .size = 1 } else null,
    };
}

fn expectRendered(expected: []const u8, kernel_list: []const layout.Kernel) !void {
    try expectRenderedWith(expected, kernel_list, null);
}

fn expectRenderedWith(expected: []const u8, kernel_list: []const layout.Kernel, digests: ?[]const KernelDigests) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try renderEntries(&out.writer, "Linux", "CMDLINE", kernel_list, digests);
    try testing.expectEqualStrings(expected, out.written());
}

test "one kernel" {
    try expectRendered(
        "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
            "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n",
        &.{k("6.18.67_1", true)},
    );
}

test "other kernels go into a directory, no initramfs means no module_path" {
    try expectRendered(
        "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
            "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n" ++
            "/Linux (other kernels)\n//6.18.66_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.66_1\n" ++
            "    cmdline: ${CMDLINE}\n",
        &.{ k("6.18.67_1", true), k("6.18.66_1", false) },
    );
}

test "kernels named after their package" {
    const linux: layout.Kernel = .{
        .version = "6.18.3-arch1-1",
        .vmlinuz = .{ .name = "vmlinuz-linux", .size = 1 },
        .initramfs = .{ .name = "initramfs-linux.img", .size = 1 },
        .package = "linux",
    };
    const lts: layout.Kernel = .{
        .version = "6.12.60-1-lts",
        .vmlinuz = .{ .name = "vmlinuz-linux-lts", .size = 1 },
        .initramfs = .{ .name = "initramfs-linux-lts.img", .size = 1 },
        .package = "linux-lts",
    };
    try expectRendered(
        "/Linux\n    comment: kernel 6.18.3-arch1-1 (linux)\n    protocol: linux\n    path: boot():/vmlinuz-linux\n" ++
            "    module_path: boot():/initramfs-linux.img\n    cmdline: ${CMDLINE}\n" ++
            "/Linux (other kernels)\n//linux-lts\n    comment: kernel 6.12.60-1-lts\n    protocol: linux\n" ++
            "    path: boot():/vmlinuz-linux-lts\n    module_path: boot():/initramfs-linux-lts.img\n    cmdline: ${CMDLINE}\n",
        &.{ linux, lts },
    );
}

fn hex(comptime c: u8) record.Digest {
    return @splat(c);
}

test "with digests the entries boot store copies with hashes" {
    const a = hex('a');
    const b = hex('b');
    const c = hex('c');
    try expectRenderedWith(
        "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n" ++
            "    path: boot():/limen/store/" ++ a[0..32] ++ "#" ++ a ++ "\n" ++
            "    module_path: boot():/limen/store/" ++ b[0..32] ++ "#" ++ b ++ "\n    cmdline: ${CMDLINE}\n" ++
            "/Linux (other kernels)\n//6.18.66_1\n    protocol: linux\n" ++
            "    path: boot():/limen/store/" ++ c[0..32] ++ "#" ++ c ++ "\n    cmdline: ${CMDLINE}\n",
        &.{ k("6.18.67_1", true), k("6.18.66_1", false) },
        &.{ .{ .vmlinuz = a, .initramfs = b }, .{ .vmlinuz = c, .initramfs = null } },
    );
}

test "the store names of a block, each once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = hex('a');
    const b = hex('1');
    const block = "# BEGIN limen kernels\n/Linux\n    protocol: linux\n" ++
        "    path: boot():/limen/store/" ++ a[0..32] ++ "#" ++ a ++ "\n" ++
        "    module_path: boot():/limen/store/" ++ b[0..32] ++ "#" ++ b ++ "\r\n" ++
        "//other\n\tPATH:boot():/limen/store/" ++ a[0..32] ++ "\n" ++
        "    module_path: boot():/limen/store/" ++ b[0..32] ++ " \n" ++
        "# END limen kernels\n";
    const names = try storeNames(arena_state.allocator(), block);
    try testing.expectEqual(2, names.len);
    try testing.expectEqualStrings(a[0..32], names[0]);
    try testing.expectEqualStrings(b[0..32], names[1]);
}

test "a block with paths in the ESP root names no store file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = hex('a');
    const block = "# BEGIN limen kernels\n/Linux\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
        "    module_path: boot():/initramfs-6.18.67_1.img\n" ++
        "    comment: boot():/limen/store/" ++ a[0..32] ++ "\n" ++
        "    path: boot():/limen/store/" ++ a[0..31] ++ "\n" ++
        "    path: boot():/limen/store/" ++ a[0..32] ++ "a\n" ++
        "    path: boot():/limen/store/" ++ a[0..31] ++ "A\n" ++
        "    path: boot():/limen/records/" ++ a[0..32] ++ "\n" ++
        "# END limen kernels\n";
    try testing.expectEqual(0, (try storeNames(arena, block)).len);
}

test "the hashed copies of a block, each once with its role" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = hex('a');
    const b = hex('1');
    const c = hex('c');
    const block = "# BEGIN limen kernels\n/Linux\n    protocol: linux\n" ++
        "    path: boot():/limen/store/" ++ a[0..32] ++ "#" ++ a ++ "\n" ++
        "    MODULE_PATH:boot():/limen/store/" ++ b[0..32] ++ "#" ++ b ++ " \r\n" ++
        "//other\n    path: boot():/limen/store/" ++ a[0..32] ++ "#" ++ a ++ "\n" ++
        "    module_path: boot():/limen/store/" ++ c[0..32] ++ "\n" ++
        "    module_path: boot():/limen/store/" ++ c[0..32] ++ "#" ++ a ++ "\n" ++
        "    module_path: boot():/limen/store/" ++ c[0..32] ++ "#" ++ c[0..127] ++ "\n" ++
        "    module_path: boot():/limen/store/" ++ c[0..32] ++ "#" ++ c ++ "c\n" ++
        "# END limen kernels\n";
    const found = try hashedCopies(arena_state.allocator(), block);
    try testing.expectEqual(2, found.len);
    try testing.expectEqualStrings(a[0..32], found[0].name);
    try testing.expectEqualSlices(u8, &a, &found[0].digest);
    try testing.expectEqual(layout.FileRole.vmlinuz, found[0].role);
    try testing.expectEqualStrings(b[0..32], found[1].name);
    try testing.expectEqualSlices(u8, &b, &found[1].digest);
    try testing.expectEqual(layout.FileRole.initramfs, found[1].role);
}

test "fuzz: kernel block store names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzStoreNames, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

const fuzz_digests = [_]record.Digest{ hex('a'), hex('b'), hex('0'), hex('f') };

fn fuzzStoreNames(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A rendered block names exactly the copies of its kernels.
    var kernels: [3]layout.Kernel = undefined;
    var digests: [3]KernelDigests = undefined;
    const count = smith.valueRangeAtMost(u8, 1, kernels.len);
    for (kernels[0..count], digests[0..count], 0..) |*kernel, *digest, i| {
        const with_initramfs = smith.value(bool);
        kernel.* = .{
            .version = try std.fmt.allocPrint(arena, "6.18.{d}_1", .{i}),
            .vmlinuz = .{ .name = "vmlinuz", .size = 1 },
            .initramfs = if (with_initramfs) .{ .name = "initramfs", .size = 1 } else null,
        };
        digest.* = .{
            .vmlinuz = fuzz_digests[smith.index(fuzz_digests.len)],
            .initramfs = if (with_initramfs) fuzz_digests[smith.index(fuzz_digests.len)] else null,
        };
    }
    var rendered: std.Io.Writer.Allocating = .init(arena);
    try renderEntries(&rendered.writer, "Linux", "CMDLINE", kernels[0..count], digests[0..count]);
    const names = try storeNames(arena, rendered.written());
    // Each copy it names carries its hash, and the role of the first file it was rendered for.
    const copies = try hashedCopies(arena, rendered.written());
    try testing.expectEqual(names.len, copies.len);
    for (copies) |copy| {
        var rendered_as: ?layout.FileRole = null;
        for (digests[0..count]) |d| {
            if (rendered_as == null and std.mem.eql(u8, &d.vmlinuz, &copy.digest)) rendered_as = .vmlinuz;
            if (d.initramfs) |initramfs| if (rendered_as == null and std.mem.eql(u8, &initramfs, &copy.digest)) {
                rendered_as = .initramfs;
            };
        }
        try testing.expectEqual(rendered_as, copy.role);
        try testing.expectEqualStrings(copy.digest[0..store.name_len], copy.name);
    }
    for (&fuzz_digests) |*digest| {
        var named = false;
        for (digests[0..count]) |d| {
            if (std.mem.eql(u8, &d.vmlinuz, digest)) named = true;
            if (d.initramfs) |initramfs| if (std.mem.eql(u8, &initramfs, digest)) {
                named = true;
            };
        }
        var found = false;
        for (names) |name| {
            if (std.mem.eql(u8, name, digest[0..store.name_len])) found = true;
        }
        try testing.expectEqual(named, found);
    }

    // Any block gives distinct store names, each from a line of the block.
    var buf: [4096]u8 = undefined;
    const fragments = [_][]const u8{
        "    path: " ++ store_prefix ++ fuzz_digests[0][0..32] ++ "#" ++ fuzz_digests[0],
        "    module_path: " ++ store_prefix ++ fuzz_digests[1][0..32],
        "path:" ++ store_prefix,
        store_prefix ++ fuzz_digests[2][0..32],
        "    module_path: boot():/initramfs-6.18.67_1.img",
        "# BEGIN limen kernels",
        "MODULE_PATH: ",
    };
    const block = fuzz_support.lines(smith, &buf, &fragments);
    const any_names = try storeNames(arena, block);
    for (any_names, 0..) |name, i| {
        try testing.expect(store.isStoreName(name));
        try testing.expect(std.mem.find(u8, block, name) != null);
        for (any_names[i + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, name, other));
    }
    // Any block's hashed copies are among its store names, each named by the start of its hash.
    for (try hashedCopies(arena, block)) |copy| {
        try testing.expectEqualStrings(copy.digest[0..store.name_len], copy.name);
        var listed = false;
        for (any_names) |name| {
            if (std.mem.eql(u8, name, copy.name)) listed = true;
        }
        try testing.expect(listed);
    }
}
