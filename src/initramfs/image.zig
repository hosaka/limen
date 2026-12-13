const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const flate = std.compress.flate;
const zstd = std.compress.zstd;
const testing = std.testing;
const test_support = @import("../test_support.zig");
const fuzz_support = @import("../fuzz_support.zig");

pub const unit_path = "usr/lib/systemd/system/systemd-volatile-root.service";
const overlay_module = "kernel/fs/overlayfs/overlay.ko";
const module_suffixes = [_][]const u8{ "", ".gz", ".xz", ".zst" };

pub const Found = struct { volatile_root_unit: bool = false, overlay_module: bool = false };
pub const Scan = union(enum) { found: Found, unsupported: []const u8, malformed };

const newc_magic_len = 6;
const newc_header_len = 110;
const file_size_field = 6;
const name_size_field = 11;
const trailer = "TRAILER!!!";
const max_name_len = 4096;
const max_zstd_window = 64 * 1024 * 1024;
/// Magic, frame header descriptor, window descriptor, dictionary ID and frame content size, each at its largest.
const max_zstd_header_len = 4 + 1 + 1 + 4 + 8;

const Compression = enum { gzip, zstd, xz, lz4, lzma, bzip2, lzop };
const magics = [_]struct { compression: Compression, magic: []const u8 }{
    .{ .compression = .gzip, .magic = "\x1f\x8b" },
    .{ .compression = .zstd, .magic = "\x28\xb5\x2f\xfd" },
    .{ .compression = .xz, .magic = "\xfd7zXZ\x00" },
    .{ .compression = .lz4, .magic = "\x02\x21\x4c\x18" },
    .{ .compression = .lzma, .magic = "\x5d\x00\x00" },
    .{ .compression = .bzip2, .magic = "BZh" },
    .{ .compression = .lzop, .magic = "\x89LZO" },
};

const Error = error{ ReadFailed, OutOfMemory, EndOfStream, Malformed };

pub const min_reader_buffer_len = 2048;

/// Looks for the files of systemd's volatile root in an initramfs image: newc archives, the first ones usually
/// uncompressed, then one compressed part. `reader` needs a buffer of at least `min_reader_buffer_len`, which the
/// zstd decoder peeks.
pub fn scan(arena: Allocator, reader: *Reader, kernel_version: []const u8) error{ ReadFailed, OutOfMemory }!Scan {
    var walk: Walk = .{ .kernel_version = kernel_version };
    return walk.image(arena, reader) catch |err| switch (err) {
        error.ReadFailed, error.OutOfMemory => |e| return e,
        error.EndOfStream, error.Malformed => .malformed,
    };
}

/// True when `modules.builtin` lists the overlay module, which the kernel then has without a module file.
pub fn builtinHasOverlay(modules_builtin: []const u8) bool {
    var lines = std.mem.splitScalar(u8, modules_builtin, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, overlay_module)) return true;
    }
    return false;
}

