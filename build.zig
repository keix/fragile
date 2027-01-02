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

    // Smoke tests: the wire proof. It starts a server and drives it over a real
    // socket, so it is a program that hands over to the kernel, not a unit test.
    // The server is built at ReleaseFast, the mode the proof has always run
    // against; the harness spawns that binary and connects to it.
    const smoke_server = b.addExecutable(.{
        .name = "fragile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
        }),
    });

    const wire = b.addExecutable(.{
        .name = "wire",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/wire.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // The harness reads the source of truth for Coverage -- the Status enum,
    // the media table, the parser's error sets -- through one re-export module,
    // because a test file cannot @import up into src/ and a file may belong to
    // only one module.
    wire.root_module.addImport("fragile", b.createModule(.{
        .root_source_file = b.path("src/http/proof.zig"),
        .target = target,
        .optimize = optimize,
    }));

    const wire_run = b.addRunArtifact(wire);
    wire_run.setCwd(b.path("."));
    wire_run.has_side_effects = true;
    wire_run.step.dependOn(&b.addInstallArtifact(smoke_server, .{}).step);

    const smoke_step = b.step("smoke", "Run the wire proof");
    smoke_step.dependOn(&wire_run.step);

    // The gate as one step: the unit tests, the wire proof, and a format check.
    // CI runs `zig build gate` under the pinned compiler; it is the same gate a
    // release is cut against, so the enforcement lives here, not in a script.
    const fmt_check = b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("build.zig"), b.path("test") },
        .check = true,
    });
    const gate_step = b.step("gate", "Run the full gate: tests, wire proof, fmt");
    gate_step.dependOn(&run_tests.step);
    gate_step.dependOn(&wire_run.step);
    gate_step.dependOn(&fmt_check.step);
}
