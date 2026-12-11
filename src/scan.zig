const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const fuzz_support = @import("fuzz_support.zig");
const mountinfo = @import("mountinfo.zig");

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
    file_decoded: bool,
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
        .file_decoded = true,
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
                const is_gpt = node[hard_drive_signature_type_offset] == guid_signature_type;
                entry.partition = if (is_gpt) node[hard_drive_signature_offset..][0..16].* else null;
            },
            file_path_subtype => {
                const payload = node[node_header_bytes..];
                if (payload.len % 2 != 0) return null;
                const part = try decodeUtf16(arena, untilNul(payload));
                entry.file_decoded = entry.file_decoded and part.decoded;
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

pub const Protocol = enum { efi, efi_boot_entry };

pub const Skip = enum { booted, inactive, not_boot, no_file };

pub fn skipReason(entry: BootEntry, boot_current: ?u16) ?Skip {
    if (boot_current == entry.number) return .booted;
    if (entry.attributes & load_option_active == 0) return .inactive;
    if (entry.attributes & load_option_category_mask != 0) return .not_boot;
    if (entry.file == null) return .no_file;
    return null;
}

pub fn skipText(skip: Skip) []const u8 {
    return switch (skip) {
        .booted => "this system booted through it",
        .inactive => "it is not active",
        .not_boot => "it is not a boot entry",
        .no_file => "it names no file",
    };
}

const windows_boot_manager = "/EFI/Microsoft/Boot/bootmgfw.efi";
const limine_value_limit = 4095;

pub fn isWindows(entry: BootEntry) bool {
    const file = entry.file orelse return false;
    return std.ascii.eqlIgnoreCase(file, windows_boot_manager);
}

// Limine takes the entry's name from the text after "entry:", where leading and trailing blanks are
// lost, "${" starts a macro and a value is cut after 4095 bytes.
pub fn nameable(entry: BootEntry) bool {
    if (!entry.description_decoded or entry.description.len == 0) return false;
    if (entry.description.len > limine_value_limit) return false;
    if (hasControlCharacter(entry.description)) return false;
    if (std.mem.indexOf(u8, entry.description, "${") != null) return false;
    return std.mem.trim(u8, entry.description, " \t").len == entry.description.len;
}

// Limine takes the path from the text after "path:", where "${" starts a macro and "#" a hash suffix.
fn readablePath(entry: BootEntry) bool {
    const file = entry.file orelse return false;
    if (!entry.file_decoded or hasControlCharacter(file)) return false;
    return std.mem.indexOf(u8, file, "${") == null and std.mem.indexOfScalar(u8, file, '#') == null;
}

pub const Note = enum { not_on_gpt, unreadable_path, not_nameable, neither };

pub const Decision = struct { protocol: ?Protocol, note: ?Note };

pub fn choose(entry: BootEntry, forced: ?Protocol) Decision {
    const wanted = forced orelse if (isWindows(entry)) Protocol.efi_boot_entry else Protocol.efi;
    const loadable = entry.partition != null and readablePath(entry);
    switch (wanted) {
        .efi => {
            if (loadable) return .{ .protocol = .efi, .note = null };
            if (!nameable(entry)) return .{ .protocol = null, .note = .neither };
            if (forced == null) return .{ .protocol = .efi_boot_entry, .note = null };
            return .{ .protocol = .efi_boot_entry, .note = if (entry.partition == null) .not_on_gpt else .unreadable_path };
        },
        .efi_boot_entry => {
            if (nameable(entry)) return .{ .protocol = .efi_boot_entry, .note = null };
            if (loadable) return .{ .protocol = .efi, .note = .not_nameable };
            return .{ .protocol = null, .note = .neither };
        },
    }
}

pub fn title(arena: Allocator, entry: BootEntry) Allocator.Error![]const u8 {
    const spaced = try arena.dupe(u8, entry.description);
    for (spaced, 0..) |*byte, index| {
        // Limine expands "${" anywhere in limine.conf, titles included.
        const starts_macro = byte.* == '$' and index + 1 < spaced.len and spaced[index + 1] == '{';
        if (byte.* < 0x20 or byte.* == 0x7f or starts_macro) byte.* = ' ';
    }
    const trimmed = std.mem.trimEnd(u8, std.mem.trimStart(u8, spaced, "/+ \t"), " \t");
    if (trimmed.len > 0) return trimmed;
    return std.fmt.allocPrint(arena, "Boot{X:0>4}", .{entry.number});
}

pub fn render(writer: *std.Io.Writer, arena: Allocator, entry: BootEntry, protocol: Protocol, path: []const u8) !void {
    try writer.print("/{s}\n    comment: firmware entry Boot{X:0>4}\n", .{ try title(arena, entry), entry.number });
    switch (protocol) {
        .efi => {
            var buf: [36]u8 = undefined;
            try writer.print("    protocol: efi\n    path: guid({s}):{s}\n", .{ formatGuid(&buf, entry.partition.?), path });
        },
        .efi_boot_entry => try writer.print("    protocol: efi_boot_entry\n    entry: {s}\n", .{entry.description}),
    }
}

pub const Uevent = struct { dev: []const u8, partuuid: []const u8 };

pub fn parseUevent(arena: Allocator, text: []const u8) Allocator.Error!?Uevent {
    var major: ?[]const u8 = null;
    var minor: ?[]const u8 = null;
    var partuuid: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (major == null and std.mem.startsWith(u8, line, "MAJOR=")) major = line["MAJOR=".len..];
        if (minor == null and std.mem.startsWith(u8, line, "MINOR=")) minor = line["MINOR=".len..];
        if (partuuid == null and std.mem.startsWith(u8, line, "PARTUUID=")) partuuid = line["PARTUUID=".len..];
    }
    return .{
        .dev = try std.fmt.allocPrint(arena, "{s}:{s}", .{ major orelse return null, minor orelse return null }),
        .partuuid = try arena.dupe(u8, partuuid orelse return null),
    };
}