const Walk = struct {
    kernel_version: []const u8,
    found: Found = .{},

    fn complete(walk: Walk) bool {
        return walk.found.volatile_root_unit and walk.found.overlay_module;
    }

    fn image(walk: *Walk, arena: Allocator, r: *Reader) Error!Scan {
        while (!walk.complete() and try skipPadding(r, null)) {
            const head = try peekUpTo(r, max_zstd_header_len);
            if (isNewc(head)) {
                try walk.archive(r);
                continue;
            }
            const compression = compressionOf(head) orelse return error.Malformed;
            switch (compression) {
                .gzip => {
                    var gzip: flate.Decompress = .init(r, .gzip, try arena.alloc(u8, flate.max_window_len));
                    walk.archives(&gzip.reader, null) catch |err| return decompressError(err, gzip.err);
                },
                .zstd => {
                    const window = zstdWindow(head) orelse return error.Malformed;
                    if (window > max_zstd_window) return .{ .unsupported = "zstd with a window over 64 MiB" };
                    const window_len: u32 = @intCast(window);
                    const buffer = try arena.alloc(u8, window_len + zstd.block_size_max);
                    var frame: zstd.Decompress = .init(r, buffer, .{ .window_len = window_len });
                    walk.zstdFrame(&frame) catch |err| return decompressError(err, frame.err);
                },
                // std's xz decoder buffers each whole block with no size limit, which a hostile image could exploit.
                .xz, .lz4, .lzma, .bzip2, .lzop => return .{ .unsupported = @tagName(compression) },
            }
            // The main archive is the first compressed part, so what follows it is left unread.
            break;
        }
        return .{ .found = walk.found };
    }

    /// The decoder is at `new_frame` before its first block as well as after its last, so the walk starts with one
    /// block decoded.
    fn zstdFrame(walk: *Walk, frame: *zstd.Decompress) Error!void {
        try frame.reader.fillMore();
        try walk.archives(&frame.reader, frame);
    }

    /// A decompressed stream holds archives but no further compressed parts.
    fn archives(walk: *Walk, r: *Reader, zstd_frame: ?*const zstd.Decompress) Error!void {
        while (!walk.complete() and try skipPadding(r, zstd_frame)) {
            if (!isNewc(try peekUpTo(r, newc_magic_len))) return error.Malformed;
            try walk.archive(r);
        }
    }

    /// Reads one archive to its trailer, or to the member that completes the find.
    fn archive(walk: *Walk, r: *Reader) Error!void {
        while (true) {
            var header: [newc_header_len]u8 = undefined;
            try r.readSliceAll(&header);
            if (!isNewc(&header)) return error.Malformed;
            const file_size = try hexField(&header, file_size_field);
            const name_size = try hexField(&header, name_size_field);
            if (name_size == 0 or name_size > max_name_len + 1) return error.Malformed;
            var name_buf: [max_name_len + 1]u8 = undefined;
            try r.readSliceAll(name_buf[0..name_size]);
            const name = std.mem.cutSuffix(u8, name_buf[0..name_size], "\x00") orelse return error.Malformed;
            try r.discardAll(padding(newc_header_len + name_size));
            const data_len = @as(u64, file_size) + padding(file_size);
            if (std.mem.eql(u8, name, trailer)) return r.discardAll64(data_len);
            walk.record(name);
            if (walk.complete()) return;
            try r.discardAll64(data_len);
        }
    }

    fn record(walk: *Walk, name: []const u8) void {
        const in_lib = libRelative(name) orelse return;
        if (std.mem.eql(u8, in_lib, unit_path["usr/lib/".len..])) walk.found.volatile_root_unit = true;
        if (isOverlayModule(in_lib, walk.kernel_version)) walk.found.overlay_module = true;
    }
};

/// The rest of an archive path after `usr/lib/` or `lib/`. On a merged /usr, lib links to usr/lib, and an image
/// may hold its files under either.
fn libRelative(name: []const u8) ?[]const u8 {
    const path = std.mem.cutPrefix(u8, name, "./") orelse std.mem.cutPrefix(u8, name, "/") orelse name;
    return std.mem.cutPrefix(u8, std.mem.cutPrefix(u8, path, "usr/") orelse path, "lib/");
}

fn isOverlayModule(in_lib: []const u8, kernel_version: []const u8) bool {
    const in_modules = std.mem.cutPrefix(u8, in_lib, "modules/") orelse return false;
    const in_version = std.mem.cutPrefix(u8, in_modules, kernel_version) orelse return false;
    const suffix = std.mem.cutPrefix(u8, in_version, "/" ++ overlay_module) orelse return false;
    for (module_suffixes) |allowed| {
        if (std.mem.eql(u8, suffix, allowed)) return true;
    }
    return false;
}

fn isNewc(head: []const u8) bool {
    return std.mem.startsWith(u8, head, "070701") or std.mem.startsWith(u8, head, "070702");
}

fn compressionOf(head: []const u8) ?Compression {
    for (magics) |entry| {
        if (std.mem.startsWith(u8, head, entry.magic)) return entry.compression;
    }
    return null;
}

