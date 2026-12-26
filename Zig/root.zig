comptime {
    _ = @import("portable.zig");
    _ = @import("catalogue.zig");
    _ = @import("sdr_profile.zig");
    _ = @import("raw_develop.zig");
    _ = @import("raw_support.zig");
    _ = @import("lens_corrections.zig");
    _ = @import("meter.zig");
    _ = @import("raw_window.zig");
    _ = @import("r6_render.zig");
}

test {
    _ = @import("iphone_contrast_probe.zig");
}
