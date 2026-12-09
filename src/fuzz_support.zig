const std = @import("std");
const testing = std.testing;
const Dir = std.Io.Dir;
const build_options = @import("build_options");

pub fn corpusName(comptime file: []const u8) []const u8 {
    return comptime std.mem.cutSuffix(u8, file, ".zig") orelse file;
}

pub fn corpus(arena: std.mem.Allocator, comptime src: std.builtin.SourceLocation) ![]const []const u8 {
    return corpusIn(arena, build_options.fuzz_corpus_dir ++ "/" ++ comptime corpusName(src.file));
}

pub fn corpusIn(arena: std.mem.Allocator, dir_path: []const u8) ![]const []const u8 {
    var dir = Dir.cwd().openDir(testing.io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(testing.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        if (entry.kind == .file) try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, nameLessThan);
    const inputs = try arena.alloc([]const u8, names.items.len);
    for (names.items, inputs) |name, *input| {
        input.* = try dir.readFileAlloc(testing.io, name, arena, .unlimited);
    }
    return inputs;
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "a fuzz test's saved inputs are found by its file" {
    try testing.expectEqualStrings("record", corpusName("record.zig"));
    try testing.expectEqualStrings("layout/versioned", corpusName("layout/versioned.zig"));
}

test "saved inputs are read sorted by name, directories skipped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "b", .data = "2" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "1" });
    try tmp.dir.createDirPath(testing.io, "c");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const inputs = try corpusIn(arena, path);
    try testing.expectEqual(@as(usize, 2), inputs.len);
    try testing.expectEqualStrings("1", inputs[0]);
    try testing.expectEqualStrings("2", inputs[1]);
}

test "a missing corpus directory gives no inputs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buf);
    const missing = try std.fmt.allocPrint(arena_state.allocator(), "{s}/none", .{buf[0..len]});
    try testing.expectEqual(@as(usize, 0), (try corpusIn(arena_state.allocator(), missing)).len);
}
