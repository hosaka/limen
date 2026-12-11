const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const global_namespace = "8be4df61-93ca-11d2-aa0d-00e098032b8c";
pub const load_option_active: u32 = 0x1;
pub const load_option_category_mask: u32 = 0x1f00;

pub const BootEntry = struct {
    number: u16,
    attributes: u32,
    description: []const u8,
    description_decoded: bool,
    partition: ?[16]u8,
    file: ?[]const u8,
};

const attribute_bytes = 4;
const header_bytes = attribute_bytes + 4 + 2;
const node_header_bytes = 4;
const media_type = 4;
const end_type = 0x7f;
const hard_drive_subtype = 1;
const file_path_subtype = 4;
const hard_drive_node_bytes = 42;
const hard_drive_signature_offset = 24;
const hard_drive_signature_type_offset = 41;
const guid_signature_type = 2;

const Text = struct { utf8: []const u8, decoded: bool };

pub fn decodeVariable(arena: Allocator, number: u16, bytes: []const u8) Allocator.Error!?BootEntry {
    if (bytes.len < header_bytes) return null;
    const attributes = std.mem.readInt(u32, bytes[attribute_bytes..][0..4], .little);
    const list_length = std.mem.readInt(u16, bytes[attribute_bytes + 4 ..][0..2], .little);

    var description_end: usize = header_bytes;
    while (description_end + 2 <= bytes.len and std.mem.readInt(u16, bytes[description_end..][0..2], .little) != 0) {
        description_end += 2;
    }
    if (description_end + 2 > bytes.len) return null;
    const list_start = description_end + 2;
    if (list_start + list_length > bytes.len) return null;

    const description = try decodeUtf16(arena, bytes[header_bytes..description_end]);
    var entry: BootEntry = .{
        .number = number,
        .attributes = attributes,
        .description = description.utf8,
        .description_decoded = description.decoded,
        .partition = null,
        .file = null,
    };

    const list = bytes[list_start..][0..list_length];
    var path: std.ArrayList(u8) = .empty;
    var offset: usize = 0;
    while (offset < list.len) {
        if (list.len - offset < node_header_bytes) return null;
        const node_type = list[offset];
        const subtype = list[offset + 1];
        const length = std.mem.readInt(u16, list[offset + 2 ..][0..2], .little);
        if (length < node_header_bytes or length > list.len - offset) return null;
        const node = list[offset..][0..length];
        offset += length;

        if (node_type == end_type and (subtype == 0xff or subtype == 0x01)) break;
        if (node_type != media_type) continue;
        switch (subtype) {
            hard_drive_subtype => {
                if (length != hard_drive_node_bytes) return null;
                if (node[hard_drive_signature_type_offset] == guid_signature_type) {
                    entry.partition = node[hard_drive_signature_offset..][0..16].*;
                }
            },
            file_path_subtype => {
                const payload = node[node_header_bytes..];
                if (payload.len % 2 != 0) return null;
                const part = try decodeUtf16(arena, untilNul(payload));
                if (!part.decoded or hasControlCharacter(part.utf8)) return null;
                if (path.items.len > 0) try path.append(arena, '\\');
                try path.appendSlice(arena, part.utf8);
            },
            else => {},
        }
    }
    entry.file = try normalizePath(arena, path.items);
    return entry;
}

pub fn decodeBootOrder(arena: Allocator, bytes: []const u8) Allocator.Error!?[]const u16 {
    if (bytes.len < attribute_bytes) return null;
    const data = bytes[attribute_bytes..];
    const order = try arena.alloc(u16, data.len / 2);
    for (order, 0..) |*number, index| number.* = std.mem.readInt(u16, data[index * 2 ..][0..2], .little);
    return order;
}

pub fn decodeBootCurrent(bytes: []const u8) ?u16 {
    if (bytes.len < attribute_bytes + 2) return null;
    return std.mem.readInt(u16, bytes[attribute_bytes..][0..2], .little);
}

pub fn formatGuid(buf: *[36]u8, guid: [16]u8) []const u8 {
    const first = std.mem.readInt(u32, guid[0..4], .little);
    const second = std.mem.readInt(u16, guid[4..6], .little);
    const third = std.mem.readInt(u16, guid[6..8], .little);
    return std.fmt.bufPrint(buf, "{x:0>8}-{x:0>4}-{x:0>4}-{x}-{x}", .{
        first,
        second,
        third,
        guid[8..10],
        guid[10..16],
    }) catch unreachable;
}

fn untilNul(utf16le: []const u8) []const u8 {
    var end: usize = 0;
    while (end + 2 <= utf16le.len and (utf16le[end] != 0 or utf16le[end + 1] != 0)) end += 2;
    return utf16le[0..end];
}

fn hasControlCharacter(text: []const u8) bool {
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return true;
    }
    return false;
}

