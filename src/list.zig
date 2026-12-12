const std = @import("std");
const testing = std.testing;
const esp = @import("esp.zig");
const fuzz_support = @import("fuzz_support.zig");
const layout = @import("layout.zig");
const limine_menu = @import("limine_menu.zig");
const snapper = @import("snapper.zig");
const snapshots = @import("snapshots.zig");
const time = @import("time.zig");

const mib: u64 = 1024 * 1024;
const gib: u64 = 1024 * mib;

pub const ListedSnapshot = struct {
    num: u32,
    info: ?snapper.Info,
    entry_kernel: ?[]const u8,
    no_entry_reason: ?[]const u8,
};

pub const Input = struct {
    /// Null for a root other than the running system, whose boot is unknown.
    booted: ?snapshots.Booted,
    booted_kernel: ?[]const u8,
    esp_display: []const u8,
    space: ?esp.Space,
    reserve_bytes: u64,
    conf_display: ?[]const u8,
    discovery: layout.Discovery,
    store_bytes: u64,
    store_files: usize,
    /// Null when snapshot support is not active.
    snapshots: ?[]const ListedSnapshot,
    /// The whole line under the snapshots header when the snapshot data could not be read.
    snapshots_unreadable: ?[]const u8 = null,
    tz: ?*const std.tz.Tz,
    /// The text after "rollback " in the header, when there is a rollback line.
    rollback: ?[]const u8 = null,
    /// Null without --all, and without a limine.conf.
    menu: ?MenuSection = null,
};

pub const MenuSection = union(enum) {
    menu: limine_menu.Menu,
    /// The whole line under the menu header when limine.conf could not be read.
    unreadable: []const u8,
};

pub fn formatSize(w: *std.Io.Writer, bytes: u64) std.Io.Writer.Error!void {
    try formatSizeRounded(w, bytes, .nearest);
}

/// For a shortfall: rounding to the nearest unit would understate it, down to 0 below half a MiB.
pub fn formatSizeRoundedUp(w: *std.Io.Writer, bytes: u64) std.Io.Writer.Error!void {
    try formatSizeRounded(w, bytes, .up);
}

const Rounding = enum { nearest, up };

fn divide(dividend: u128, divisor: u128, rounding: Rounding) u128 {
    return switch (rounding) {
        .nearest => (dividend + divisor / 2) / divisor,
        .up => (dividend + divisor - 1) / divisor,
    };
}

fn formatSizeRounded(w: *std.Io.Writer, bytes: u64, rounding: Rounding) std.Io.Writer.Error!void {
    const mebibytes = divide(bytes, mib, rounding);
    if (mebibytes < gib / mib) return w.print("{d} MiB", .{mebibytes});
    const hundredths = divide(@as(u128, bytes) * 100, gib, rounding);
    try w.print("{d}.{d:0>2} GiB", .{ hundredths / 100, hundredths % 100 });
}

fn versionWidth(discovery: layout.Discovery) usize {
    var width: usize = 0;
    for ([_][]const layout.Kernel{ discovery.kernels, discovery.skipped }) |group| {
        for (group) |kernel| width = @max(width, kernel.version.len);
    }
    return width;
}

fn renderKernel(w: *std.Io.Writer, version: []const u8, width: usize, note: ?[]const u8) std.Io.Writer.Error!void {
    try w.print("  {s}", .{version});
    if (note) |text| {
        try w.splatByteAll(' ', width - version.len);
        try w.print("   {s}", .{text});
    }
    try w.writeByte('\n');
}

