const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Zig optimisation mode") orelse .safe;
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.apple_m1 },
        .os_tag = .macos,
        .os_version_min = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } },
    });
    const sdk = std.mem.trim(u8, b.run(&.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" }), " \n\r");
    const core = b.createModule(.{
        .root_source_file = b.path("Zig/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const include = b.pathJoin(&.{ sdk, "usr/include" });
    const sqlite = b.addTranslateC(.{
        .root_source_file = b.path("Zig/sqlite.h"),
        .target = target,
        .optimize = optimize,
    });
    sqlite.addIncludePath(.{ .cwd_relative = include });
    core.addImport("sqlite", sqlite.createModule());
    const engine = b.addObject(.{ .name = "grain", .root_module = core });
    // Reading JSON numbers needs 128-bit floats, which macOS has no helpers for.
    engine.bundle_compiler_rt = true;
    const main = b.addObject(.{ .name = "main", .root_module = b.createModule(.{
        .root_source_file = b.path("Zig/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });

    const metal = b.addSystemCommand(&.{"bash"});
    metal.addFileArg(b.path("Zig/metal.sh"));
    metal.addFileArg(b.path("Zig/preview.metal"));
    metal.addFileArg(b.path("Zig/preview.m"));
    const preview = metal.addOutputFileArg("preview.o");
    if (b.option([]const u8, "metallib", "Metal library from the tag's CI run")) |path| {
        metal.addFileArg(.{ .cwd_relative = path });
    }

    // Use Apple's linker for the SDK's SQLite stubs, including arm64e SDKs.
    const only = b.option([]const []const u8, "test-filter", "Run only the Zig tests whose names contain this") orelse &.{};
    const tests = b.addTest(.{ .root_module = core, .emit_object = true, .filters = only });
    // Zig 0.17.1 test-obj leaves quad-precision JSON conversions unresolved
    // even with -fcompiler-rt. Supply the runtime to Apple's linker directly.
    const runtime = b.addObject(.{ .name = "test-runtime", .root_module = b.createModule(.{
        .root_source_file = b.addWriteFiles().add("runtime.zig", ""),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    runtime.bundle_compiler_rt = true;
    const link = b.addSystemCommand(&.{ "xcrun", "clang", "-target", "arm64-apple-macos14", "-isysroot", sdk });
    link.addFileArg(tests.getEmittedBin());
    link.addFileArg(runtime.getEmittedBin());
    link.addFileArg(preview);
    link.addArgs(&.{ "-framework", "Metal", "-framework", "Foundation", "-framework", "ImageIO", "-framework", "CoreGraphics", "-framework", "CoreFoundation", "-lsqlite3", "-lxml2", "-lz", "-o" });
    const binary = link.addOutputFileArg("tests");
    const run = b.addSystemCommand(&.{"/usr/bin/env"});
    run.addFileArg(binary);
    run.has_side_effects = true;
    b.step("test-core", "Run Zig unit tests").dependOn(&run.step);

    // Swift needs the engine only to link, so its libraries compile while Zig does. Captured output lets the steps overlap.
    const library = script(b, &.{ "library", "--target", "Grain" });
    const host = script(b, &.{ "library", "--product", "FlowstateMac" });
    const icon = script(b, &.{"icon"});
    const checks = b.addSystemCommand(&.{ "Scripts/host.sh", "checks" });
    checks.addFileArg(engine.getEmittedBin());
    checks.addFileArg(preview);
    checks.expectExitCode(0);
    checks.has_side_effects = true;
    checks.step.dependOn(&library.step);
    b.step("checks", "Build the checks without running them").dependOn(&checks.step);

    // For CI's cache.
    const objects = b.step("objects", "Compile the engine");
    for ([_]std.Build.LazyPath{ engine.getEmittedBin(), main.getEmittedBin(), preview }) |file| file.addStepDependencies(objects);

    const app = b.addSystemCommand(&.{ "Scripts/host.sh", "app" });
    app.step.dependOn(&host.step);
    app.step.dependOn(&icon.step);
    app.addFileArg(engine.getEmittedBin());
    app.addFileArg(preview);
    app.addFileArg(main.getEmittedBin());
    app.has_side_effects = true;
    b.getInstallStep().dependOn(&app.step);

    // With the app, so that both have the same compiled library.
    const app_checks = b.addSystemCommand(&.{ "Scripts/host.sh", "app-checks" });
    app_checks.addFileArg(engine.getEmittedBin());
    app_checks.addFileArg(preview);
    app_checks.has_side_effects = true;
    app_checks.step.dependOn(&app.step);
    b.step("app-checks", "Build the app and the program that checks it").dependOn(&app_checks.step);

    // CI builds these with the app and runs them on another Mac.
    const tools = b.addSystemCommand(&.{ "Scripts/host.sh", "tools" });
    tools.addFileArg(engine.getEmittedBin());
    tools.addFileArg(preview);
    tools.has_side_effects = true;
    tools.step.dependOn(&app_checks.step);
    b.step("tools", "Build the app, its checks, the private renderer and the capture tool").dependOn(&tools.step);
    const cli = b.addSystemCommand(&.{ "Scripts/host.sh", "cli" });
    cli.addFileArg(engine.getEmittedBin());
    cli.addFileArg(preview);
    cli.has_side_effects = true;
    b.step("cli", "Build the standalone flowstate command").dependOn(&cli.step);
    inline for (.{
        .{ "test-host", "Run rendering parity and integration checks" },
        .{ "bench", "Benchmark Swift and Zig kernels" },
        .{ "workflow", "Measure import, preview and delivery on generated photographs" },
        .{ "timing", "Measure input to displayed frame in the app window" },
        .{ "screenshots", "Capture the documentation workspaces using demo photos" },
        .{ "render", "Run the private comparison renderer" },
    }) |step| {
        const cmd = b.addSystemCommand(&.{ "Scripts/host.sh", step[0] });
        cmd.addFileArg(engine.getEmittedBin());
        cmd.addFileArg(preview);
        cmd.addPassthruArgs();
        cmd.has_side_effects = true;
        const named = b.step(step[0], step[1]);
        named.dependOn(&cmd.step);
        if (comptime std.mem.eql(u8, step[0], "test-host")) {
            cmd.step.dependOn(&checks.step);
            const both = b.step("test", "Run every test of the engine and the app");
            both.dependOn(&run.step);
            both.dependOn(named);
        }
    }
}

fn script(b: *std.Build, arguments: []const []const u8) *std.Build.Step.Run {
    const command = b.addSystemCommand(&.{"Scripts/host.sh"});
    command.addArgs(arguments);
    command.expectExitCode(0);
    command.has_side_effects = true;
    return command;
}
