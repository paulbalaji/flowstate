fn luma(pixel: []const u8) f64 {
    return (0.2126 * @as(f64, @floatFromInt(pixel[0])) +
        0.7152 * @as(f64, @floatFromInt(pixel[1])) +
        0.0722 * @as(f64, @floatFromInt(pixel[2]))) / 255;
}

pub export fn sg_preview_numbers(pixels: [*]const u8, width: usize, height: usize, row_bytes: usize, bins: *[768]u32) f64 {
    bins.* = @splat(0);
    var energy: f64 = 0;
    for (0..height) |y| {
        for (0..width) |x| {
            const start = y * row_bytes + x * 4;
            const pixel = pixels[start..][0..4];
            for (0..3) |channel| bins[channel * 256 + pixel[channel]] += 1;
            const light = luma(pixel);
            if (x > 0) {
                const dx = light - luma(pixels[start - 4 ..][0..4]);
                energy += dx * dx;
            }
            if (y > 0) {
                const dy = light - luma(pixels[start - row_bytes ..][0..4]);
                energy += dy * dy;
            }
        }
    }
    const neighbours = height * (width - 1) + width * (height - 1);
    return if (neighbours == 0) 0 else energy / @as(f64, @floatFromInt(neighbours));
}