pub fn render(w: *std.Io.Writer, input: Input) std.Io.Writer.Error!void {
    if (input.booted) |booted| {
        try w.writeAll("booted   ");
        switch (booted) {
            .normal => try w.writeAll("normal"),
            .snapshot => |maybe_num| {
                try w.writeAll("snapshot");
                if (maybe_num) |num| try w.print(" {d}", .{num});
            },
            .replaced_root => try w.writeAll("normal"),
        }
        try w.print(" (kernel {s})", .{input.booted_kernel orelse "unknown"});
        if (booted == .replaced_root) try w.writeAll(", the root was replaced, reboot first");
        try w.writeByte('\n');
    }
    try w.print("esp      {s}: ", .{input.esp_display});
    if (input.space) |space| {
        try formatSize(w, space.free);
        try w.writeAll(" free of ");
        try formatSize(w, space.total);
    } else {
        try w.writeAll("free space unknown");
    }
    try w.writeAll(", reserve ");
    try formatSize(w, input.reserve_bytes);
    if (input.store_files > 0) {
        try w.writeAll(", store ");
        try formatSize(w, input.store_bytes);
        try w.print(" in {d} {s}", .{ input.store_files, if (input.store_files == 1) "file" else "files" });
    }
    try w.writeByte('\n');
    if (input.conf_display) |conf| {
        try w.print("config   {s}\n", .{conf});
    } else {
        try w.print("config   none found in {s}\n", .{input.esp_display});
    }
    if (input.rollback) |text| try w.print("rollback {s}\n", .{text});

    try w.writeAll("\nkernels\n");
    const width = versionWidth(input.discovery);
    for (input.discovery.kernels, 0..) |kernel, i| {
        try renderKernel(w, kernel.version, width, if (i == 0) "default" else null);
    }
    for (input.discovery.skipped) |kernel| {
        try renderKernel(w, kernel.version, width, "skipped (no modules)");
    }
    if (input.snapshots_unreadable) |line| {
        try w.print("\nsnapshots\n  {s}\n", .{line});
    } else if (input.snapshots) |listed| try renderSnapshots(w, listed, input.tz);
    if (input.menu) |section| {
        try w.writeByte('\n');
        try renderMenu(w, section);
    }
}

// A description or a title is free text from info.xml or limine.conf: a control character would break the row.
fn writeFlat(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |c| try w.writeByte(if (std.ascii.isControl(c)) ' ' else c);
}

fn renderSnapshots(w: *std.Io.Writer, listed: []const ListedSnapshot, tz: ?*const std.tz.Tz) std.Io.Writer.Error!void {
    try w.writeAll("\nsnapshots\n");
    var num_width: usize = 0;
    var type_width: usize = 0;
    var description_width: usize = 0;
    for (listed) |snapshot| {
        num_width = @max(num_width, std.fmt.count("{d}", .{snapshot.num}));
        const info = snapshot.info orelse continue;
        type_width = @max(type_width, @tagName(info.kind).len);
        description_width = @max(description_width, (info.description orelse @as([]const u8, "")).len);
    }
    var i = listed.len;
    while (i > 0) {
        i -= 1;
        const snapshot = listed[i];
        try w.print("  {d: >[1]}  ", .{ snapshot.num, num_width });
        if (snapshot.info) |info| {
            try time.formatLocal(w, info.date, tz);
            const kind = @tagName(info.kind);
            try w.print("  {s}", .{kind});
            try w.splatByteAll(' ', type_width - kind.len);
            try w.writeAll("  ");
            const description: []const u8 = info.description orelse "";
            try writeFlat(w, description);
            try w.splatByteAll(' ', description_width - description.len);
        } else {
            const date_width: usize = if (tz == null) "0000-00-00 00:00 UTC".len else "0000-00-00 00:00".len;
            try w.splatByteAll(' ', date_width + type_width + description_width + 4);
        }
        if (snapshot.entry_kernel) |kernel| {
            try w.print("   kernel {s}\n", .{kernel});
        } else if (snapshot.no_entry_reason) |reason| {
            try w.print("   no entry ({s})\n", .{reason});
        } else {
            try w.writeAll("   no entry\n");
        }
    }
}

fn trimTail(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0 and (std.ascii.isControl(text[end - 1]) or text[end - 1] == ' ')) end -= 1;
    return text[0..end];
}

const menu_column_count = 4;

fn menuCells(row: limine_menu.Row, kind_buffer: []u8) [menu_column_count][]const u8 {
    const kind: []const u8 = switch (row.kind) {
        .entry => |protocol| if (protocol) |text| trimTail(text) else "no protocol",
        .directory => |count| std.fmt.bufPrint(kind_buffer, "{d} {s}", .{ count, if (count == 1) "sub-entry" else "sub-entries" }) catch unreachable,
        .empty_block => "",
    };
    const tag: []const u8 = if (row.block) |block| switch (block) {
        .kernels => "limen kernels",
        .snapshots => "limen snapshots",
    } else "";
    const note: []const u8 = if (row.kind == .empty_block)
        "empty"
    else if (row.hidden)
        "hidden on UEFI"
    else if (row.default)
        if (row.kind == .directory) "default, directory" else "default"
    else
        "";
    return .{ trimTail(row.title), kind, tag, note };
}

