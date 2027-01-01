const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "fragile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    const run_step = b.step("run", "Run fragile");
    run_step.dependOn(&run_cmd.step);

    // Tests (run from src root to allow relative imports)
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);

    // Smoke tests. The suite starts a server and drives it over a socket, so
    // the step hands over to it rather than rebuilding that work in Zig: a
    // proof about bytes on a socket stays where it can see one.
    //
    // The binary is built here, at the optimize mode the suite has always run
    // against, and the script is told not to build one of its own. A zig build
    // nested inside a zig build blocks forever on the cache lock this one
    // already holds.
    const smoke_exe = b.addExecutable(.{
        .name = "fragile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
        }),
    });

    const smoke_cmd = b.addSystemCommand(&.{ "sh", "smoke.sh" });
    smoke_cmd.setCwd(b.path("."));
    smoke_cmd.setEnvironmentVariable("FRAGILE_NO_BUILD", "1");
    smoke_cmd.has_side_effects = true;
    smoke_cmd.step.dependOn(&b.addInstallArtifact(smoke_exe, .{}).step);

    const smoke_step = b.step("smoke", "Run smoke tests");
    smoke_step.dependOn(&smoke_cmd.step);
}