/// The window of a zstd frame from the frame header in `head`, which starts at the frame's magic.
fn zstdWindow(head: []const u8) ?u64 {
    var header: Reader = .fixed(head[4..]);
    const decoded = zstd.Decompress.Frame.Zstandard.Header.decode(&header) catch return null;
    return decoded.windowSize();
}

/// A decompressor reports its own failures as `ReadFailed` and keeps the cause, which is `ReadFailed` again when
/// its input failed.
fn decompressError(err: Error, cause: anytype) Error {
    const failed_inside = if (cause) |c| c != error.ReadFailed else false;
    return if (err == error.ReadFailed and failed_inside) error.Malformed else err;
}

/// Skips the NUL bytes that pad parts and archives. False at the end of the stream, or at the end of `zstd_frame`:
/// the zstd decoder would go on to the next frame, which the kernel unpacks as a part of its own.
fn skipPadding(r: *Reader, zstd_frame: ?*const zstd.Decompress) error{ReadFailed}!bool {
    while (true) {
        if (std.mem.findNone(u8, r.buffered(), "\x00")) |start| {
            r.toss(start);
            return true;
        }
        r.tossBuffered();
        if (zstd_frame) |frame| if (frame.state == .new_frame) return false;
        r.fillMore() catch |err| switch (err) {
            error.EndOfStream => return false,
            error.ReadFailed => |e| return e,
        };
    }
}

/// The next `n` bytes, or fewer at the end of the stream.
fn peekUpTo(r: *Reader, n: usize) error{ReadFailed}![]const u8 {
    return r.peek(n) catch |err| switch (err) {
        error.EndOfStream => r.buffered(),
        error.ReadFailed => |e| e,
    };
}

fn padding(len: usize) usize {
    return std.mem.alignForward(usize, len, 4) - len;
}

fn hexField(header: *const [newc_header_len]u8, index: usize) error{Malformed}!u32 {
    var value: u32 = 0;
    for (header[newc_magic_len + 8 * index ..][0..8]) |char| {
        value = (value << 4) | (std.fmt.charToDigit(char, 16) catch return error.Malformed);
    }
    return value;
}

const version = "7.3.8-arch1-1";
const module_path = "usr/lib/modules/" ++ version ++ "/kernel/fs/overlayfs/overlay.ko";

fn scanBytes(arena: Allocator, image: []const u8) !Scan {
    var reader: Reader = .fixed(image);
    return scan(arena, &reader, version);
}

fn scanParts(arena: Allocator, parts: []const test_support.ArchivePart) !Scan {
    return scanBytes(arena, try test_support.initramfsImage(arena, parts));
}

fn scanFound(unit: bool, module: bool) Scan {
    return .{ .found = .{ .volatile_root_unit = unit, .overlay_module = module } };
}

test "a zstd main archive after an uncompressed early archive has both members" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    try testing.expectEqualDeep(scanFound(true, true), try scanParts(state.allocator(), &.{
        .{ .compression = .none, .members = &.{ "kernel/", "kernel/x86/microcode/GenuineIntel.bin" } },
        .{ .compression = .zstd, .members = &.{ "usr/", unit_path, "usr/lib/modules/" ++ version ++ "/", module_path ++ ".zst" } },
    }));
}

test "gzip and plain archives are read" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectEqualDeep(scanFound(true, true), try scanParts(arena, &.{
        .{ .compression = .none, .members = &.{"kernel/x86/microcode/AuthenticAMD.bin"} },
        .{ .compression = .gzip, .members = &.{ unit_path, module_path ++ ".gz" } },
    }));
    try testing.expectEqualDeep(scanFound(true, true), try scanParts(arena, &.{
        .{ .compression = .none, .members = &.{unit_path} },
        .{ .compression = .none, .members = &.{module_path} },
    }));
    try testing.expectEqualDeep(scanFound(false, false), try scanParts(arena, &.{}));
}

