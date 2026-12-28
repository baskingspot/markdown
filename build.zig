const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The one exported module. Everything below is a developer step, so a
    // consumer's fetch graph stops at this module.
    const mod = b.addModule("markdown", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (b.pkg_hash.len != 0) return;

    // testingx provides the test runner and fuzzBytes. It is lazy because
    // only the root build uses it; a consumer never fetches it. On the first
    // configure pass it is not fetched yet, dependencyLazy returns
    // LazyDependencyNeeded, and the build runner fetches it and reruns.
    const testingx = try b.dependencyLazy("testingx", .{ .target = target });
    const runner: std.Build.Step.Compile.TestRunner = .{
        .path = testingx.path("src/runner.zig"),
        .mode = .simple,
    };

    const test_step = b.step("test", "Run the unit, table, conformance, and fuzz-replay tests");
    const fuzz_step = b.step("fuzz", "Fuzz the parser's event-stream properties with --fuzz=N");

    const unit_tests = b.addTest(.{ .root_module = mod, .test_runner = runner });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    // The table tests import the generated modules directly instead of
    // widening the public API.
    const entities_mod = b.createModule(.{
        .root_source_file = b.path("src/entities.zig"),
        .target = target,
        .optimize = optimize,
    });
    const unicode_mod = b.createModule(.{
        .root_source_file = b.path("src/unicode.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tables_mod = b.createModule(.{
        .root_source_file = b.path("test/tables.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "entities", .module = entities_mod },
            .{ .name = "unicode", .module = unicode_mod },
        },
    });
    const tables_tests = b.addTest(.{ .root_module = tables_mod, .test_runner = runner });
    test_step.dependOn(&b.addRunArtifact(tables_tests).step);

    const conformance_mod = b.createModule(.{
        .root_source_file = b.path("test/conformance.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "markdown", .module = mod }},
    });
    const conformance_tests = b.addTest(.{ .root_module = conformance_mod, .test_runner = runner });
    test_step.dependOn(&b.addRunArtifact(conformance_tests).step);

    const limits_mod = b.createModule(.{
        .root_source_file = b.path("test/limits.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "markdown", .module = mod }},
    });
    const limits_tests = b.addTest(.{ .root_module = limits_mod, .test_runner = runner });
    test_step.dependOn(&b.addRunArtifact(limits_tests).step);

    const extensions_mod = b.createModule(.{
        .root_source_file = b.path("test/extensions.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "markdown", .module = mod }},
    });
    const extensions_tests = b.addTest(.{ .root_module = extensions_mod, .test_runner = runner });
    test_step.dependOn(&b.addRunArtifact(extensions_tests).step);

    const examples_mod = b.createModule(.{
        .root_source_file = b.path("docs/examples/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "markdown", .module = mod }},
    });
    const examples_tests = b.addTest(.{ .root_module = examples_mod, .test_runner = runner });
    test_step.dependOn(&b.addRunArtifact(examples_tests).step);

    // The fuzz test replays its seed corpus under the testingx runner, and
    // mutates the same target under the built-in fuzzer. Mutation needs the
    // built-in runner and LLVM, so only the opt-in fuzz step uses them.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("test/fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "markdown", .module = mod },
            .{ .name = "testingx", .module = testingx.module("testingx") },
        },
    });
    const replay = b.addTest(.{ .root_module = fuzz_mod, .test_runner = runner });
    test_step.dependOn(&b.addRunArtifact(replay).step);
    const mutation = b.addTest(.{ .root_module = fuzz_mod, .use_llvm = true });
    fuzz_step.dependOn(&b.addRunArtifact(mutation).step);

    // Benchmarks need their own optimized build of the sources: `mod` follows
    // the -Doptimize mode, Debug by default. The suite root imports the files
    // by path, so it can time the passes and tables that are not public.
    if (b.lazyImport(@This(), "testingx")) |testingx_build| {
        const run_bench = testingx_build.addBench(b, .{
            .module = testingx.module("testingx"),
            .root_source_file = b.path("src/bench.zig"),
            .imports = &.{.{
                .name = "spec.txt",
                .module = b.createModule(.{
                    .root_source_file = b.path("test/commonmark/spec.txt"),
                }),
            }},
            .target = target,
        });
        run_bench.addPassthruArgs();
        const bench_step = b.step("bench", "Run the benchmarks; args pass through after --");
        bench_step.dependOn(&run_bench.step);
    }

    // The developer driver behind tools/check_differential.py and
    // tools/pathological.py. Not part of the package.
    const render_mod = b.createModule(.{
        .root_source_file = b.path("tools/render.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "markdown", .module = mod }},
    });
    const render_exe = b.addExecutable(.{
        .name = "markdown-render",
        .root_module = render_mod,
    });
    const render_step = b.step(
        "render",
        "Build the developer renderer as zig-out/bin/markdown-render",
    );
    render_step.dependOn(&b.addInstallArtifact(render_exe, .{}).step);
}
