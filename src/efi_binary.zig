const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const test_support = @import("test_support.zig");
const fuzz_support = @import("fuzz_support.zig");
const store = @import("store.zig");
const record = @import("record.zig");

/// Limine reserves this string in its binaries for the config checksum, so it identifies them.
pub const marker = "++CONFIG_B2SUM_SIGNATURE++";

const pe_offset_at = 0x3C;
const signature = "PE\x00\x00";

/// The COFF machine type of a Limine EFI binary, or null for any other file.
pub fn limineMachine(bytes: []const u8) ?u16 {
    if (bytes.len < pe_offset_at + 4 or !std.mem.eql(u8, bytes[0..2], "MZ")) return null;
    const pe_at: usize = std.mem.readInt(u32, bytes[pe_offset_at..][0..4], .little);
    const end = std.math.add(usize, pe_at, signature.len + 2) catch return null;
    if (end > bytes.len or !std.mem.eql(u8, bytes[pe_at..][0..signature.len], signature)) return null;
    if (std.mem.find(u8, bytes, marker) == null) return null;
    return std.mem.readInt(u16, bytes[pe_at + signature.len ..][0..2], .little);
}

pub const slot_len = 128;

/// Offsets are those of the 128 bytes after the first marker.
pub const Slot = union(enum) {
    none,
    plain: usize,
    enrolled: usize,
    wider: struct { at: usize, enrolled: bool },
};

pub fn readSlot(bytes: []const u8) Slot {
    const marker_at = std.mem.find(u8, bytes, marker) orelse return .none;
    const at = marker_at + marker.len;
    if (at + slot_len > bytes.len) return .none;
    const enrolled = !std.mem.allEqual(u8, slotText(bytes, at), '0');
    if (at + slot_len < bytes.len and std.ascii.isHex(bytes[at + slot_len])) return .{ .wider = .{ .at = at, .enrolled = enrolled } };
    return if (enrolled) .{ .enrolled = at } else .{ .plain = at };
}

pub fn isEnrolled(slot: Slot) bool {
    return switch (slot) {
        .enrolled => true,
        .wider => |wider| wider.enrolled,
        .none, .plain => false,
    };
}

pub fn slotOffset(slot: Slot) ?usize {
    return switch (slot) {
        .none => null,
        .plain, .enrolled => |at| at,
        .wider => |wider| wider.at,
    };
}

pub fn slotText(bytes: []const u8, at: usize) *const [slot_len]u8 {
    return bytes[at..][0..slot_len];
}

pub fn withSlot(arena: Allocator, bytes: []const u8, at: usize, digest: *const record.Digest) Allocator.Error![]u8 {
    const written = try arena.dupe(u8, bytes);
    @memcpy(written[at..][0..slot_len], digest);
    return written;
}

pub const CertificateTable = struct { entry_at: usize, checksum_at: usize, offset: u32, size: u32 };

const checksum_field = 64;
const entry_len = 8;
const certificate_entry = 4;

/// The size is zero for an unsigned image. A signed image's table must follow its header and end inside the file, so
/// that cutting the file at it leaves the header whole.
pub fn certificateTable(bytes: []const u8) ?CertificateTable {
    if (bytes.len < pe_offset_at + 4 or !std.mem.eql(u8, bytes[0..2], "MZ")) return null;
    const pe_at: usize = std.mem.readInt(u32, bytes[pe_offset_at..][0..4], .little);
    const opt_size_at = std.math.add(usize, pe_at, 20) catch return null;
    const opt_at = opt_size_at + 4;
    if (opt_at > bytes.len or !std.mem.eql(u8, bytes[pe_at..][0..signature.len], signature)) return null;
    const opt_end = opt_at + std.mem.readInt(u16, bytes[opt_size_at..][0..2], .little);
    if (opt_end > bytes.len or opt_at + 2 > opt_end) return null;
    const directories_at: usize = switch (std.mem.readInt(u16, bytes[opt_at..][0..2], .little)) {
        0x10b => 96,
        0x20b => 112,
        else => return null,
    };
    const entry_at = opt_at + directories_at + certificate_entry * entry_len;
    const checksum_at = opt_at + checksum_field;
    if (entry_at + entry_len > opt_end or checksum_at + 4 > opt_end) return null;
    const offset = std.mem.readInt(u32, bytes[entry_at..][0..4], .little);
    const size = std.mem.readInt(u32, bytes[entry_at + 4 ..][0..4], .little);
    if (size != 0 and (offset < entry_at + entry_len or @as(usize, offset) + size > bytes.len)) return null;
    return .{ .entry_at = entry_at, .checksum_at = checksum_at, .offset = offset, .size = size };
}

