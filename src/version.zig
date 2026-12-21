const std = @import("std");
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");

const Run = struct { text: []const u8, is_digits: bool };

fn nextRun(s: []const u8) Run {
    const is_digits = std.ascii.isDigit(s[0]);
    var end: usize = 1;
    while (end < s.len and std.ascii.isDigit(s[end]) == is_digits) end += 1;
    return .{ .text = s[0..end], .is_digits = is_digits };
}

fn orderNumbers(a: []const u8, b: []const u8) std.math.Order {
    const x = std.mem.trimStart(u8, a, "0");
    const y = std.mem.trimStart(u8, b, "0");
    if (x.len != y.len) return std.math.order(x.len, y.len);
    return std.mem.order(u8, x, y);
}

pub fn order(a: []const u8, b: []const u8) std.math.Order {
    var rest_a = a;
    var rest_b = b;
    while (rest_a.len > 0 and rest_b.len > 0) {
        const run_a = nextRun(rest_a);
        const run_b = nextRun(rest_b);
        const result = if (run_a.is_digits and run_b.is_digits)
            orderNumbers(run_a.text, run_b.text)
        else
            std.mem.order(u8, run_a.text, run_b.text);
        if (result != .eq) return result;
        rest_a = rest_a[run_a.text.len..];
        rest_b = rest_b[run_b.text.len..];
    }
    if (rest_a.len != rest_b.len) return std.math.order(rest_a.len, rest_b.len);
    // Runs that differ only in leading zeros compare equal above; the bytes decide so the order stays total.
    return std.mem.order(u8, a, b);
}

test "order matches sort -V" {
    try testing.expectEqual(std.math.Order.lt, order("6.18.9_1", "6.18.10_1"));
    try testing.expectEqual(std.math.Order.lt, order("6.18.67_1", "6.18.67_2"));
    try testing.expectEqual(std.math.Order.lt, order("6.12.60_1", "6.18.1_1"));
    try testing.expectEqual(std.math.Order.lt, order("6.18", "6.18.1"));
    try testing.expectEqual(std.math.Order.eq, order("6.18.67_1", "6.18.67_1"));
    try testing.expectEqual(std.math.Order.lt, order("1.99999999999999999999999", "1.100000000000000000000000"));
    try testing.expectEqual(std.math.Order.lt, order("6.018_1", "6.18_1"));
}

test "fuzz: the version order is a total order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzOrder, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

const fragments = [_][]const u8{
    "0", "00", "01", "1", "9", "10", "018", "18", "6", "67", ".", "-", "_", "rc", "arch", "lts", "zen", "a", "~",
};

fn drawVersion(smith: *testing.Smith, buf: []u8) []const u8 {
    var len: usize = 0;
    const pieces = smith.valueRangeAtMost(u8, 0, 6);
    for (0..pieces) |_| {
        var random: [4]u8 = undefined;
        const piece: []const u8 = if (smith.valueRangeAtMost(u8, 0, fragments.len) < fragments.len)
            fragments[smith.valueRangeAtMost(u8, 0, fragments.len - 1)]
        else blk: {
            const random_piece = random[0..smith.valueRangeAtMost(u8, 1, 4)];
            smith.bytes(random_piece);
            break :blk random_piece;
        };
        if (len + piece.len > buf.len) break;
        @memcpy(buf[len..][0..piece.len], piece);
        len += piece.len;
    }
    return buf[0..len];
}

fn fuzzOrder(_: void, smith: *testing.Smith) anyerror!void {
    var bufs: [3][32]u8 = undefined;
    var versions: [3][]const u8 = undefined;
    for (&versions, &bufs) |*version, *buf| version.* = drawVersion(smith, buf);

    for (versions) |x| for (versions) |y| {
        try testing.expectEqual(order(x, y), order(y, x).invert());
        try testing.expectEqual(std.mem.eql(u8, x, y), order(x, y) == .eq);
        for (versions) |z| {
            if (order(x, y) != .gt and order(y, z) != .gt) try testing.expect(order(x, z) != .gt);
        }
    };
}