test "archives over one compressed block are read to their last member" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var members: std.ArrayList([]const u8) = .empty;
    for (0..2000) |i| try members.append(arena, try std.fmt.allocPrint(arena, "usr/share/filler/{d}", .{i}));
    try members.appendSlice(arena, &.{ unit_path, module_path });
    for ([_]test_support.Compression{ .gzip, .zstd }) |compression| {
        const image = try test_support.initramfsImage(arena, &.{.{ .compression = compression, .members = members.items }});
        try testing.expect(image.len > 2 * std.compress.zstd.block_size_max);
        try testing.expectEqualDeep(scanFound(true, true), try scanBytes(arena, image));
    }
}

test "names with ./ or lib/ and compressed modules count" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const cases = [_]struct { members: []const []const u8, expected: Scan }{
        .{
            .members = &.{ "./" ++ unit_path, "lib/modules/" ++ version ++ "/kernel/fs/overlayfs/overlay.ko.xz" },
            .expected = scanFound(true, true),
        },
        .{
            .members = &.{ "/" ++ unit_path, "./lib/modules/" ++ version ++ "/kernel/fs/overlayfs/overlay.ko" },
            .expected = scanFound(true, true),
        },
        .{
            .members = &.{ "lib/systemd/system/systemd-volatile-root.service", module_path ++ ".zst" },
            .expected = scanFound(true, true),
        },
        .{
            .members = &.{ "etc/systemd/system/systemd-volatile-root.service", module_path ++ ".bz2" },
            .expected = scanFound(false, false),
        },
        .{
            .members = &.{ "usr/local/lib/systemd/system/systemd-volatile-root.service", "usr/" ++ module_path },
            .expected = scanFound(false, false),
        },
    };
    for (cases) |case| {
        try testing.expectEqualDeep(case.expected, try scanParts(arena, &.{.{ .compression = .zstd, .members = case.members }}));
    }
}

test "the module of another kernel version does not count" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    try testing.expectEqualDeep(scanFound(true, false), try scanParts(state.allocator(), &.{.{ .compression = .gzip, .members = &.{
        unit_path,
        "usr/lib/modules/7.3.7-arch1-1/kernel/fs/overlayfs/overlay.ko.zst",
        "usr/lib/modules/" ++ version ++ "0/kernel/fs/overlayfs/overlay.ko.zst",
    } }}));
}

test "lz4 is unsupported by name, junk is malformed" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectEqualDeep(Scan{ .unsupported = "lz4" }, try scanParts(arena, &.{
        .{ .compression = .none, .members = &.{"kernel/x86/microcode/GenuineIntel.bin"} },
        .{ .compression = .lz4, .members = &.{ unit_path, module_path } },
    }));
    const unsupported = [_]struct { bytes: []const u8, name: []const u8 }{
        .{ .bytes = "\xfd7zXZ\x00\x00\x01", .name = "xz" },
        .{ .bytes = "\x5d\x00\x00\x80\x00", .name = "lzma" },
        .{ .bytes = "BZh91AY&SY", .name = "bzip2" },
        .{ .bytes = "\x89LZO\x00\x0d\x0a\x1a\x0a", .name = "lzop" },
    };
    for (unsupported) |part| try testing.expectEqualDeep(Scan{ .unsupported = part.name }, try scanBytes(arena, part.bytes));

    try testing.expectEqualDeep(Scan.malformed, try scanBytes(arena, "hello"));
    const archive = try test_support.initramfsImage(arena, &.{.{ .compression = .none, .members = &.{unit_path} }});
    try testing.expectEqualDeep(Scan.malformed, try scanBytes(arena, archive[0..50]));
    try testing.expectEqualDeep(Scan.malformed, try scanBytes(arena, "\x1f\x8b\x08\x00"));
}

test "NUL padding between parts is skipped" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const early = try test_support.initramfsImage(arena, &.{.{ .compression = .none, .members = &.{unit_path} }});
    const main = try test_support.initramfsImage(arena, &.{.{ .compression = .zstd, .members = &.{module_path} }});
    const image = try std.mem.concat(arena, u8, &.{ &@as([512]u8, @splat(0)), early, "\x00\x00\x00", main, &@as([7]u8, @splat(0)) });
    try testing.expectEqualDeep(scanFound(true, true), try scanBytes(arena, image));
}

