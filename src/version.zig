const std = @import("std");
const testing = std.testing;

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