pub fn mountPointOf(mounts: []const mountinfo.Mount, dev: []const u8) ?[]const u8 {
    for (mounts) |mount| {
        if (std.mem.eql(u8, mount.dev, dev) and std.mem.eql(u8, mount.root, "/")) return mount.mount_point;
    }
    return null;
}

fn isShortNameCharacter(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "!#$%&'()-@^_`{}~", byte) != null;
}

pub fn fitsShortName(name: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, name, '.');
    const base = name[0 .. dot orelse name.len];
    const extension = if (dot) |index| name[index + 1 ..] else "";
    if (base.len < 1 or base.len > 8) return false;
    if (dot != null and (extension.len < 1 or extension.len > 3)) return false;
    for ([_][]const u8{ base, extension }) |part| {
        for (part) |byte| {
            if (!isShortNameCharacter(byte)) return false;
        }
    }
    return true;
}

pub fn needsCaseCheck(path: []const u8) bool {
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (!fitsShortName(part)) return true;
    }
    return false;
}

pub fn pickName(names: []const []const u8, wanted: []const u8) ?[]const u8 {
    for (names) |name| {
        if (std.mem.eql(u8, name, wanted)) return name;
    }
    for (names) |name| {
        if (std.ascii.eqlIgnoreCase(name, wanted)) return name;
    }
    return null;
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

    const booted = (try decodeVariable(arena, 1, try readFixture(arena, "Boot0001"))).?;
    try testing.expectEqual(@as(usize, 10), booted.description.len);
    try testing.expect(std.mem.endsWith(u8, booted.description, " Linux"));
    try expectGuid("05c87760-04f2-416b-8425-ca9448338b20", booted.partition);
    try testing.expectEqualStrings("/EFI/limine/BOOTX64.EFI", booted.file.?);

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

test "the last Hard Drive node gives the partition" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpt = hdNode(2, guid_a);
    const mbr = hdNode(1, guid_a);
    const file = try fileNode(arena, "\\EFI\\x.efi");
    const mbr_last = (try decodeTest(arena, &.{'x'}, &.{ &gpt, &mbr, file })).?;
    try testing.expectEqual(@as(?[16]u8, null), mbr_last.partition);
    const gpt_last = (try decodeTest(arena, &.{'x'}, &.{ &mbr, &gpt, file })).?;
    try testing.expectEqual(@as(?[16]u8, guid_a), gpt_last.partition);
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
    const bad_nodes = [_][]const u8{ &node_len_2, &node_past_list, &short_hd_node, &odd_file };
    for (bad_nodes) |node| {
        try testing.expectEqual(@as(?BootEntry, null), try decodeTest(arena, &.{'x'}, &.{node}));
    }
}

