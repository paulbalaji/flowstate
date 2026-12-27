comptime {
    _ = @import("portable.zig");
    _ = @import("catalogue.zig");
    _ = @import("model.zig");
    _ = @import("jobs.zig");
    _ = @import("edits.zig");
    _ = @import("sdr_profile.zig");
    _ = @import("raw_develop.zig");
    _ = @import("rgb_develop.zig");
    _ = @import("raw_support.zig");
    _ = @import("preview.zig");
    _ = @import("preset.zig");
    _ = @import("r6_render.zig");
}

test {
    _ = @import("iphone_contrast_probe.zig");
}
