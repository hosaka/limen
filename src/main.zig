const std = @import("std");
const build_options = @import("build_options");
const cli = @import("cli.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    const exit_code: u8 = switch (try cli.parse(arena, args[1..])) {
        .help => blk: {
            try stdout.writeAll(cli.help_text);
            break :blk 0;
        },
        .version => blk: {
            try stdout.print("limen {s}\n", .{build_options.version});
            break :blk 0;
        },
        .usage_error => |message| blk: {
            try stderr.print("limen: {s}\nRun 'limen --help' for usage.\n", .{message});
            break :blk 2;
        },
        .run => |invocation| blk: {
            try stderr.print("limen: {s} is not implemented yet\n", .{@tagName(invocation.command)});
            break :blk 1;
        },
    };

    try stdout.flush();
    try stderr.flush();
    std.process.exit(exit_code);
}

test "build options carry the version" {
    try std.testing.expectEqualStrings("0.1.0", build_options.version);
}

test {
    _ = @import("cli.zig");
}
