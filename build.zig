const std = @import("std");
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);
    options.addOptionPathDirectory("dist_dir", b.path("dist"));
    options.addOptionPathDirectory("testdata_dir", b.path("testdata"));
    options.addOptionPathDirectory("fuzz_corpus_dir", b.path("test/fuzz/corpus"));

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addOptions("build_options", options);
    mod.addAnonymousImport("limen_icon_16_svg", .{ .root_source_file = b.path("assets/limen-icon-16.svg") });

    const exe = b.addExecutable(.{ .name = "limen", .root_module = mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run limen").dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    // The golden cases read testdata/ at run time, which the build cache does not track.
    run_tests.has_side_effects = true;
    b.step("test", "Run unit tests").dependOn(&run_tests.step);

    const fuzz_tests = b.addTest(.{
        .root_module = mod,
        .filters = &.{"fuzz: "},
        // Only the LLVM backend records the coverage the fuzzer steers by.
        .use_llvm = true,
    });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    // The saved inputs are read at run time, which the build cache does not track.
    run_fuzz_tests.has_side_effects = true;
    b.step("fuzz", "Run the fuzz tests, add --fuzz to fuzz them").dependOn(&run_fuzz_tests.step);
}
