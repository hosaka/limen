const std = @import("std");
const Io = std.Io;
const testing = std.testing;

/// Writes `items` with `fmt` as a list that reads "a, b and c".
pub fn write(w: *Io.Writer, items: anytype, comptime fmt: []const u8) Io.Writer.Error!void {
    for (items, 0..) |item, index| {
        try w.writeAll(separator(index, items.len));
        try w.print(fmt, .{item});
    }
}

/// What goes before item `index` of a list of `count` items that reads "a, b and c".
pub fn separator(index: usize, count: usize) []const u8 {
    if (index == 0) return "";
    return if (index == count - 1) " and " else ", ";
}

test "a list reads as one item, two joined by and, or a comma before the others" {
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    const cases = [_]struct { items: []const []const u8, expected: []const u8 }{
        .{ .items = &.{}, .expected = "" },
        .{ .items = &.{"a"}, .expected = "a" },
        .{ .items = &.{ "a", "b" }, .expected = "a and b" },
        .{ .items = &.{ "a", "b", "c" }, .expected = "a, b and c" },
    };
    for (cases) |c| {
        text.clearRetainingCapacity();
        try write(&text.writer, c.items, "{s}");
        try testing.expectEqualStrings(c.expected, text.written());
    }
    text.clearRetainingCapacity();
    try write(&text.writer, &[_]u32{ 3, 4, 5 }, "{d}");
    try testing.expectEqualStrings("3, 4 and 5", text.written());
}