test "a path that is not one line of UTF-16 still decodes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const control = (try decodeTest(arena, &.{'x'}, &.{try fileNode(arena, "\\EFI\\a\nb")})).?;
    try testing.expectEqualStrings("/EFI/a\nb", control.file.?);
    try testing.expect(control.file_decoded);

    const lone_surrogate = (try decodeTest(arena, &.{'x'}, &.{ try fileNode(arena, "\\EFI"), try fileNodeFromUnits(arena, &.{ 'a', 0xD800 }) })).?;
    try testing.expectEqualStrings("/EFI/a\u{FFFD}", lone_surrogate.file.?);
    try testing.expect(!lone_surrogate.file_decoded);

    const plain = (try decodeTest(arena, &.{'x'}, &.{try fileNode(arena, "\\EFI\\x.efi")})).?;
    try testing.expect(plain.file_decoded);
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

fn sample(description: []const u8, file: ?[]const u8, partition: ?[16]u8) BootEntry {
    return .{ .number = 7, .attributes = load_option_active, .description = description, .description_decoded = true, .partition = partition, .file = file, .file_decoded = true };
}

test "what scan leaves out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var entry = sample("x", "/EFI/x.efi", guid_a);
    entry.number = 1;
    try testing.expectEqual(@as(?Skip, .booted), skipReason(entry, 1));
    try testing.expectEqual(@as(?Skip, null), skipReason(entry, 2));
    try testing.expectEqual(@as(?Skip, null), skipReason(entry, null));

    entry.attributes = 0;
    try testing.expectEqual(@as(?Skip, .inactive), skipReason(entry, 2));
    entry.attributes = 0x101;
    try testing.expectEqual(@as(?Skip, .not_boot), skipReason(entry, 2));
    entry.attributes = load_option_active;
    entry.file = null;
    try testing.expectEqual(@as(?Skip, .no_file), skipReason(entry, 2));

    const windows = (try decodeVariable(arena, 0, try readFixture(arena, "Boot0000"))).?;
    try testing.expectEqual(@as(?Skip, null), skipReason(windows, 1));

    try testing.expectEqualStrings("this system booted through it", skipText(.booted));
    try testing.expectEqualStrings("it is not active", skipText(.inactive));
    try testing.expectEqualStrings("it is not a boot entry", skipText(.not_boot));
    try testing.expectEqualStrings("it names no file", skipText(.no_file));
}

test "Windows is found by its boot manager's path" {
    try testing.expect(isWindows(sample("w", "/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI", null)));
    try testing.expect(isWindows(sample("w", "/EFI/Microsoft/Boot/bootmgfw.efi", null)));
    try testing.expect(!isWindows(sample("w", "/EFI/Microsoft/Boot/bootmgfw.efi.bak", null)));
    try testing.expect(!isWindows(sample("w", "/EFI/fedora/shimx64.efi", null)));
    try testing.expect(!isWindows(sample("w", null, null)));
}

