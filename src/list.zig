const std = @import("std");
const testing = std.testing;
const esp = @import("esp.zig");
const layout = @import("layout.zig");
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
}

// A description is free text from info.xml: a control character would break the row.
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