pub fn isSigned(bytes: []const u8) bool {
    const table = certificateTable(bytes) orelse return false;
    return table.size != 0;
}

pub fn unsignedImage(arena: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    if (!isSigned(bytes)) return arena.dupe(u8, bytes);
    const table = certificateTable(bytes).?;
    const unsigned = try arena.dupe(u8, bytes[0..table.offset]);
    @memset(unsigned[table.entry_at..][0..entry_len], 0);
    return unsigned;
}

/// Signing pads the file to 8 bytes before the table, rewrites the checksum and fills entry 4, and nothing else.
pub fn sameIgnoringSignature(installed: []const u8, wanted: []const u8) bool {
    const table = certificateTable(wanted) orelse return std.mem.eql(u8, installed, wanted);
    const body = if (certificateTable(installed)) |own| installed[0..if (own.size != 0) own.offset else installed.len] else installed;
    if (body.len < wanted.len or body.len - wanted.len >= 8) return false;
    if (!std.mem.allEqual(u8, body[wanted.len..], 0)) return false;
    const skipped = [_]struct { at: usize, len: usize }{
        .{ .at = table.checksum_at, .len = 4 },
        .{ .at = table.entry_at, .len = entry_len },
    };
    var from: usize = 0;
    for (skipped) |skip| {
        if (!std.mem.eql(u8, body[from..skip.at], wanted[from..skip.at])) return false;
        from = skip.at + skip.len;
    }
    return std.mem.eql(u8, body[from..wanted.len], wanted[from..]);
}

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

test "a Limine binary gives its CPU type" {
    var state = testArena();
    defer state.deinit();
    const x64 = try test_support.peImage(state.allocator(), 0x8664, true, "v1");
    try testing.expectEqual(@as(?u16, 0x8664), limineMachine(x64));
    const aa64 = try test_support.peImage(state.allocator(), 0xaa64, true, "v1");
    try testing.expectEqual(@as(?u16, 0xaa64), limineMachine(aa64));
}

test "a PE image without the marker is not Limine" {
    var state = testArena();
    defer state.deinit();
    const shim = try test_support.peImage(state.allocator(), 0x8664, false, "shim");
    try testing.expect(limineMachine(shim) == null);
}

test "no CPU type without MZ or with the PE header outside the file" {
    var state = testArena();
    defer state.deinit();
    const image = try test_support.peImage(state.allocator(), 0x8664, true, "v1");

    try testing.expect(limineMachine(marker) == null);

    const swapped = try state.allocator().dupe(u8, image);
    @memcpy(swapped[0..2], "ZM");
    try testing.expect(limineMachine(swapped) == null);

    const far = try state.allocator().dupe(u8, image);
    std.mem.writeInt(u32, far[pe_offset_at..][0..4], 0xFFFF_FFF0, .little);
    try testing.expect(limineMachine(far) == null);

    try testing.expect(limineMachine(image[0..0x3B]) == null);
}

test "no CPU type when the machine field runs past the end" {
    var state = testArena();
    defer state.deinit();
    const image = try test_support.peImage(state.allocator(), 0x8664, true, "v1");
    for ([_][]const u8{ signature ++ "x", signature }) |tail| {
        const truncated = try std.mem.concat(state.allocator(), u8, &.{ image, tail });
        std.mem.writeInt(u32, truncated[pe_offset_at..][0..4], @intCast(image.len), .little);
        try testing.expect(limineMachine(truncated) == null);
    }
}

test "fuzz: Limine binary recognition" {
    var state = testArena();
    defer state.deinit();
    try testing.fuzz({}, fuzzLimineMachine, .{ .corpus = try fuzz_support.corpus(state.allocator(), @src()) });
}