test "which descriptions Limine can find" {
    try testing.expect(nameable(sample("Windows Boot Manager", null, null)));
    try testing.expect(nameable(sample("Fedora 日本語", null, null)));
    for ([_][]const u8{ "", "ubuntu ", " x", "x\t", "a${b}", "a\nb", "a\x7fb" }) |description| {
        try testing.expect(!nameable(sample(description, null, null)));
    }
    var undecoded = sample("W\u{FFFD}i", null, null);
    undecoded.description_decoded = false;
    try testing.expect(!nameable(undecoded));
}

test "a description longer than a Limine value is not nameable" {
    const longest: [4095]u8 = @splat('a');
    try testing.expect(nameable(sample(&longest, null, null)));
    const too_long: [4096]u8 = @splat('a');
    try testing.expect(!nameable(sample(&too_long, null, null)));
}

test "the protocol each entry gets" {
    const windows_file = "/EFI/Microsoft/Boot/bootmgfw.efi";
    const other_file = "/EFI/fedora/shimx64.efi";

    var decision = choose(sample("Windows Boot Manager", windows_file, guid_a), null);
    try testing.expectEqual(@as(?Protocol, .efi_boot_entry), decision.protocol);
    try testing.expectEqual(@as(?Note, null), decision.note);

    decision = choose(sample("Fedora", other_file, guid_a), null);
    try testing.expectEqual(@as(?Protocol, .efi), decision.protocol);
    try testing.expectEqual(@as(?Note, null), decision.note);

    decision = choose(sample("Fedora", other_file, null), null);
    try testing.expectEqual(@as(?Protocol, .efi_boot_entry), decision.protocol);
    try testing.expectEqual(@as(?Note, null), decision.note);

    decision = choose(sample("Fedora", other_file, null), .efi);
    try testing.expectEqual(@as(?Protocol, .efi_boot_entry), decision.protocol);
    try testing.expectEqual(@as(?Note, .not_on_gpt), decision.note);

    decision = choose(sample(" Windows", windows_file, guid_a), null);
    try testing.expectEqual(@as(?Protocol, .efi), decision.protocol);
    try testing.expectEqual(@as(?Note, .not_nameable), decision.note);

    decision = choose(sample("", other_file, guid_a), .efi_boot_entry);
    try testing.expectEqual(@as(?Protocol, .efi), decision.protocol);
    try testing.expectEqual(@as(?Note, .not_nameable), decision.note);

    decision = choose(sample("", other_file, null), null);
    try testing.expectEqual(@as(?Protocol, null), decision.protocol);
    try testing.expectEqual(@as(?Note, .neither), decision.note);
}

test "an entry whose path Limine cannot read is not written with efi" {
    var undecoded = sample("Fedora", "/EFI/a\u{FFFD}b/x.efi", guid_a);
    undecoded.file_decoded = false;
    const entries = [_]BootEntry{
        sample("Fedora", "/EFI/a#b/x.efi", guid_a),
        sample("Fedora", "/EFI/${X}/x.efi", guid_a),
        sample("Fedora", "/EFI/a\nb/x.efi", guid_a),
        sample("Fedora", "/EFI/a\x7fb/x.efi", guid_a),
        undecoded,
    };
    for (entries) |entry| {
        var decision = choose(entry, null);
        try testing.expectEqual(@as(?Protocol, .efi_boot_entry), decision.protocol);
        try testing.expectEqual(@as(?Note, null), decision.note);

        decision = choose(entry, .efi);
        try testing.expectEqual(@as(?Protocol, .efi_boot_entry), decision.protocol);
        try testing.expectEqual(@as(?Note, .unreadable_path), decision.note);

        var unnameable = entry;
        unnameable.description = "";
        for ([_]?Protocol{ null, .efi, .efi_boot_entry }) |forced| {
            decision = choose(unnameable, forced);
            try testing.expectEqual(@as(?Protocol, null), decision.protocol);
            try testing.expectEqual(@as(?Note, .neither), decision.note);
        }
    }

    const decision = choose(sample("Fedora", "/EFI/a\u{FFFD}b/x.efi", guid_a), .efi);
    try testing.expectEqual(@as(?Protocol, .efi), decision.protocol);
    try testing.expectEqual(@as(?Note, null), decision.note);
}

