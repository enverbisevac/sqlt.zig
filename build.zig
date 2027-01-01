const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("sqlt_zig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const unit_tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    // Kept out of `test` because it needs the system's libsqlite3.
    const integration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sqlite.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "sqlt_zig", .module = mod }},
        }),
    });
    integration_tests.root_module.linkSystemLibrary("sqlite3", .{});
    const integration_step = b.step("test-integration", "Run the tests against a real SQLite database");
    integration_step.dependOn(&b.addRunArtifact(integration_tests).step);

    const linux = b.resolveTargetQuery(.{
        .cpu_arch = b.graph.host.result.cpu.arch,
        .os_tag = .linux,
        .abi = .musl,
    });
    const coverage_tests = b.addTest(.{
        .name = "unit-tests",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = linux }),
        // So that kcov gets the same kind of debug information on every processor.
        .use_llvm = true,
    });
    const coverage = b.addSystemCommand(&.{"tools/coverage.sh"});
    coverage.addArtifactArg(coverage_tests);
    coverage.addArg("zig-out/coverage");
    coverage.setCwd(b.path("."));
    coverage.has_side_effects = true;
    const coverage_step = b.step("coverage", "Measure which lines the unit tests run (needs Docker)");
    coverage_step.dependOn(&coverage.step);

    const example = b.addExecutable(.{
        .name = "example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/list_users.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "sqlt_zig", .module = mod }},
        }),
    });
    const example_step = b.step("example", "Run the example");
    example_step.dependOn(&b.addRunArtifact(example).step);

    const fast_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/process.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "sqlt_zig", .module = fast_mod }},
        }),
    });
    const bench_step = b.step("bench", "Run the benchmarks (always ReleaseFast)");
    bench_step.dependOn(&b.addRunArtifact(bench).step);
}