fn fuzzLimineMachine(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [0x200]u8 = undefined;
    const len = smith.slice(&buf);
    if (len >= 0x80 and smith.value(bool)) {
        @memcpy(buf[0..2], "MZ");
        const pe_at = smith.valueRangeAtMost(u32, 0, @intCast(len));
        std.mem.writeInt(u32, buf[pe_offset_at..][0..4], pe_at, .little);
        if (pe_at + 4 <= len and smith.value(bool)) @memcpy(buf[pe_at..][0..signature.len], signature);
        if (smith.value(bool) and len >= 0x40 + marker.len) @memcpy(buf[len - marker.len ..][0..marker.len], marker);
    }
    const bytes = buf[0..len];
    const machine = limineMachine(bytes) orelse return;
    try testing.expectEqualStrings("MZ", bytes[0..2]);
    const pe_at: usize = std.mem.readInt(u32, bytes[pe_offset_at..][0..4], .little);
    try testing.expect(pe_at + 6 <= bytes.len);
    try testing.expectEqualStrings(signature, bytes[pe_at..][0..signature.len]);
    try testing.expect(std.mem.find(u8, bytes, marker) != null);
    try testing.expectEqual(std.mem.readInt(u16, bytes[pe_at + signature.len ..][0..2], .little), machine);
}

const conf = "conf\n";

fn build(state: *std.heap.ArenaAllocator, tag: []const u8, options: test_support.PeOptions) ![]u8 {
    return test_support.peImageWith(state.allocator(), 0x8664, tag, options);
}

fn slotAt(bytes: []const u8) usize {
    return std.mem.find(u8, bytes, marker).? + marker.len;
}

test "a plain Limine image has an unenrolled slot and no signature" {
    var state = testArena();
    defer state.deinit();
    const bytes = try build(&state, "v1", .{ .limine = true });
    try testing.expectEqual(Slot{ .plain = slotAt(bytes) }, readSlot(bytes));
    try testing.expect(!isSigned(bytes));
}

test "an enrolled slot holds the digest of the enrolled text" {
    var state = testArena();
    defer state.deinit();
    const bytes = try build(&state, "v1", .{ .limine = true, .slot = .{ .enrolled = conf } });
    const at = slotAt(bytes);
    try testing.expectEqual(Slot{ .enrolled = at }, readSlot(bytes));
    try testing.expectEqualStrings(&store.digestBytes(conf), slotText(bytes, at));
}

test "a hex digit after the slot makes it wider" {
    var state = testArena();
    defer state.deinit();
    const plain = try build(&state, "v1", .{ .limine = true, .slot = .wider_plain });
    try testing.expectEqual(Slot{ .wider = .{ .at = slotAt(plain), .enrolled = false } }, readSlot(plain));
    const enrolled = try build(&state, "v1", .{ .limine = true, .slot = .{ .wider_enrolled = conf } });
    try testing.expectEqual(Slot{ .wider = .{ .at = slotAt(enrolled), .enrolled = true } }, readSlot(enrolled));
}

test "a non-Limine image has no slot" {
    var state = testArena();
    defer state.deinit();
    const shim = try build(&state, "shim", .{ .limine = false });
    try testing.expectEqual(Slot.none, readSlot(shim));
}

test "withSlot changes only the 128 slot bytes" {
    var state = testArena();
    defer state.deinit();
    const bytes = try build(&state, "v1", .{ .limine = true });
    const at = slotAt(bytes);
    const digest = store.digestBytes(conf);
    const written = try withSlot(state.allocator(), bytes, at, &digest);
    try testing.expectEqual(bytes.len, written.len);
    try testing.expectEqualSlices(u8, bytes[0..at], written[0..at]);
    try testing.expectEqualStrings(&digest, written[at..][0..slot_len]);
    try testing.expectEqualSlices(u8, bytes[at + slot_len ..], written[at + slot_len ..]);
    try testing.expectEqual(Slot{ .enrolled = at }, readSlot(written));
}

test "a signed image has a certificate table" {
    var state = testArena();
    defer state.deinit();
    const bytes = try build(&state, "v1", .{ .limine = true });
    const signed = try test_support.fakeSign(state.allocator(), bytes);
    try testing.expect(isSigned(signed));
    const table = certificateTable(signed).?;
    try testing.expectEqual(std.mem.alignForward(usize, bytes.len, 8), table.offset);
    try testing.expectEqual(@as(u32, 8), table.size);
    try testing.expectEqualStrings("FAKESIG\x00", signed[table.offset..]);
    try testing.expectEqual(signed.len, table.offset + table.size);
}

