const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");
const record = @import("record.zig");
const store = @import("store.zig");

/// Relative to the ESP.
pub const path = "limen/rollback";
pub const max_entries = 16;

/// A kernel file a rollback replaced: `name` in the ESP root held the file whose digest is `digest`.
pub const Entry = struct { name: []const u8, digest: record.Digest };

const header = "limen rollback 1";
const entry_prefix = "replaced ";

/// The names point into `text`.
pub fn parse(arena: Allocator, text: []const u8) error{ Malformed, OutOfMemory }![]const Entry {
    const body = std.mem.cutSuffix(u8, text, "\n") orelse return error.Malformed;
    var lines = std.mem.splitScalar(u8, body, '\n');
    if (!std.mem.eql(u8, lines.first(), header)) return error.Malformed;
    var entries: std.ArrayList(Entry) = .empty;
    while (lines.next()) |line| {
        if (entries.items.len == max_entries) return error.Malformed;
        const fields = std.mem.cutPrefix(u8, line, entry_prefix) orelse return error.Malformed;
        const name, const digest_text = std.mem.cutScalar(u8, fields, ' ') orelse return error.Malformed;
        if (!isPlainName(name) or hasName(entries.items, name)) return error.Malformed;
        try entries.append(arena, .{ .name = name, .digest = try record.parseDigest(digest_text) });
    }
    return entries.items;
}

pub fn format(arena: Allocator, entries: []const Entry) Allocator.Error![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    text.writer.print("{s}\n", .{header}) catch return error.OutOfMemory;
    for (entries) |entry| text.writer.print("{s}{s} {s}\n", .{ entry_prefix, entry.name, &entry.digest }) catch return error.OutOfMemory;
    return text.written();
}

/// Whether an entry has the digest.
pub fn lists(entries: []const Entry, digest: *const record.Digest) bool {
    for (entries) |entry| {
        if (std.mem.eql(u8, &entry.digest, digest)) return true;
    }
    return false;
}

pub fn digests(arena: Allocator, entries: []const Entry) Allocator.Error![]const record.Digest {
    const result = try arena.alloc(record.Digest, entries.len);
    for (entries, result) |entry, *digest| digest.* = entry.digest;
    return result;
}

/// The store names of the entries' digests, which point into `entries`.
pub fn storeNames(arena: Allocator, entries: []const Entry) Allocator.Error![]const []const u8 {
    const names = try arena.alloc([]const u8, entries.len);
    for (entries, names) |*entry, *name| name.* = entry.digest[0..store.name_len];
    return names;
}

// The name of a file in the ESP root, which an undo writes to.
fn isPlainName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == 0 or std.ascii.isWhitespace(c)) return false;
    }
    return true;
}

fn hasName(entries: []const Entry, name: []const u8) bool {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

const digest_a: record.Digest = @splat('a');
const digest_b: record.Digest = @splat('b');
const digest_upper: record.Digest = @splat('A');

test "a marker round-trips" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = [_]Entry{
        .{ .name = "vmlinuz-linux", .digest = digest_a },
        .{ .name = "initramfs-linux.img", .digest = digest_b },
    };
    const text = try format(arena, &entries);
    try testing.expectEqualStrings(
        "limen rollback 1\nreplaced vmlinuz-linux " ++ digest_a ++ "\nreplaced initramfs-linux.img " ++ digest_b ++ "\n",
        text,
    );
    const back = try parse(arena, text);
    try testing.expectEqual(2, back.len);
    for (entries, back) |want, got| {
        try testing.expectEqualStrings(want.name, got.name);
        try testing.expectEqualSlices(u8, &want.digest, &got.digest);
    }
    try testing.expectEqual(0, (try parse(arena, "limen rollback 1\n")).len);
}

test "a marker with a bad header, a slash in a name, a short digest or a duplicate is malformed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line_a = "replaced vmlinuz-6.18.60_1 " ++ digest_a ++ "\n";
    const line_b = "replaced initramfs-6.18.60_1.img " ++ digest_b ++ "\n";
    _ = try parse(arena, header ++ "\n" ++ line_a ++ line_b);

    const malformed = [_][]const u8{
        "",
        header,
        "limen rollback 2\n" ++ line_a,
        "limen 1\n" ++ line_a,
        header ++ "\n" ++ line_a[0 .. line_a.len - 1],
        header ++ "\r\n" ++ line_a,
        header ++ "\n" ++ "replaced boot/vmlinuz-6.18.60_1 " ++ digest_a ++ "\n",
        header ++ "\n" ++ "replaced  " ++ digest_a ++ "\n",
        header ++ "\n" ++ "replaced vmlinuz 6.18 " ++ digest_a ++ "\n",
        header ++ "\n" ++ "replaced vmlinuz\t6.18 " ++ digest_a ++ "\n",
        header ++ "\n" ++ "replaced vmlinuz\x006.18 " ++ digest_a ++ "\n",
        header ++ "\n" ++ "replaced .. " ++ digest_a ++ "\n",
        header ++ "\n" ++ "replaced vmlinuz-6.18.60_1 " ++ digest_a[1..] ++ "\n",
        header ++ "\n" ++ "replaced vmlinuz-6.18.60_1 " ++ digest_upper ++ "\n",
        header ++ "\n" ++ "replaced vmlinuz-6.18.60_1\n",
        header ++ "\n" ++ "kept vmlinuz-6.18.60_1 " ++ digest_a ++ "\n",
        header ++ "\n" ++ line_a ++ "\n",
        header ++ "\n" ++ line_a ++ line_a,
        header ++ "\n" ++ line_a ++ "replaced vmlinuz-6.18.60_1 " ++ digest_b ++ "\n",
    };
    for (malformed) |text| try testing.expectError(error.Malformed, parse(arena, text));
}

test "a marker holds at most max_entries files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries: [max_entries + 1]Entry = undefined;
    for (&entries, 0..) |*entry, i| entry.* = .{ .name = try std.fmt.allocPrint(arena, "vmlinuz-{d}", .{i}), .digest = digest_a };
    try testing.expectEqual(max_entries, (try parse(arena, try format(arena, entries[0..max_entries]))).len);
    try testing.expectError(error.Malformed, parse(arena, try format(arena, &entries)));
}

test "fuzz: rollback marker" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzMarker, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzMarker(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: [2048]u8 = undefined;
    const text = fuzz_support.lines(smith, &buf, &.{
        header,
        "limen rollback 2",
        "replaced vmlinuz-linux " ++ digest_a,
        "replaced initramfs-linux.img " ++ digest_b,
        "replaced initramfs-linux.img " ++ digest_a,
        "replaced vmlinuz-linux",
        "replaced boot/vmlinuz-linux " ++ digest_a,
        "replaced  " ++ digest_b,
        "replaced",
        "",
    });
    const parsed = parse(arena, text) catch |err| switch (err) {
        error.Malformed => return,
        error.OutOfMemory => return err,
    };
    try testing.expect(parsed.len <= max_entries);
    const formatted = try format(arena, parsed);
    // The format has one spelling, so a marker that parses is already in it.
    try testing.expectEqualStrings(text, formatted);
    const again = try parse(arena, formatted);
    try testing.expectEqual(parsed.len, again.len);
    for (parsed, again) |first, second| {
        try testing.expectEqualStrings(first.name, second.name);
        try testing.expectEqualSlices(u8, &first.digest, &second.digest);
    }
}
