comptime {
    _ = @import("histogram.zig");
    _ = @import("render.zig");
    _ = @import("crop_frame.zig");
    _ = @import("dng_warp.zig");
    _ = @import("iphone_import.zig");
    _ = @import("warp_probe.zig");
    _ = @import("nikon_warp.zig");
    _ = @import("sony_ca.zig");
    _ = @import("curve.zig");
    _ = @import("shortcut.zig");
    _ = @import("layout.zig");
    _ = @import("flag_ink.zig");
    _ = @import("slider.zig");
    _ = @import("workspace.zig");
    _ = @import("selection.zig");
    _ = @import("compare.zig");
    _ = @import("capture.zig");
    _ = @import("recovery.zig");
    _ = @import("folders.zig");
    _ = @import("delivery.zig");
    _ = @import("colour.zig");
    _ = @import("gray_mix.zig");
    _ = @import("projects.zig");
}

test {
    _ = @import("film.zig");
    _ = @import("sdr_profile.zig");
    _ = @import("raw_develop.zig");
    _ = @import("r6_render.zig");
    _ = @import("r6_mosaic.zig");
    _ = @import("cr2_render.zig");
    _ = @import("profile_probe.zig");
    _ = @import("profile_render.zig");
    _ = @import("dng_gain_map.zig");
    _ = @import("arw2_render.zig");
    _ = @import("enhanced_profile.zig");
    _ = @import("colour_detail.zig");
    _ = @import("canon_color_detail.zig");
    _ = @import("mono_detail.zig");
}