test "no certificate table when entry 4 lies past the optional header or the table past the file" {
    var state = testArena();
    defer state.deinit();
    const signed = try build(&state, "v1", .{ .limine = true, .signed = true });
    const table = certificateTable(signed).?;

    const short = try state.allocator().dupe(u8, signed);
    std.mem.writeInt(u16, short[0x40 + 20 ..][0..2], @intCast(table.entry_at - 0x40 - 24 + 4), .little);
    try testing.expect(certificateTable(short) == null);
    try testing.expect(!isSigned(short));

    const past = try state.allocator().dupe(u8, signed);
    std.mem.writeInt(u32, past[table.entry_at + 4 ..][0..4], 9, .little);
    try testing.expect(certificateTable(past) == null);

    try testing.expect(certificateTable(signed[0 .. table.entry_at + 4]) == null);
    try testing.expect(certificateTable("MZ") == null);
}

test "unsignedImage drops the table and zeroes entry 4" {
    var state = testArena();
    defer state.deinit();
    const bytes = try build(&state, "v1", .{ .limine = true });
    const signed = try test_support.fakeSign(state.allocator(), bytes);
    const table = certificateTable(signed).?;
    const unsigned = try unsignedImage(state.allocator(), signed);

    const expected = try state.allocator().alloc(u8, std.mem.alignForward(usize, bytes.len, 8));
    @memset(expected, 0);
    @memcpy(expected[0..bytes.len], bytes);
    std.mem.writeInt(u32, expected[table.checksum_at..][0..4], 0xC0FFEE00, .little);
    try testing.expectEqualSlices(u8, expected, unsigned);
    try testing.expect(!isSigned(unsigned));

    const copy = try unsignedImage(state.allocator(), bytes);
    try testing.expectEqualSlices(u8, bytes, copy);
    try testing.expect(copy.ptr != bytes.ptr);
}

test "the comparison ignores signature, padding and checksum" {
    var state = testArena();
    defer state.deinit();
    const bytes = try build(&state, "v1", .{ .limine = true });
    const signed = try test_support.fakeSign(state.allocator(), bytes);
    try testing.expect(sameIgnoringSignature(signed, bytes));
    try testing.expect(sameIgnoringSignature(bytes, bytes));
    try testing.expect(!std.mem.eql(u8, signed, bytes));
}

test "the comparison sees a different package and a different slot" {
    var state = testArena();
    defer state.deinit();
    const old = try build(&state, "old", .{ .limine = true, .signed = true });
    const new = try build(&state, "new", .{ .limine = true });
    try testing.expect(!sameIgnoringSignature(old, new));

    const enrolled = try build(&state, "old", .{ .limine = true, .slot = .{ .enrolled = conf }, .signed = true });
    const other = try build(&state, "old", .{ .limine = true, .slot = .{ .enrolled = "other\n" } });
    const plain = try build(&state, "old", .{ .limine = true });
    try testing.expect(!sameIgnoringSignature(enrolled, other));
    try testing.expect(!sameIgnoringSignature(enrolled, plain));
}

test "the comparison keeps trailing bytes that are not padding" {
    var state = testArena();
    defer state.deinit();
    const bytes = try build(&state, "v1", .{ .limine = true });
    const longer = try std.mem.concat(state.allocator(), u8, &.{ bytes, "\x01" });
    try testing.expect(!sameIgnoringSignature(longer, bytes));
    try testing.expect(!sameIgnoringSignature(bytes, longer));
}

test "fuzz: slot and certificate table reading" {
    var state = testArena();
    defer state.deinit();
    try testing.fuzz({}, fuzzReading, .{ .corpus = try fuzz_support.corpus(state.allocator(), @src()) });
}