pub fn renderMenu(w: *std.Io.Writer, section: MenuSection) std.Io.Writer.Error!void {
    const menu = switch (section) {
        .menu => |menu| menu,
        .unreadable => |line| return w.print("menu\n  {s}\n", .{line}),
    };
    try w.writeAll("menu");
    if (menu.remember_last_entry) try w.writeAll(", remember_last_entry: yes");
    if (menu.default_entry) |value| {
        try w.writeAll(", default_entry:");
        const shown = trimTail(value);
        if (shown.len != 0) {
            try w.writeByte(' ');
            try writeFlat(w, shown);
        }
    }
    try w.writeByte('\n');
    if (menu.rows.len == 0) return w.writeAll("  no entries\n");

    var kind_buffer: [40]u8 = undefined;
    var number_width: usize = 0;
    var widths: [menu_column_count]usize = @splat(0);
    for (menu.rows) |row| {
        if (row.number) |number| number_width = @max(number_width, std.fmt.count("{d}", .{number}));
        for (menuCells(row, &kind_buffer), &widths) |cell, *width| width.* = @max(width.*, cell.len);
    }
    for (menu.rows) |row| {
        const cells = menuCells(row, &kind_buffer);
        var last: ?usize = null;
        for (cells, 0..) |cell, i| {
            if (cell.len != 0) last = i;
        }
        try w.writeAll("  ");
        if (row.number) |number| {
            try w.print("{d: >[1]}", .{ number, number_width });
        } else {
            try w.splatByteAll(' ', number_width);
        }
        var separator: usize = 2;
        for (cells, widths, 0..) |cell, width, i| {
            if (width == 0) continue;
            if (last == null or i > last.?) break;
            try w.splatByteAll(' ', separator);
            separator = 3;
            try writeFlat(w, cell);
            if (i != last.?) try w.splatByteAll(' ', width - cell.len);
        }
        try w.writeByte('\n');
    }
}

const full_input: Input = .{
    .booted = .normal,
    .booted_kernel = "6.18.67_1",
    .esp_display = "/boot",
    .space = .{ .free = 3886945403, .total = 4 << 30 },
    .reserve_bytes = 262 * mib,
    .conf_display = "/boot/EFI/limine/limine.conf",
    .discovery = .{
        .kernels = &.{
            .{ .version = "6.18.67_1", .vmlinuz = .{ .name = "vmlinuz-6.18.67_1", .size = 1 }, .initramfs = null },
            .{ .version = "6.18.66_1", .vmlinuz = .{ .name = "vmlinuz-6.18.66_1", .size = 1 }, .initramfs = null },
        },
        .skipped = &.{
            .{ .version = "6.18.25_1", .vmlinuz = .{ .name = "vmlinuz-6.18.25_1", .size = 1 }, .initramfs = null },
        },
    },
    .store_bytes = 0,
    .store_files = 0,
    .snapshots = null,
    .tz = null,
};

fn testInfo(num: u32, kind: snapper.Kind, utc: []const u8, description: ?[]const u8) snapper.Info {
    return .{ .num = num, .kind = kind, .date = time.parseUtc(utc).?, .description = description, .pre_num = null };
}

fn expectSize(comptime format: fn (*std.Io.Writer, u64) std.Io.Writer.Error!void, expected: []const u8, bytes: u64) !void {
    var buffer: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try format(&w, bytes);
    try testing.expectEqualStrings(expected, w.buffered());
}