test "titles are one top-level entry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "Windows Boot Manager", "Windows Boot Manager" },
        .{ "//+x", "x" },
        .{ "a\nb", "a b" },
        .{ "a\x01b\x7f", "a b" },
        .{ " / ", "Boot0007" },
        .{ "${X}/Nested", "{X}/Nested" },
        .{ "a${b", "a {b" },
        .{ "Windows${x}", "Windows {x}" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case[1], try title(arena, sample(case[0], null, null)));
    }
}

test "renders the target machine's Windows entry both ways" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entry = sample("Windows Boot Manager", "/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI", guid_a);
    entry.number = 0;

    var boot_entry: std.Io.Writer.Allocating = .init(arena);
    try render(&boot_entry.writer, arena, entry, .efi_boot_entry, "unused");
    try testing.expectEqualStrings(
        "/Windows Boot Manager\n    comment: firmware entry Boot0000\n    protocol: efi_boot_entry\n    entry: Windows Boot Manager\n",
        boot_entry.written(),
    );

    var chainload: std.Io.Writer.Allocating = .init(arena);
    try render(&chainload.writer, arena, entry, .efi, "/EFI/Microsoft/Boot/bootmgfw.efi");
    try testing.expectEqualStrings(
        "/Windows Boot Manager\n    comment: firmware entry Boot0000\n    protocol: efi\n    path: guid(d0727da1-f3df-460e-9088-1b7c5703aa49):/EFI/Microsoft/Boot/bootmgfw.efi\n",
        chainload.written(),
    );
}

test "8.3 names and the paths that need their case checked" {
    for ([_][]const u8{ "EFI", "BOOT", "BOOTX64.EFI", "bootmgfw.efi", "shimx64.efi", "fedora" }) |name| {
        try testing.expect(fitsShortName(name));
    }
    for ([_][]const u8{ "Microsoft", "MICROSOFT", "a.b.c", "toolongname.efi", "x.toolong", "", "a b", "a+b" }) |name| {
        try testing.expect(!fitsShortName(name));
    }
    try testing.expect(needsCaseCheck("/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI"));
    try testing.expect(!needsCaseCheck("/EFI/fedora/shimx64.efi"));
}

test "a uevent names the partition's device and GUID" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = (try parseUevent(arena, "MAJOR=259\nMINOR=1\nDEVNAME=nvme0n1p1\nDEVTYPE=partition\nPARTN=1\nPARTUUID=d0727da1-f3df-460e-9088-1b7c5703aa49\n")).?;
    try testing.expectEqualStrings("259:1", found.dev);
    try testing.expectEqualStrings("d0727da1-f3df-460e-9088-1b7c5703aa49", found.partuuid);
    try testing.expectEqual(@as(?Uevent, null), try parseUevent(arena, "MAJOR=259\nMINOR=1\nDEVTYPE=disk\n"));
}

test "pickName prefers the exact name" {
    try testing.expectEqualStrings("boot", pickName(&.{ "BOOT", "boot" }, "boot").?);
    try testing.expectEqualStrings("Microsoft", pickName(&.{"Microsoft"}, "MICROSOFT").?);
    try testing.expectEqual(@as(?[]const u8, null), pickName(&.{"x"}, "y"));
}

