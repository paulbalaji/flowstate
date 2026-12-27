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
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ include, "sqlite3.h" }) },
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

    // Use Apple's linker for the SDK's SQLite stubs, including arm64e SDKs.
    const tests = b.addTest(.{ .root_module = core, .emit_object = true });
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

    // Build the Swift side while Zig compiles. Captured output lets the steps overlap.
    const library = b.addSystemCommand(&.{ "Scripts/host.sh", "library" });
    library.expectExitCode(0);
    library.has_side_effects = true;
    const checks = b.addSystemCommand(&.{ "Scripts/host.sh", "checks" });
    checks.addFileArg(engine.getEmittedBin());
    checks.addFileArg(preview);
    checks.expectExitCode(0);
    checks.has_side_effects = true;
    checks.step.dependOn(&library.step);

    const app = b.addSystemCommand(&.{ "Scripts/host.sh", "app" });
    app.step.dependOn(&library.step);
    app.addFileArg(engine.getEmittedBin());
    app.addFileArg(preview);
    app.addFileArg(main.getEmittedBin());
    app.has_side_effects = true;
    b.getInstallStep().dependOn(&app.step);
    inline for (.{
        .{ "test", "Run engine tests, rendering parity and integration checks" },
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
        if (comptime std.mem.eql(u8, step[0], "test")) {
            cmd.step.dependOn(&run.step);
            cmd.step.dependOn(&checks.step);
        }
        b.step(step[0], step[1]).dependOn(&cmd.step);
    }
}