fn expectList(expected: []const u8, input: Input) !void {
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try render(&w, input);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "formatSize" {
    try expectSize(formatSize, "3.62 GiB", 3886945403);
    try expectSize(formatSize, "4.00 GiB", 4 << 30);
    try expectSize(formatSize, "262 MiB", 262 << 20);
    try expectSize(formatSize, "1 MiB", (1 << 20) + (1 << 20) * 4 / 10);
    try expectSize(formatSize, "0 MiB", 0);
}

test "formatSize moves to GiB when the rounded MiB reaches 1024" {
    try expectSize(formatSize, "1.00 GiB", (1023 << 20) + (1 << 19));
    try expectSize(formatSize, "1023 MiB", 1023 << 20);
    try expectSize(formatSize, "1.00 GiB", 1 << 30);
    try expectSize(formatSizeRoundedUp, "1.00 GiB", (1 << 30) - 1);
}

test "formatSizeRoundedUp never shows less than the size" {
    try expectSize(formatSizeRoundedUp, "1 MiB", 1000);
    try expectSize(formatSizeRoundedUp, "2 MiB", (1 << 20) + (1 << 20) * 4 / 10);
    try expectSize(formatSizeRoundedUp, "262 MiB", 262 << 20);
    try expectSize(formatSizeRoundedUp, "1.01 GiB", (1 << 30) + 1);
    try expectSize(formatSizeRoundedUp, "4.00 GiB", 4 << 30);
    try expectSize(formatSizeRoundedUp, "0 MiB", 0);
}

test "render" {
    try expectList(
        "booted   normal (kernel 6.18.67_1)\n" ++
            "esp      /boot: 3.62 GiB free of 4.00 GiB, reserve 262 MiB\n" ++
            "config   /boot/EFI/limine/limine.conf\n" ++
            "\n" ++
            "kernels\n" ++
            "  6.18.67_1   default\n" ++
            "  6.18.66_1\n" ++
            "  6.18.25_1   skipped (no modules)\n",
        full_input,
    );
}

test "render without a conf, a booted kernel or free space" {
    var input = full_input;
    input.booted_kernel = null;
    input.space = null;
    input.conf_display = null;
    try expectList(
        "booted   normal (kernel unknown)\n" ++
            "esp      /boot: free space unknown, reserve 262 MiB\n" ++
            "config   none found in /boot\n" ++
            "\n" ++
            "kernels\n" ++
            "  6.18.67_1   default\n" ++
            "  6.18.66_1\n" ++
            "  6.18.25_1   skipped (no modules)\n",
        input,
    );
}

test "render the snapshots of the spec" {
    var zone = try time.loadTestZone(testing.allocator, @import("build_options").testdata_dir ++ "/tz/Asia-Tokyo");
    defer zone.deinit();
    var input = full_input;
    input.discovery.skipped = &.{};
    input.discovery.kernels = input.discovery.kernels[0..1];
    input.store_bytes = 131 * mib;
    input.store_files = 2;
    input.tz = &zone;
    input.snapshots = &.{
        .{ .num = 1, .info = testInfo(1, .single, "2026-01-31 13:41:00", "Plain Niri"), .entry_kernel = null, .no_entry_reason = null },
        .{
            .num = 2,
            .info = testInfo(2, .single, "2026-02-07 13:55:00", "Stable v1.0.0"),
            .entry_kernel = null,
            .no_entry_reason = "no modules for any kernel on the ESP",
        },
        .{ .num = 4, .info = testInfo(4, .single, "2026-12-08 02:37:00", "before nvidia update"), .entry_kernel = "6.18.67_1", .no_entry_reason = null },
    };
    try expectList(
        "booted   normal (kernel 6.18.67_1)\n" ++
            "esp      /boot: 3.62 GiB free of 4.00 GiB, reserve 262 MiB, store 131 MiB in 2 files\n" ++
            "config   /boot/EFI/limine/limine.conf\n" ++
            "\n" ++
            "kernels\n" ++
            "  6.18.67_1   default\n" ++
            "\n" ++
            "snapshots\n" ++
            "  4  2026-12-08 11:37  single  before nvidia update   kernel 6.18.67_1\n" ++
            "  2  2026-02-07 22:55  single  Stable v1.0.0          no entry (no modules for any kernel on the ESP)\n" ++
            "  1  2026-01-31 22:41  single  Plain Niri             no entry\n",
        input,
    );
}

test "render a snapshot boot and the rows of mixed snapshots" {
    var input = full_input;
    input.booted = .{ .snapshot = 12 };
    input.store_bytes = 1;
    input.store_files = 1;
    input.snapshots = &.{
        .{ .num = 3, .info = null, .entry_kernel = null, .no_entry_reason = "invalid info.xml" },
        .{ .num = 9, .info = testInfo(9, .pre, "2026-12-01 08:00:00", null), .entry_kernel = null, .no_entry_reason = "skip_types" },
        .{ .num = 12, .info = testInfo(12, .single, "2026-12-02 10:30:00", "a\nb"), .entry_kernel = "6.18.66_1", .no_entry_reason = null },
    };
    try expectList(
        "booted   snapshot 12 (kernel 6.18.67_1)\n" ++
            "esp      /boot: 3.62 GiB free of 4.00 GiB, reserve 262 MiB, store 0 MiB in 1 file\n" ++
            "config   /boot/EFI/limine/limine.conf\n" ++
            "\n" ++
            "kernels\n" ++
            "  6.18.67_1   default\n" ++
            "  6.18.66_1\n" ++
            "  6.18.25_1   skipped (no modules)\n" ++
            "\n" ++
            "snapshots\n" ++
            "  12  2026-12-02 10:30 UTC  single  a b   kernel 6.18.66_1\n" ++
            "   9  2026-12-01 08:00 UTC  pre           no entry (skip_types)\n" ++
            "   3                                      no entry (invalid info.xml)\n",
        input,
    );

    input.booted = .{ .snapshot = null };
    input.snapshots = null;
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try render(&w, input);
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "booted   snapshot (kernel 6.18.67_1)\n"));
    try testing.expect(std.mem.find(u8, w.buffered(), "snapshots") == null);
}

