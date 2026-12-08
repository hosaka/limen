const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const layout = @import("layout.zig");
const limine_conf = @import("limine_conf.zig");
const kernels_block = @import("kernels.zig");

pub const EfiBinary = struct { name: []const u8, package_bytes: []const u8, differs: bool };

pub const SyncInput = struct {
    conf_text: []const u8,
    macro_name: []const u8,
    title: []const u8,
    discovery: layout.Discovery,
    efi: []const EfiBinary,
};

pub const Plan = struct {
    efi_updates: []const EfiBinary,
    current_conf: []const u8,
    new_conf: ?[]const u8,
    kernels: []const layout.Kernel,
    skipped: []const layout.Kernel,
};

pub const Problem = union(enum) { conf: limine_conf.Problem, no_kernels };
pub const Result = union(enum) { ok: Plan, problem: Problem };

pub fn planSync(arena: Allocator, input: SyncInput) Allocator.Error!Result {
    const parsed = switch (limine_conf.parse(input.conf_text, input.macro_name)) {
        .ok => |parsed| parsed,
        .problem => |problem| return .{ .problem = .{ .conf = problem } },
    };
    if (input.discovery.kernels.len == 0) return .{ .problem = .no_kernels };

    var entries: std.Io.Writer.Allocating = .init(arena);
    const title = try limine_conf.sanitizeLine(arena, input.title);
    kernels_block.renderEntries(&entries.writer, title, input.macro_name, input.discovery.kernels) catch return error.OutOfMemory;
    const text = try limine_conf.replaceKernelsBlock(arena, input.conf_text, parsed, entries.written());

    var efi_updates: std.ArrayList(EfiBinary) = .empty;
    for (input.efi) |binary| {
        if (binary.differs) try efi_updates.append(arena, binary);
    }

    return .{ .ok = .{
        .efi_updates = efi_updates.items,
        .current_conf = input.conf_text,
        .new_conf = if (std.mem.eql(u8, text, input.conf_text)) null else text,
        .kernels = input.discovery.kernels,
        .skipped = input.discovery.skipped,
    } };
}

const block_head = "# BEGIN limen kernels\n# written by limen, edits are overwritten\n";
const entry_6_18_67 =
    "/Linux\n    comment: kernel 6.18.67_1\n    protocol: linux\n    path: boot():/vmlinuz-6.18.67_1\n" ++
    "    module_path: boot():/initramfs-6.18.67_1.img\n    cmdline: ${CMDLINE}\n";
const conf_prefix = "timeout: 3\n${CMDLINE}=root=UUID=x rw\n";
const conf_suffix = "# END limen kernels\n/Windows\n";

const kernel: layout.Kernel = .{
    .version = "6.18.67_1",
    .vmlinuz = .{ .name = "vmlinuz-6.18.67_1", .size = 1 },
    .initramfs = .{ .name = "initramfs-6.18.67_1.img", .size = 1 },
};

fn syncInput(conf_text: []const u8, discovery: layout.Discovery, efi: []const EfiBinary) SyncInput {
    return .{ .conf_text = conf_text, .macro_name = "CMDLINE", .title = "Linux", .discovery = discovery, .efi = efi };
}

test "unchanged text plans nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ entry_6_18_67 ++ conf_suffix;
    const plan = (try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &.{}))).ok;
    try testing.expect(plan.new_conf == null);
    try testing.expectEqual(0, plan.efi_updates.len);
    try testing.expectEqualStrings(conf, plan.current_conf);
}

test "changed text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ "old\n" ++ conf_suffix;
    const plan = (try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &.{}))).ok;
    try testing.expectEqualStrings(conf_prefix ++ block_head ++ entry_6_18_67 ++ conf_suffix, plan.new_conf.?);
    try testing.expectEqualStrings(conf, plan.current_conf);
    try testing.expectEqual(1, plan.kernels.len);
}

test "no kernels is a problem, also when some were skipped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = conf_prefix ++ block_head ++ conf_suffix;
    const result = try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{}, .skipped = &.{kernel} }, &.{}));
    try testing.expectEqual(Problem.no_kernels, result.problem);
}

test "conf problems pass through" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const conf = "timeout: 3\n" ++ block_head ++ conf_suffix;
    const result = try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &.{}));
    try testing.expectEqual(.missing_macro, result.problem.conf);
}

test "only differing EFI binaries are planned" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const efi = [_]EfiBinary{
        .{ .name = "BOOTX64.EFI", .package_bytes = "x64", .differs = true },
        .{ .name = "BOOTIA32.EFI", .package_bytes = "ia32", .differs = false },
    };
    const conf = conf_prefix ++ block_head ++ entry_6_18_67 ++ conf_suffix;
    const plan = (try planSync(arena_state.allocator(), syncInput(conf, .{ .kernels = &.{kernel}, .skipped = &.{} }, &efi))).ok;
    try testing.expectEqual(1, plan.efi_updates.len);
    try testing.expectEqualStrings("BOOTX64.EFI", plan.efi_updates[0].name);
}
