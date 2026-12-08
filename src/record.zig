const std = @import("std");
const testing = std.testing;

pub const digest_len = 128;
pub const Digest = [digest_len]u8;

pub const Record = struct {
    kernel: []const u8,
    vmlinuz: Digest,
    initramfs: Digest,
};

const version_line = "limen 1";

pub fn parse(text: []const u8) error{ UnknownFormat, Malformed }!Record {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const version = lines.next().?;
    if (!std.mem.eql(u8, version, version_line)) {
        const number = std.mem.cutPrefix(u8, version, "limen ") orelse return error.Malformed;
        if (isDecimal(number)) return error.UnknownFormat;
        return error.Malformed;
    }
    const kernel = try field(lines.next(), "kernel ");
    if (kernel.len == 0) return error.Malformed;
    const vmlinuz = try digest(try field(lines.next(), "vmlinuz "));
    const initramfs = try digest(try field(lines.next(), "initramfs "));
    // The last line must end with a newline and nothing may follow it.
    const tail = lines.next() orelse return error.Malformed;
    if (tail.len != 0 or lines.next() != null) return error.Malformed;
    return .{ .kernel = kernel, .vmlinuz = vmlinuz, .initramfs = initramfs };
}

fn isDecimal(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (c < '0' or c > '9') return false;
    return true;
}

fn field(line: ?[]const u8, prefix: []const u8) error{Malformed}![]const u8 {
    return std.mem.cutPrefix(u8, line orelse return error.Malformed, prefix) orelse error.Malformed;
}

fn digest(text: []const u8) error{Malformed}!Digest {
    if (text.len != digest_len) return error.Malformed;
    for (text) |c| {
        if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.Malformed;
    }
    return text[0..digest_len].*;
}

pub fn format(w: *std.Io.Writer, r: Record) std.Io.Writer.Error!void {
    try w.print("{s}\nkernel {s}\nvmlinuz {s}\ninitramfs {s}\n", .{ version_line, r.kernel, &r.vmlinuz, &r.initramfs });
}

const hex_a: [128]u8 = @splat('a');
const hex_b: [128]u8 = @splat('b');
const hex_0: [128]u8 = @splat('0');
const hex_upper: [128]u8 = @splat('A');
const hex_short: [127]u8 = @splat('a');

fn digestOf(c: u8) Digest {
    return @splat(c);
}

test "records round-trip" {
    const r: Record = .{ .kernel = "6.18.67_1", .vmlinuz = digestOf('a'), .initramfs = digestOf('0') };
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    try format(&buf.writer, r);
    const expected = "limen 1\nkernel 6.18.67_1\nvmlinuz " ++ hex_a ++ "\ninitramfs " ++ hex_0 ++ "\n";
    try testing.expectEqualStrings(expected, buf.written());
    const back = try parse(buf.written());
    try testing.expectEqualStrings(r.kernel, back.kernel);
    try testing.expectEqualSlices(u8, &r.vmlinuz, &back.vmlinuz);
    try testing.expectEqualSlices(u8, &r.initramfs, &back.initramfs);
}

test "records are strict" {
    const good = "limen 1\nkernel 6.1\nvmlinuz " ++ hex_a ++ "\ninitramfs " ++ hex_b ++ "\n";
    _ = try parse(good);
    try testing.expectError(error.UnknownFormat, parse("limen 2\nkernel 6.1\nvmlinuz " ++ hex_a ++ "\ninitramfs " ++ hex_b ++ "\n"));
    try testing.expectError(error.Malformed, parse("limen 1\nkernel 6.1\nvmlinuz " ++ hex_a ++ "\n"));
    try testing.expectError(error.Malformed, parse(good ++ "extra x\n"));
    try testing.expectError(error.Malformed, parse("limen 1\nkernel 6.1\nvmlinuz " ++ hex_upper ++ "\ninitramfs " ++ hex_b ++ "\n"));
    try testing.expectError(error.Malformed, parse("limen 1\nkernel 6.1\nvmlinuz " ++ hex_short ++ "\ninitramfs " ++ hex_b ++ "\n"));
    try testing.expectError(error.Malformed, parse("limen 1\r\nkernel 6.1\r\nvmlinuz " ++ hex_a ++ "\r\ninitramfs " ++ hex_b ++ "\r\n"));
    try testing.expectError(error.Malformed, parse("limen 1\nkernel \nvmlinuz " ++ hex_a ++ "\ninitramfs " ++ hex_b ++ "\n"));
    try testing.expectError(error.Malformed, parse("limen 1\nkernel 6.1\nvmlinuz " ++ hex_a ++ "\ninitramfs " ++ hex_b));
}