fn decodeUtf16(arena: Allocator, utf16le: []const u8) Allocator.Error!Text {
    // Copying keeps the units aligned, and the iterator reads them back as little-endian.
    const units = try arena.alloc(u16, utf16le.len / 2);
    @memcpy(std.mem.sliceAsBytes(units), utf16le[0 .. units.len * 2]);
    var out: std.ArrayList(u8) = .empty;
    var decoded = true;
    var it = std.unicode.Utf16LeIterator.init(units);
    while (true) {
        const codepoint = it.nextCodepoint() catch {
            decoded = false;
            try out.appendSlice(arena, "\u{FFFD}");
            continue;
        } orelse break;
        var encoded: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(codepoint, &encoded) catch unreachable;
        try out.appendSlice(arena, encoded[0..length]);
    }
    return .{ .utf8 = out.items, .decoded = decoded };
}

fn normalizePath(arena: Allocator, joined: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '/');
    for (joined) |byte| {
        const char = if (byte == '\\') '/' else byte;
        if (char == '/' and out.getLast() == '/') continue;
        try out.append(arena, char);
    }
    return if (out.items.len == 1) null else out.items;
}

pub const acpi_node = [_]u8{ 2, 1, 12, 0, 0xd0, 0x41, 0x03, 0x0a, 0, 0, 0, 0 };
pub const pci_node = [_]u8{ 1, 1, 6, 0, 0, 0x1d };

pub fn testVariable(arena: Allocator, attributes: u32, description: []const u16, nodes: []const []const u8) ![]u8 {
    var path_list: std.ArrayList(u8) = .empty;
    for (nodes) |node| try path_list.appendSlice(arena, node);
    try path_list.appendSlice(arena, &.{ 0x7f, 0xff, 4, 0 });
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, &.{ 7, 0, 0, 0 });
    try appendInt(arena, &out, u32, attributes);
    try appendInt(arena, &out, u16, @intCast(path_list.items.len));
    for (description) |unit| try appendInt(arena, &out, u16, unit);
    try appendInt(arena, &out, u16, 0);
    try out.appendSlice(arena, path_list.items);
    return out.items;
}

pub fn hdNode(signature_type: u8, signature: [16]u8) [42]u8 {
    var node: [42]u8 = @splat(0);
    node[0..4].* = .{ 4, 1, 42, 0 };
    node[24..40].* = signature;
    node[41] = signature_type;
    return node;
}

pub fn fileNode(arena: Allocator, path: []const u8) ![]u8 {
    return fileNodeFromUnits(arena, try std.unicode.utf8ToUtf16LeAlloc(arena, path));
}

fn fileNodeFromUnits(arena: Allocator, units: []const u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, &.{ 4, 4 });
    try appendInt(arena, &out, u16, @intCast(4 + 2 * (units.len + 1)));
    for (units) |unit| try appendInt(arena, &out, u16, unit);
    try appendInt(arena, &out, u16, 0);
    return out.items;
}

fn appendInt(arena: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) Allocator.Error!void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(arena, &bytes);
}

const efivars_dir = @import("build_options").testdata_dir ++ "/efivars";

fn readFixture(arena: Allocator, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}-{s}", .{ efivars_dir, name, global_namespace });
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(4096));
}

fn expectGuid(expected: []const u8, guid: ?[16]u8) !void {
    var buf: [36]u8 = undefined;
    try testing.expectEqualStrings(expected, formatGuid(&buf, guid.?));
}

const guid_a: [16]u8 = .{ 0xa1, 0x7d, 0x72, 0xd0, 0xdf, 0xf3, 0x0e, 0x46, 0x90, 0x88, 0x1b, 0x7c, 0x57, 0x03, 0xaa, 0x49 };

fn decodeTest(arena: Allocator, description: []const u16, nodes: []const []const u8) !?BootEntry {
    return decodeVariable(arena, 5, try testVariable(arena, load_option_active, description, nodes));
}

test "decodes the target machine's firmware entries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const windows = (try decodeVariable(arena, 0, try readFixture(arena, "Boot0000"))).?;
    try testing.expectEqual(@as(u16, 0), windows.number);
    try testing.expectEqual(@as(u32, 1), windows.attributes);
    try testing.expectEqualStrings("Windows Boot Manager", windows.description);
    try testing.expect(windows.description_decoded);
    try expectGuid("d0727da1-f3df-460e-9088-1b7c5703aa49", windows.partition);
    try testing.expectEqualStrings("/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI", windows.file.?);

    const void_linux = (try decodeVariable(arena, 1, try readFixture(arena, "Boot0001"))).?;
    try testing.expectEqual(@as(usize, 10), void_linux.description.len);
    try testing.expect(std.mem.endsWith(u8, void_linux.description, " Linux"));
    try expectGuid("05c87760-04f2-416b-8425-ca9448338b20", void_linux.partition);
    try testing.expectEqualStrings("/EFI/limine/BOOTX64.EFI", void_linux.file.?);

    const devices = [_]struct { name: []const u8, number: u16, description: []const u8 }{
        .{ .name = "Boot0002", .number = 2, .description = "UEFI:CD/DVD Drive" },
        .{ .name = "Boot0003", .number = 3, .description = "UEFI:Removable Device" },
        .{ .name = "Boot0004", .number = 4, .description = "UEFI:Network Device" },
    };
    for (devices) |device| {
        const entry = (try decodeVariable(arena, device.number, try readFixture(arena, device.name))).?;
        try testing.expectEqualStrings(device.description, entry.description);
        try testing.expectEqual(@as(u32, 1), entry.attributes);
        try testing.expectEqual(@as(?[16]u8, null), entry.partition);
        try testing.expectEqual(@as(?[]const u8, null), entry.file);
    }

    try testing.expectEqualSlices(u16, &.{ 1, 0, 2, 3, 4 }, (try decodeBootOrder(arena, try readFixture(arena, "BootOrder"))).?);
    try testing.expectEqual(@as(?u16, 1), decodeBootCurrent(try readFixture(arena, "BootCurrent")));
}