test "a reader with the smallest buffer finds what a fixed reader finds" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var filler: std.ArrayList([]const u8) = .empty;
    for (0..100) |i| try filler.append(arena, try std.fmt.allocPrint(arena, "usr/share/filler/{d}", .{i}));
    const main_members = try std.mem.concat(arena, []const u8, &.{ filler.items, &.{ unit_path, module_path } });
    const early = try test_support.initramfsImage(arena, &.{.{ .compression = .none, .members = filler.items }});
    const nuls: [min_reader_buffer_len + 1000]u8 = @splat(0);

    for ([_]test_support.Compression{ .none, .gzip, .zstd }) |compression| {
        const main = try test_support.initramfsImage(arena, &.{.{ .compression = compression, .members = main_members }});
        // The padding is at least a buffer long, so skipping it refills the buffer. Reads of 7 bytes split every
        // part's head, and each further NUL moves the head one byte against them.
        for (min_reader_buffer_len..min_reader_buffer_len + 7) |padding_len| {
            const image = try std.mem.concat(arena, u8, &.{ early, nuls[0..padding_len], main, &nuls });
            const cut = image[0 .. early.len + padding_len + main.len / 2];
            try testing.expectEqualDeep(scanFound(true, true), try scanBytes(arena, image));
            for ([_][]const u8{ image, cut }) |bytes| {
                for ([_]std.Io.Limit{ .unlimited, .limited(7) }) |read_len| {
                    var buffer: [min_reader_buffer_len]u8 = undefined;
                    var reader: testing.Reader = .init(&buffer, &.{.{ .buffer = bytes }});
                    reader.artificial_limit = read_len;
                    try testing.expectEqualDeep(try scanBytes(arena, bytes), try scan(arena, &reader.interface, version));
                }
            }
        }
    }
}

test "the first compressed part ends the walk" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_]test_support.Compression{ .gzip, .zstd }) |compression| {
        try testing.expectEqualDeep(scanFound(false, false), try scanParts(arena, &.{
            .{ .compression = compression, .members = &.{} },
            .{ .compression = .zstd, .members = &.{ unit_path, module_path } },
        }));
        try testing.expectEqualDeep(scanFound(true, false), try scanParts(arena, &.{
            .{ .compression = compression, .members = &.{unit_path} },
            .{ .compression = .none, .members = &.{module_path} },
        }));
    }
}

test "the walk stops once both files are found" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const found = try test_support.initramfsImage(arena, &.{.{ .compression = .none, .members = &.{ unit_path, module_path } }});
    try testing.expectEqualDeep(scanFound(true, true), try scanBytes(arena, try std.mem.concat(arena, u8, &.{ found, "hello" })));
}

test "a name over 4096 bytes is malformed" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const longest: [4096]u8 = @splat('a');
    try testing.expectEqualDeep(scanFound(true, false), try scanParts(arena, &.{.{ .compression = .zstd, .members = &.{ &longest, unit_path } }}));
    const too_long: [4097]u8 = @splat('a');
    try testing.expectEqualDeep(Scan.malformed, try scanParts(arena, &.{.{ .compression = .zstd, .members = &.{ &too_long, unit_path } }}));
}

test "a zstd window over 64 MiB is unsupported" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    // No Single_Segment, so a window descriptor follows: exponent 16 and mantissa 1 make 64 MiB plus an eighth.
    const frame = "\x28\xb5\x2f\xfd" ++ "\x00" ++ "\x81";
    try testing.expectEqualDeep(Scan{ .unsupported = "zstd with a window over 64 MiB" }, try scanBytes(state.allocator(), frame));
}