fn fuzzCase(arena: Allocator, smith: *testing.Smith) !void {
    var text_buf: [1024]u8 = undefined;
    const text = fuzz_support.lines(smith, &text_buf, &.{
        "MAJOR=254",
        "MINOR=3",
        "MAJOR=8",
        "PARTUUID=d0727da1-f3df-460e-9088-1b7c5703aa49",
        "PARTUUID=D0727DA1-F3DF-460E-9088-1B7C5703AA49",
        "DEVNAME=vdb3",
        "",
    });
    var major: ?[]const u8 = null;
    var minor: ?[]const u8 = null;
    var partuuid: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (major == null and std.mem.startsWith(u8, line, "MAJOR=")) major = line["MAJOR=".len..];
        if (minor == null and std.mem.startsWith(u8, line, "MINOR=")) minor = line["MINOR=".len..];
        if (partuuid == null and std.mem.startsWith(u8, line, "PARTUUID=")) partuuid = line["PARTUUID=".len..];
    }
    if (try parseUevent(arena, text)) |uevent| {
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}:{s}", .{ major.?, minor.? }), uevent.dev);
        const line = try std.fmt.allocPrint(arena, "\nPARTUUID={s}\n", .{uevent.partuuid});
        try testing.expect(std.mem.indexOf(u8, try std.fmt.allocPrint(arena, "\n{s}\n", .{text}), line) != null);
    } else {
        try testing.expect(major == null or minor == null or partuuid == null);
    }

    const devs = [_][]const u8{ "254:3", "8:1", "" };
    const roots = [_][]const u8{ "/", "/EFI", "/@" };
    var mounts: std.ArrayList(mountinfo.Mount) = .empty;
    for (0..smith.valueRangeAtMost(u8, 0, 5)) |_| {
        try mounts.append(arena, .{
            .dev = devs[smith.index(devs.len)],
            .root = roots[smith.index(roots.len)],
            .mount_point = try std.fmt.allocPrint(arena, "/mnt/{d}", .{smith.value(u8)}),
            .fstype = "vfat",
            .source = "/dev/x",
            .subvol = null,
        });
    }
    for (devs) |dev| {
        var expected: ?[]const u8 = null;
        for (mounts.items) |mount| {
            if (std.mem.eql(u8, mount.dev, dev) and std.mem.eql(u8, mount.root, "/")) {
                expected = mount.mount_point;
                break;
            }
        }
        try testing.expectEqual(expected == null, mountPointOf(mounts.items, dev) == null);
        if (expected) |mount_point| try testing.expectEqualStrings(mount_point, mountPointOf(mounts.items, dev).?);
    }

    const name_fragments = [_][]const u8{ "EFI", "efi", "Microsoft", "MICROSOFT", "boot", "BOOT", "a.b.c", "" };
    var names: std.ArrayList([]const u8) = .empty;
    for (0..smith.valueRangeAtMost(u8, 0, 5)) |_| try names.append(arena, name_fragments[smith.index(name_fragments.len)]);
    const wanted = name_fragments[smith.index(name_fragments.len)];
    var expected_name: ?[]const u8 = null;
    for (names.items) |name| {
        if (std.mem.eql(u8, name, wanted)) expected_name = name;
    }
    if (expected_name == null) {
        for (names.items) |name| {
            if (std.ascii.eqlIgnoreCase(name, wanted)) {
                expected_name = name;
                break;
            }
        }
    }
    try testing.expectEqualStrings(expected_name orelse "", pickName(names.items, wanted) orelse "");
    try testing.expectEqual(expected_name == null, pickName(names.items, wanted) == null);

    var path: std.ArrayList(u8) = .empty;
    var any_long = false;
    for (0..smith.valueRangeAtMost(u8, 0, 4)) |_| {
        const part = name_fragments[smith.index(name_fragments.len)];
        try path.append(arena, '/');
        try path.appendSlice(arena, part);
        if (part.len > 0 and !fitsShortName(part)) any_long = true;
    }
    try testing.expectEqual(any_long, needsCaseCheck(path.items));
}