test "a replaced root is shown with the boot" {
    var input = full_input;
    input.booted = .{ .replaced_root = "/@.old" };
    input.snapshots = null;
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try render(&w, input);
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "booted   normal (kernel 6.18.67_1), the root was replaced, reboot first\n"));
}

test "render without a booted line for a foreign root" {
    var input = full_input;
    input.booted = null;
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try render(&w, input);
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "esp      /boot:"));
}

test "an unreadable snapshot directory is one line under snapshots" {
    var input = full_input;
    input.snapshots = null;
    input.snapshots_unreadable = "could not read /boot/limen/records: permission denied, re-run as root to see the snapshot entries";
    var buffer: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try render(&w, input);
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "\nsnapshots\n  could not read /boot/limen/records: permission denied, re-run as root to see the snapshot entries\n"));
}

fn expectMenu(expected: []const u8, text: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const menu = try limine_menu.read(arena_state.allocator(), text);
    var buffer: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try renderMenu(&w, .{ .menu = menu });
    try testing.expectEqualStrings(expected, w.buffered());
}

test "the menu section of a dual-boot limine.conf" {
    try expectMenu(
        "menu\n" ++
            "  1  Linux                  linux            limen kernels     default\n" ++
            "  2  Linux snapshots        2 sub-entries    limen snapshots\n" ++
            "  3  Windows                efi\n" ++
            "  4  Windows Boot Manager   efi_boot_entry\n",
        limine_menu.dual_boot_conf,
    );
}

test "the menu section with expanded directories, empty blocks and hidden entries" {
    try expectMenu(
        "menu, default_entry: 3\n" ++
            "  1  Other distros           2 sub-entries\n" ++
            "  4  Linux                   linux           limen kernels\n" ++
            "  5  Linux (older kernels)   1 sub-entry     limen kernels\n" ++
            "                                             limen snapshots   empty\n" ++
            "     Old BIOS                bios                              hidden on UEFI\n" ++
            "  6  Windows                 efi\n",
        limine_menu.nested_conf,
    );
}

test "the menu header shows the options Limine consults" {
    try expectMenu("menu, remember_last_entry: yes, default_entry: 3\n  no entries\n", "remember_last_entry: yes\ndefault_entry: 3\n");
    try expectMenu("menu, default_entry:\n  no entries\n", "default_entry:\n");
}

test "a first directory reads default, directory" {
    try expectMenu("menu\n  1  Dir   1 sub-entry   default, directory\n", "/Dir\n//a\n");
}

test "a title or protocol with control characters stays on its row" {
    try expectMenu(
        "menu\n  1  A B   efi           default\n  2  C     no protocol\n",
        "/A\x07B\n    protocol: efi\x1b\n/C\n",
    );
}

test "the menu section without entries or unreadable" {
    try expectMenu("menu\n  no entries\n", "");
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    const line = "could not read /boot/EFI/limine/limine.conf: permission denied, re-run as root to see the menu";
    try renderMenu(&w, .{ .unreadable = line });
    try testing.expectEqualStrings("menu\n  " ++ line ++ "\n", w.buffered());
}