test "overlay is builtin when modules.builtin lists it" {
    try testing.expect(builtinHasOverlay("kernel/fs/ext4/ext4.ko\nkernel/fs/overlayfs/overlay.ko\n"));
    try testing.expect(builtinHasOverlay("kernel/fs/overlayfs/overlay.ko"));
    try testing.expect(!builtinHasOverlay("kernel/fs/ext4/ext4.ko\n"));
    try testing.expect(!builtinHasOverlay("kernel/fs/overlayfs/overlay.ko.zst\nxkernel/fs/overlayfs/overlay.ko\n"));
    try testing.expect(!builtinHasOverlay(""));
}

test "fuzz: initramfs walk" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    try testing.fuzz({}, fuzzScan, .{ .corpus = try fuzz_support.corpus(state.allocator(), @src()) });
}

const FuzzMember = struct { name: []const u8, unit: bool = false, module: bool = false };
const fuzz_members = [_]FuzzMember{
    .{ .name = unit_path, .unit = true },
    .{ .name = "./" ++ unit_path, .unit = true },
    .{ .name = "lib/systemd/system/systemd-volatile-root.service", .unit = true },
    .{ .name = "etc/systemd/system/systemd-volatile-root.service" },
    .{ .name = module_path, .module = true },
    .{ .name = "/" ++ module_path ++ ".zst", .module = true },
    .{ .name = "lib/modules/" ++ version ++ "/kernel/fs/overlayfs/overlay.ko.xz", .module = true },
    .{ .name = module_path ++ ".bz2" },
    .{ .name = "usr/lib/modules/" ++ version ++ "0/kernel/fs/overlayfs/overlay.ko" },
    .{ .name = "usr/lib/modules/" ++ version ++ "/" },
    .{ .name = "kernel/x86/microcode/GenuineIntel.bin" },
    .{ .name = "TRAILER!!!" },
};

fn fuzzScan(_: void, smith: *testing.Smith) anyerror!void {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const max_parts = 3;
    const max_members = 4;
    var parts: [max_parts]test_support.ArchivePart = undefined;
    var names: [max_parts][max_members][]const u8 = undefined;
    var random_names: [max_parts][max_members][32]u8 = undefined;
    const part_count = smith.index(max_parts + 1);
    for (0..part_count) |p| {
        const member_count = smith.index(max_members + 1);
        for (0..member_count) |m| {
            if (smith.value(bool)) {
                names[p][m] = fuzz_members[smith.index(fuzz_members.len)].name;
            } else {
                // Without a slash a drawn name is no path the walk looks for.
                const name = random_names[p][m][0..smith.slice(&random_names[p][m])];
                std.mem.replaceScalar(u8, name, '/', '-');
                names[p][m] = name;
            }
        }
        parts[p] = .{ .compression = smith.value(test_support.Compression), .members = names[p][0..member_count] };
    }
    var image = try test_support.initramfsImage(arena, parts[0..part_count]);

    const Mutation = enum { none, cut, insert, replace };
    const mutation = smith.value(Mutation);
    switch (mutation) {
        .none => {},
        .cut => image = image[0..smith.index(image.len + 1)],
        .insert => {
            const at = smith.index(image.len + 1);
            image = try std.mem.concat(arena, u8, &.{ image[0..at], &.{smith.value(u8)}, image[at..] });
        },
        .replace => if (image.len > 0) {
            image[smith.index(image.len)] = smith.value(u8);
        },
    }

    // A fixed reader cannot fail, so every image gives a result.
    const result = try scanBytes(arena, image);
    if (mutation == .none) try testing.expectEqualDeep(expectedScan(parts[0..part_count]), result);
}

fn expectedScan(parts: []const test_support.ArchivePart) Scan {
    var found: Found = .{};
    for (parts) |part| {
        if (found.volatile_root_unit and found.overlay_module) break;
        if (part.compression == .lz4) return .{ .unsupported = "lz4" };
        for (part.members) |name| {
            for (fuzz_members) |member| {
                if (!std.mem.eql(u8, name, member.name)) continue;
                found.volatile_root_unit = found.volatile_root_unit or member.unit;
                found.overlay_module = found.overlay_module or member.module;
            }
        }
        if (part.compression != .none) break;
    }
    return .{ .found = found };
}
