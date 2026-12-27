//! Build one kernel for the Python comparison tools, reusing it until its sources change.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const name = b.option([]const u8, "kernel", "Zig file without its extension") orelse return;
    const target = b.standardTargetOptions(.{});
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("{s}.zig", .{name})),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    module.linkSystemLibrary("z", .{});
    // JPEG XL tiles in ProRAW use the same ImageIO decoder as the app.
    if (target.result.os.tag == .macos) {
        module.linkFramework("ImageIO", .{});
        module.linkFramework("CoreGraphics", .{});
        module.linkFramework("CoreFoundation", .{});
        // RAW kernels share the app's Metal stages.
        const metal = b.addSystemCommand(&.{"bash"});
        metal.addFileArg(b.path("metal.sh"));
        metal.addFileArg(b.path("preview.metal"));
        metal.addFileArg(b.path("preview.m"));
        module.addObjectFile(metal.addOutputFileArg("preview.o"));
        module.linkFramework("Metal", .{});
        module.linkFramework("Foundation", .{});
    }
    const library = b.addLibrary(.{ .name = name, .linkage = .dynamic, .root_module = module });
    // Linux otherwise reports a missing symbol only when a tool loads the library.
    library.link_z_defs = true;
    b.installArtifact(library);
}
