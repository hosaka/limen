const std = @import("std");
const build_options = @import("build_options");

pub fn main(init: std.process.Init) !void {
    _ = init;
}

test "build options carry the version" {
    try std.testing.expectEqualStrings("0.1.0", build_options.version);
}

test {}