fn fuzzVariable(_: void, smith: *testing.Smith) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try fuzzCase(arena, smith);

    var description: std.ArrayList(u16) = .empty;
    const fragments = [_][]const u8{ "Windows Boot Manager", "/", "+", "${X}", " ", "\n", "日本" };
    for (0..smith.valueRangeAtMost(u8, 0, 5)) |_| {
        switch (smith.valueRangeAtMost(u8, 0, 2)) {
            0 => try description.append(arena, 0xD800),
            1 => try description.append(arena, smith.value(u16)),
            else => for (try std.unicode.utf8ToUtf16LeAlloc(arena, fragments[smith.index(fragments.len)])) |unit| {
                try description.append(arena, unit);
            },
        }
    }

    const path_fragments = [_][]const u8{ "\\EFI\\Microsoft\\Boot\\bootmgfw.efi", "\\", "x.efi", "", "a#b", "${X}", "\n", "\x7f" };
    var nodes: std.ArrayList([]const u8) = .empty;
    for (0..smith.valueRangeAtMost(u8, 0, 6)) |_| {
        switch (smith.valueRangeAtMost(u8, 0, 7)) {
            0 => try nodes.append(arena, &acpi_node),
            1 => try nodes.append(arena, &pci_node),
            2 => try nodes.append(arena, try arena.dupe(u8, &hdNode(1 + smith.valueRangeAtMost(u8, 0, 1), smith.value([16]u8)))),
            3 => try nodes.append(arena, try fileNode(arena, path_fragments[smith.index(path_fragments.len)])),
            4 => try nodes.append(arena, try fileNodeFromUnits(arena, &.{ 'a', 0xD800 })),
            5 => try nodes.append(arena, &.{ 0x7f, 0x01, 4, 0 }),
            6 => {
                const node = try arena.alloc(u8, smith.valueRangeAtMost(u8, 0, 48));
                for (node) |*byte| byte.* = smith.value(u8);
                if (node.len >= 4) std.mem.writeInt(u16, node[2..4], smith.value(u16), .little);
                try nodes.append(arena, node);
            },
            else => {
                var random: [32]u8 = undefined;
                try nodes.append(arena, try arena.dupe(u8, random[0..smith.slice(&random)]));
            },
        }
    }

    const whole = try testVariable(arena, smith.value(u32), description.items, nodes.items);
    const bytes = whole[0..if (smith.value(bool)) whole.len else smith.index(whole.len + 1)];
    const entry = (try decodeVariable(arena, smith.value(u16), bytes)) orelse return;
    if (entry.file == null) return;

    const forced_values = [_]?Protocol{ null, .efi, .efi_boot_entry };
    for (forced_values) |forced| {
        const protocol = choose(entry, forced).protocol orelse continue;
        var out: std.Io.Writer.Allocating = .init(arena);
        try render(&out.writer, arena, entry, protocol, entry.file.?);
        const text = out.written();

        try testing.expect(std.mem.indexOfScalar(u8, text, '\r') == null);
        try testing.expectEqual(@as(usize, 4), std.mem.count(u8, text, "\n"));
        try testing.expect(text[text.len - 1] == '\n');
        var lines = std.mem.splitScalar(u8, text[0 .. text.len - 1], '\n');
        const first = lines.next().?;
        try testing.expect(first[0] == '/' and first.len >= 2);
        try testing.expect(first[1] != '/' and first[1] != '+');
        try testing.expect(std.mem.indexOf(u8, first, "${") == null);
        var last: []const u8 = "";
        while (lines.next()) |line| {
            try testing.expect(std.mem.startsWith(u8, line, "    "));
            last = line;
        }
        switch (protocol) {
            .efi_boot_entry => {
                try testing.expectEqualStrings("    entry: ", last[0.."    entry: ".len]);
                try testing.expectEqualStrings(entry.description, last["    entry: ".len..]);
            },
            .efi => {
                try testing.expectEqualStrings("    path: ", last[0.."    path: ".len]);
                const value = last["    path: ".len..];
                try testing.expect(std.mem.indexOf(u8, value, "${") == null and std.mem.indexOfScalar(u8, value, '#') == null);
                try testing.expect(!hasControlCharacter(value));
            },
        }
    }
}

test "fuzz: a boot variable decodes or is skipped, renders as one top-level entry, and finds its case on disk" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzVariable, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}
