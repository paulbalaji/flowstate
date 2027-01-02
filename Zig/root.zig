comptime {
    _ = @import("portable.zig");
    _ = @import("focus_area.zig");
    _ = @import("project.zig");
    _ = @import("classic.zig");
    _ = @import("model.zig");
    _ = @import("bursts.zig");
    _ = @import("jobs.zig");
    _ = @import("jpeg_encode.zig");
    _ = @import("export_size.zig");
    _ = @import("edits.zig");
    _ = @import("sdr_profile.zig");
    _ = @import("raw_develop.zig");
    _ = @import("raw_preview_file.zig");
    _ = @import("rgb_develop.zig");
    _ = @import("pages.zig");
    _ = @import("spots.zig");
    _ = @import("spot_edit.zig");
    _ = @import("raw_support.zig");
    _ = @import("dng_digest.zig");
    _ = @import("lens_corrections.zig");
    _ = @import("meter.zig");
    _ = @import("raw_meter.zig");
    _ = @import("region.zig");
    _ = @import("preview.zig");
    _ = @import("preview_numbers.zig");
    _ = @import("auto_perspective.zig");
    _ = @import("preset.zig");
    _ = @import("mask_edit.zig");
    _ = @import("dng_xmp.zig");
    _ = @import("r6_render.zig");
    _ = @import("double.zig");
    _ = @import("double_sheet.zig");
    _ = @import("panorama.zig");
    _ = @import("picture_light.zig");
}

test {
    _ = @import("film.zig");
    _ = @import("film_profile.zig");
    _ = @import("panorama_seams.zig");
    _ = @import("panorama_align.zig");
    _ = @import("sift.zig");
    _ = @import("mask_range.zig");
    _ = @import("dng_reader.zig");
    _ = @import("iphone_contrast_probe.zig");
    _ = @import("raf_stripes.zig");
    _ = @import("xtrans.zig");
    _ = @import("sample_readers.zig");
    _ = @import("mix_readers.zig");
    _ = @import("clean.zig");
    _ = @import("clean_mix.zig");
    _ = @import("colour_difference.zig");
    _ = @import("stale.zig");
}
