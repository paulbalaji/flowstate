//! Build one kernel for the Python comparison tools, reusing it until its sources change.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const name = b.option([]const u8, "kernel", "Zig file without its extension") orelse return;
    const module = b.createModule(.{
        .root_source_file = b.path(b.fmt("{s}.zig", .{name})),
        .target = b.graph.host,
        .optimize = .safe,
        .link_libc = true,
    });
    // JPEG XL tiles in ProRAW use the same ImageIO decoder as the app.
    if (b.graph.host.result.os.tag == .macos) {
        module.linkFramework("ImageIO", .{});
        module.linkFramework("CoreGraphics", .{});
        module.linkFramework("CoreFoundation", .{});
    }
    if (std.mem.eql(u8, name, "preview")) {
        const metal = b.addSystemCommand(&.{ "xcrun", "clang", "-target", "arm64-apple-macos14", "-fobjc-arc", "-O2", "-c" });
        metal.addFileArg(b.path("preview.m"));
        metal.addArg("-o");
        module.addObjectFile(metal.addOutputFileArg("preview.o"));
        module.linkFramework("Metal", .{});
        module.linkFramework("Foundation", .{});
    }
    b.installArtifact(b.addLibrary(.{ .name = name, .linkage = .dynamic, .root_module = module }));
}