test "render puts the menu after the snapshots" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var input = full_input;
    input.snapshots = &.{
        .{ .num = 4, .info = testInfo(4, .single, "2026-12-08 02:37:00", "before nvidia update"), .entry_kernel = "6.18.67_1", .no_entry_reason = null },
    };
    input.menu = .{ .menu = try limine_menu.read(arena_state.allocator(), limine_menu.dual_boot_conf) };
    try expectList(
        "booted   normal (kernel 6.18.67_1)\n" ++
            "esp      /boot: 3.62 GiB free of 4.00 GiB, reserve 262 MiB\n" ++
            "config   /boot/EFI/limine/limine.conf\n" ++
            "\n" ++
            "kernels\n" ++
            "  6.18.67_1   default\n" ++
            "  6.18.66_1\n" ++
            "  6.18.25_1   skipped (no modules)\n" ++
            "\n" ++
            "snapshots\n" ++
            "  4  2026-12-08 02:37 UTC  single  before nvidia update   kernel 6.18.67_1\n" ++
            "\n" ++
            "menu\n" ++
            "  1  Linux                  linux            limen kernels     default\n" ++
            "  2  Linux snapshots        2 sub-entries    limen snapshots\n" ++
            "  3  Windows                efi\n" ++
            "  4  Windows Boot Manager   efi_boot_entry\n",
        input,
    );
}

test "fuzz: the menu section draws one clean line per row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.fuzz({}, fuzzMenu, .{ .corpus = try fuzz_support.corpus(arena_state.allocator(), @src()) });
}

fn fuzzMenu(_: void, smith: *testing.Smith) anyerror!void {
    const max_rows = 8;
    var titles: [max_rows][40]u8 = undefined;
    var protocols: [max_rows][16]u8 = undefined;
    var default_buf: [20]u8 = undefined;
    var rows: [max_rows]limine_menu.Row = undefined;
    const row_count = smith.valueRangeAtMost(u8, 0, max_rows);
    var number: usize = 0;
    for (rows[0..row_count], titles[0..row_count], protocols[0..row_count], 0..) |*row, *title_buf, *protocol_buf, i| {
        const shape = smith.value(enum { entry, entry_protocol, directory, empty_block });
        const block: ?limine_menu.Block = if (smith.value(bool)) smith.value(limine_menu.Block) else null;
        const hidden = (shape == .entry or shape == .entry_protocol) and smith.value(bool);
        const title = title_buf[0..smith.valueRangeAtMost(u8, 0, title_buf.len)];
        for (title) |*c| c.* = smith.value(u8);
        const protocol = protocol_buf[0..smith.valueRangeAtMost(u8, 1, protocol_buf.len)];
        for (protocol) |*c| c.* = smith.value(u8);
        const numbered = shape != .empty_block and !hidden;
        if (numbered) number += 1 + smith.valueRangeAtMost(u8, 0, 3);
        row.* = .{
            .start = i,
            .number = if (numbered) number else null,
            .title = if (shape == .empty_block) "" else title,
            .kind = switch (shape) {
                .entry => .{ .entry = null },
                .entry_protocol => .{ .entry = protocol },
                .directory => .{ .directory = smith.valueRangeAtMost(u8, 1, 9) },
                .empty_block => .empty_block,
            },
            .block = if (shape == .empty_block) (block orelse .kernels) else block,
            .hidden = hidden,
            .default = smith.value(bool),
        };
    }
    const default_entry: ?[]const u8 = if (smith.value(bool)) default_buf[0..smith.slice(&default_buf)] else null;
    const menu: limine_menu.Menu = .{
        .rows = rows[0..row_count],
        .default_entry = default_entry,
        .remember_last_entry = smith.value(bool),
    };

    var buffer: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try renderMenu(&w, .{ .menu = menu });
    const output = w.buffered();

    var lines = std.mem.splitScalar(u8, output, '\n');
    var line_count: usize = 0;
    while (lines.next()) |line| {
        if (lines.peek() == null) {
            try testing.expectEqual(0, line.len);
            break;
        }
        line_count += 1;
        try testing.expect(std.mem.startsWith(u8, line, "menu") or std.mem.startsWith(u8, line, "  "));
        for (line) |c| try testing.expect(c >= 0x20 and c != 0x7f);
        try testing.expect(!std.mem.endsWith(u8, line, " "));
    }
    try testing.expectEqual(1 + @max(row_count, 1), line_count);
}