fn fuzzReading(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [0x200]u8 = undefined;
    const len = smith.slice(&buf);
    if (len >= 0x100 and smith.value(bool)) {
        @memcpy(buf[0..2], "MZ");
        const pe_at = smith.valueRangeAtMost(u32, 0x40, 0x80);
        std.mem.writeInt(u32, buf[pe_offset_at..][0..4], pe_at, .little);
        @memcpy(buf[pe_at..][0..signature.len], signature);
        std.mem.writeInt(u16, buf[pe_at + 20 ..][0..2], smith.valueRangeAtMost(u16, 0, 0x100), .little);
        const pe32 = smith.value(bool);
        std.mem.writeInt(u16, buf[pe_at + 24 ..][0..2], if (pe32) 0x10b else 0x20b, .little);
        if (smith.value(bool)) {
            const entry_at = pe_at + 24 + (if (pe32) @as(u32, 96) else 112) + 32;
            std.mem.writeInt(u32, buf[entry_at..][0..4], fuzzedTableField(smith, len), .little);
            std.mem.writeInt(u32, buf[entry_at + 4 ..][0..4], fuzzedTableField(smith, len), .little);
        }
    }
    if (len >= 0x1d0 and smith.value(bool)) {
        const at: usize = smith.valueRangeAtMost(u32, 0x100, @intCast(len - marker.len - slot_len - 1));
        @memcpy(buf[at..][0..marker.len], marker);
        const text = buf[at + marker.len ..][0 .. slot_len + 1];
        if (smith.value(bool)) @memset(text[0..slot_len], '0') else smith.bytes(text[0..slot_len]);
        text[slot_len] = if (smith.value(bool)) 0 else "09afAF"[smith.index(6)];
    }
    const bytes = buf[0..len];
    switch (readSlot(bytes)) {
        .none => {},
        .plain => |at| {
            try testing.expect(at + slot_len <= bytes.len);
            try testing.expect(std.mem.allEqual(u8, slotText(bytes, at), '0'));
        },
        .enrolled => |at| {
            try testing.expect(at + slot_len <= bytes.len);
            try testing.expect(!std.mem.allEqual(u8, slotText(bytes, at), '0'));
        },
        .wider => |wider| {
            try testing.expect(wider.at + slot_len < bytes.len);
            try testing.expect(std.ascii.isHex(bytes[wider.at + slot_len]));
            try testing.expectEqual(!std.mem.allEqual(u8, slotText(bytes, wider.at), '0'), wider.enrolled);
        },
    }
    if (certificateTable(bytes)) |table| {
        try testing.expect(table.entry_at + 8 <= bytes.len);
        try testing.expect(table.checksum_at + 4 <= bytes.len);
        try testing.expect(table.size == 0 or @as(usize, table.offset) + table.size <= bytes.len);
    }
    var state = testArena();
    defer state.deinit();
    const unsigned = try unsignedImage(state.allocator(), bytes);
    try testing.expect(unsigned.len <= bytes.len);
    try testing.expect(!isSigned(unsigned));
}

fn fuzzedTableField(smith: *testing.Smith, len: usize) u32 {
    return switch (smith.index(3)) {
        0 => smith.valueRangeAtMost(u32, 0, @intCast(len)),
        1 => 0xFFFF_FFFF - smith.valueRangeAtMost(u32, 0, 16),
        else => smith.value(u32),
    };
}

test "fuzz: signature-blind comparison" {
    var state = testArena();
    defer state.deinit();
    try testing.fuzz({}, fuzzComparison, .{ .corpus = try fuzz_support.corpus(state.allocator(), @src()) });
}

fn fuzzComparison(_: void, smith: *testing.Smith) anyerror!void {
    var state = testArena();
    defer state.deinit();
    var tag_buf: [32]u8 = undefined;
    const tag = tag_buf[0..smith.slice(&tag_buf)];
    var conf_buf: [32]u8 = undefined;
    const text = conf_buf[0..smith.slice(&conf_buf)];
    const slot: test_support.TestSlot = switch (smith.index(4)) {
        0 => .plain,
        1 => .{ .enrolled = text },
        2 => .wider_plain,
        else => .{ .wider_enrolled = text },
    };
    const built = try test_support.peImageWith(state.allocator(), smith.value(u16), tag, .{ .limine = smith.value(bool), .slot = slot });
    var extra_buf: [8]u8 = undefined;
    const extra = extra_buf[0..smith.slice(&extra_buf)];
    const wanted = try std.mem.concat(state.allocator(), u8, &.{ built, extra });
    const signed = try test_support.fakeSign(state.allocator(), wanted);
    try testing.expect(sameIgnoringSignature(signed, wanted));
    try testing.expect(sameIgnoringSignature(wanted, wanted));
}