test "a full hardware device path still gives the partition and the file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hd = hdNode(2, guid_a);
    const entry = (try decodeTest(arena, &.{ 'F', 'e' }, &.{ &acpi_node, &pci_node, &hd, try fileNode(arena, "\\EFI\\fedora\\shimx64.efi") })).?;
    try testing.expectEqual(@as(?[16]u8, guid_a), entry.partition);
    try testing.expectEqualStrings("/EFI/fedora/shimx64.efi", entry.file.?);
}

test "several File Path nodes join into one path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const split = (try decodeTest(arena, &.{'x'}, &.{ try fileNode(arena, "\\EFI\\fedora"), try fileNode(arena, "shimx64.efi") })).?;
    try testing.expectEqualStrings("/EFI/fedora/shimx64.efi", split.file.?);
    const slashes = (try decodeTest(arena, &.{'x'}, &.{ try fileNode(arena, "\\EFI\\"), try fileNode(arena, "\\x\\"), try fileNode(arena, "y.efi") })).?;
    try testing.expectEqualStrings("/EFI/x/y.efi", slashes.file.?);
}

test "an MBR partition has no partition GUID" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hd = hdNode(1, guid_a);
    const entry = (try decodeTest(arena, &.{'x'}, &.{ &hd, try fileNode(arena, "\\EFI\\BOOT\\BOOTX64.EFI") })).?;
    try testing.expectEqual(@as(?[16]u8, null), entry.partition);
    try testing.expectEqualStrings("/EFI/BOOT/BOOTX64.EFI", entry.file.?);
}

test "a description that is not UTF-16 is replaced and marked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const entry = (try decodeTest(arena_state.allocator(), &.{ 'W', 0xD800, 'i' }, &.{})).?;
    try testing.expectEqualStrings("W\u{FFFD}i", entry.description);
    try testing.expect(!entry.description_decoded);
}

test "malformed variables decode to nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const valid_hd = hdNode(2, guid_a);

    try testing.expectEqual(@as(?BootEntry, null), try decodeVariable(arena, 0, &.{ 7, 0, 0, 0, 1, 0, 0, 0, 0 }));

    const good = try testVariable(arena, load_option_active, &.{'x'}, &.{});
    const without_nul = try arena.dupe(u8, good[0..12]);
    std.mem.writeInt(u16, without_nul[8..10], 0, .little);
    try testing.expectEqual(@as(?BootEntry, null), try decodeVariable(arena, 0, without_nul));

    const past_end = try arena.dupe(u8, good);
    std.mem.writeInt(u16, past_end[8..10], 100, .little);
    try testing.expectEqual(@as(?BootEntry, null), try decodeVariable(arena, 0, past_end));

    var short_hd_node = valid_hd[0..20].*;
    short_hd_node[2] = 20;
    var node_len_2 = [_]u8{ 4, 1, 2, 0 };
    var node_past_list = [_]u8{ 4, 4, 40, 0, 'a', 0, 0, 0 };
    const odd_file = [_]u8{ 4, 4, 7, 0, 'a', 0, 0 };
    const control_file = try fileNode(arena, "\\EFI\\a\nb");
    const lone_surrogate_file = try fileNodeFromUnits(arena, &.{ '\\', 0xD800 });
    const bad_nodes = [_][]const u8{ &node_len_2, &node_past_list, &short_hd_node, &odd_file, control_file, lone_surrogate_file };
    for (bad_nodes) |node| {
        try testing.expectEqual(@as(?BootEntry, null), try decodeTest(arena, &.{'x'}, &.{node}));
    }
}

test "BootOrder ignores a trailing odd byte" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const odd = (try decodeBootOrder(arena, &.{ 7, 0, 0, 0, 1, 0, 0, 0, 5 })).?;
    try testing.expectEqualSlices(u16, &.{ 1, 0 }, odd);
    try testing.expectEqual(@as(?[]const u16, null), try decodeBootOrder(arena, &.{ 7, 0, 0 }));
    try testing.expectEqual(@as(?u16, null), decodeBootCurrent(&.{ 6, 0, 0, 0, 1 }));
}
