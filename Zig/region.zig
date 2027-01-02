//! A window on the export, in upright photo coordinates. Never treat the
//! viewport as a new crop: it has neither its own noise floor nor grain field.
const std = @import("std");
const wrap = @import("sample.zig").wrap;
const d = @import("develop.zig");
const raw = @import("raw_develop.zig");
const rgb = @import("rgb_develop.zig");
const sdr = @import("sdr_profile.zig");
const geometry = @import("geometry.zig");
const preview = @import("preview.zig");
const noise = @import("noise.zig");
const Mix = @import("clean_mix.zig").Mix;
const allocator = std.heap.page_allocator;
const Pixel = [4]u16;
pub const Size = [2]usize;

pub const Rect = extern struct {
    x: usize = 0,
    y: usize = 0,
    width: usize,
    height: usize,

    pub fn expanded(r: Rect, canvas: Size, margin: usize) Rect {
        const x = r.x -| margin;
        const y = r.y -| margin;
        return .{ .x = x, .y = y, .width = @min(canvas[0], r.x + r.width + margin) - x, .height = @min(canvas[1], r.y + r.height + margin) - y };
    }

    // Both softening passes read past the visible grain. Expand in
    // output coordinates before mapping the rectangle back to the sensor.
    pub fn withGrain(r: Rect, plan: geometry.Plan, edge: usize, s: d.Settings) !Rect {
        if (s.grain == 0) return r; // a film's own grain never softens
        const grain = try @import("grain.zig").Plan.init(plan.grain_edge, edge, s, false);
        return r.expanded(.{ plan.width, plan.height }, 2 * @as(usize, @intFromFloat(@ceil(grain.radius))));
    }

    fn picture(r: Rect, canvas: Size) !d.Picture {
        return r.wrap(canvas, try allocator.alloc(f32, r.width * r.height * 3));
    }

    fn wrap(r: Rect, canvas: Size, pixels: []f32) d.Picture {
        return .{
            .origin = .{ r.x, r.y },
            .canvas = canvas,
            .width = r.width,
            .height = r.height,
            .full_long_edge = @max(canvas[0], canvas[1]),
            .pixels = pixels,
        };
    }

    fn point(p: geometry.Plan, x: usize, y: usize) ?geometry.Point {
        const v = @max(0.5, p.size[1] - @as(f64, @floatFromInt(p.height - y)) + 0.5);
        const u = @min(p.size[0] - 0.5, @as(f64, @floatFromInt(x)) + 0.5);
        return p.sourcePoint(u, v, true);
    }

    pub fn holds(r: Rect, other: Rect) bool {
        return other.x >= r.x and other.y >= r.y and other.x + other.width <= r.x + r.width and other.y + other.height <= r.y + r.height;
    }

    // Plan.init keeps the projective denominator positive. Before lens
    // distortion each coordinate reaches its extremes at the corners.
    // The radial factor is monotone in distance. Bound it on small boxes
    // to include curved edges and all subpixel taps of a reduced output.
    pub fn source(r: Rect, p: geometry.Plan, canvas: Size) Rect {
        const Point = geometry.Point;
        var low: Point = .{ @floatFromInt(canvas[0]), @floatFromInt(canvas[1]) };
        var high: Point = @splat(0);
        const stride = if (p.distortion == 0) @max(r.width, r.height) else 128;
        var y = r.y;
        while (y < r.y + r.height) : (y += stride) {
            var x = r.x;
            while (x < r.x + r.width) : (x += stride) {
                var a = p.centre;
                var b = -p.centre;
                for ([_]usize{ y, @min(y + stride, r.y + r.height) }) |j| {
                    const v = std.math.clamp(p.size[1] - @as(f64, @floatFromInt(p.height - j)) * p.step[1], 0, p.size[1]);
                    for ([_]usize{ x, @min(x + stride, r.x + r.width) }) |i| {
                        const u = @min(p.size[0], @as(f64, @floatFromInt(i)) * p.step[0]);
                        const q = @import("perspective.zig").map(&p.inverse, .{ u, v }) - p.centre;
                        a = @min(a, q);
                        b = @max(b, q);
                    }
                }
                const near = @max(@as(Point, @splat(0)), @max(a, -b));
                const far = @max(@abs(a), @abs(b));
                for ([_]Point{ near, far }) |delta| {
                    const radius = @min(1, @sqrt(@reduce(.Add, delta * delta)) * p.inv_radius);
                    const factor: Point = @splat(1 + p.distortion * (1 - radius) * (1 - radius) * (1 + 2 * radius));
                    low = @min(low, p.centre + a * factor);
                    high = @max(high, p.centre + b * factor);
                }
            }
        }
        return bounds(low, high, canvas);
    }

    fn bounds(low: geometry.Point, high: geometry.Point, canvas: Size) Rect {
        const bounded = @as(geometry.Point, .{ @floatFromInt(canvas[0] - 1), @floatFromInt(canvas[1] - 1) });
        const a = @max(@as(geometry.Point, @splat(0)), @min(bounded, low - @as(geometry.Point, @splat(0.5))));
        const b = @max(a, @min(bounded, high + @as(geometry.Point, @splat(0.5))));
        const x: usize = @intFromFloat(a[0]);
        const y: usize = @intFromFloat(a[1]);
        return .{ .x = x, .y = y, .width = @as(usize, @intFromFloat(b[0])) + 1 - x, .height = @as(usize, @intFromFloat(b[1])) + 1 - y };
    }
};

// Keep at most one developed original. No borrowed settings, curve
// points or camera pointers survive a call. Keep the whole-photo noise
// estimate too, since the next section may lie far from the sample grid.
pub const Scene = extern struct {
    pixels: ?[*]f32 = null,
    rect: Rect = .{ .width = 0, .height = 0 },
    floor: f32 = 0,
    whole: bool = false,

    fn restore(slot: *Scene, original: Original, src: *d.Picture, r: Rect) bool {
        const pixels = slot.pixels orelse return false;
        const area = slot.rect;
        if (!area.holds(r)) {
            sg_scene_release(slot);
            return false;
        }
        const part = area.wrap(src.canvas.?, pixels[0 .. area.width * area.height * 3]);
        extract(part, src);
        original.attach(src);
        src.noise_floor = slot.floor;
        return true;
    }

    fn nearby(size: Size, r: Rect, local: bool) ?Rect {
        const budget = size[0] * size[1] / 4;
        if (r.width * r.height >= budget) return null;
        // If the last stages run locally, limit speculative work to
        // half a view beyond each edge.
        const next = r.expanded(size, @min(r.width, r.height) / 2);
        if (local and next.width * next.height <= budget) return next;
        // Leave space to pan horizontally even on a wide display. Shift
        // unused margin back into the picture when close to an edge.
        const w = @min(size[0], @max(size[0] / 2, 2 * r.width), budget / r.height);
        const h = @min(size[1], budget / w);
        return .{
            .x = @min(size[0] - w, r.x -| ((w - r.width) / 2)),
            .y = @min(size[1] - h, r.y -| ((h - r.height) / 2)),
            .width = w,
            .height = h,
        };
    }

    fn save(slot: *Scene, work: *d.Picture, nearby_rect: ?Rect, floor: ?f32) void {
        const size = work.canvas.?;
        if (slot.whole and work.width == size[0] and work.height == size[1]) {
            // Transfer ownership only when a wide filter needed every pixel.
            slot.rect = .{ .width = work.width, .height = work.height };
            slot.pixels = work.pixels.ptr;
            work.pixels = &.{};
        } else {
            const rect = nearby_rect orelse return;
            var part = rect.picture(size) catch return;
            extract(work.*, &part);
            slot.rect = rect;
            slot.pixels = part.pixels.ptr;
        }
        slot.floor = floor orelse 0;
    }
};

pub export fn sg_scene_release(scene: *Scene) void {
    if (scene.pixels) |pixels| allocator.free(pixels[0 .. scene.rect.width * scene.rect.height * 3]);
    scene.* = .{ .whole = scene.whole };
}

pub const Original = union(enum) {
    camera: raw.Source,
    picture: struct { pixels: []const Pixel, settings: rgb.Settings },

    fn coordinate(i: usize, side: usize, origin: usize, grid: bool) usize {
        return if (grid) ((i | 1) * (side - 1)) / 64 + i % 2 else i + origin;
    }

    // These pointers belong to the current request, even on a cache hit.
    fn attach(self: Original, pic: *d.Picture) void {
        switch (self) {
            .camera => |src| {
                pic.camera = .{ .meter = src.frame.meter, .source = src };
                pic.cancelled = src.settings.cancelled;
            },
            .picture => |src| pic.cancelled = src.settings.cancelled,
        }
    }

    fn read(self: Original, pic: *d.Picture, grid: bool) !void {
        self.attach(pic);
        const size = pic.canvas orelse Size{ pic.width, pic.height };
        const n = pic.width * pic.height;
        switch (self) {
            .camera => |src| {
                const frame = src.frame;
                if (pic.canvas != null and preview.nativeAvailable(frame)) return preview.profileSection(frame, src.settings, pic, grid);
                // A masked export can arrive on a small worker stack.
                // Reserve the CPU tables only when we actually use them.
                const response = try allocator.create(raw.ProfileTables);
                defer allocator.destroy(response);
                var job = try raw.profileJob(frame, src.settings, response, pic.rows(0, pic.height), null);
                if (pic.canvas == null) {
                    try job.render();
                    return frame.rotation.apply(sdr.Linear, pic.rows(0, pic.height), job.width);
                }
                // A spatial response needs the sensor index, even for a
                // narrow section or the sparse noise grid. Repacking the
                // samples first would restart the map at every section.
                if (job.start != null or job.codes.headroom() != 1) {
                    for (0..pic.height) |j| {
                        const y = coordinate(j, size[1], pic.origin[1], grid);
                        for (pic.rows(j, j + 1), 0..) |*pixel, i| {
                            const x = coordinate(i, size[0], pic.origin[0], grid);
                            const index = frame.sensorIndex(x, y);
                            pixel.* = try job.extended(index, try job.develop(index));
                        }
                    }
                    return;
                }
                if (!grid and frame.rotation == .none and pic.width == size[0]) {
                    job.camera = frame.colour.storage[pic.origin[1] * pic.width ..][0..n];
                    return job.render();
                }
                const samples = try allocator.alloc(@import("sample.zig").Camera, n);
                defer allocator.free(samples);
                for (0..pic.height) |j| {
                    const y = coordinate(j, size[1], pic.origin[1], grid);
                    const row = samples[j * pic.width ..][0..pic.width];
                    if (!grid and frame.rotation == .none) {
                        @memcpy(row, frame.colour.storage[y * size[0] + pic.origin[0] ..][0..pic.width]);
                    } else for (row, 0..) |*dst, i| {
                        const x = coordinate(i, size[0], pic.origin[0], grid);
                        dst.* = frame.colour.storage[frame.sensorIndex(x, y)];
                    }
                }
                job.rotation = .none; // Samples are already upright.
                job.camera = samples;
                job.width = pic.width;
                try job.render();
            },
            .picture => |src| {
                const section = grid or n != src.pixels.len;
                const samples: []Pixel = if (section) try allocator.alloc(Pixel, n) else &.{};
                defer if (section) allocator.free(samples);
                if (section) {
                    for (0..pic.height) |j| {
                        const y = coordinate(j, size[1], pic.origin[1], grid);
                        for (samples[j * pic.width ..][0..pic.width], 0..) |*dst, i| {
                            const x = coordinate(i, size[0], pic.origin[0], grid);
                            dst.* = src.pixels[y * size[0] + x];
                        }
                    }
                }
                var response: @import("develop_tone.zig").Table = undefined;
                const ev = src.settings.exposure_ev;
                if (ev > 0) rgb.buildExposure(&response, ev);
                const job = rgb.Source{ .film = if (src.settings.develop) |dev| dev.film else .{}, .pixels = if (section) samples else src.pixels, .light = try rgb.lighting(src.settings), .exposure = @floatCast(ev), .response = if (ev > 0) &response else null };
                try d.parallel(pic, &job, rgb.Source.rows);
                if (src.settings.profile) |profile| try d.apply(pic, profile.*, allocator);
            },
        }
    }

    // Reuse the working RGB plane. Only one channel needs to survive
    // while the other side goes through the same edits up to B&W Mix.
    pub fn partialPrint(self: Original, pic: *d.Picture, s: d.Settings, grid: bool, noise_mix: ?*const Mix) !void {
        const Partial = @import("grey_mix.zig").Partial;
        const mix = Partial{ .profile = s.film, .plain = try allocator.alloc(f32, pic.width * pic.height) };
        defer allocator.free(mix.plain);
        defer self.attach(pic);
        var side = self;
        var edits = s;
        switch (side) {
            inline else => |*src| src.settings.develop = &edits,
        }
        edits.film = .{};
        if (noise_mix != null) try side.readPiece(pic, noise_mix) else try side.read(pic, grid);
        try d.applyRange(pic, edits, allocator, null, .calibration, .calibration, .regions);
        try d.parallel(pic, mix, Partial.save);
        edits.film = s.film;
        edits.film.strength = 1;
        if (noise_mix != null) try side.readPiece(pic, noise_mix) else try side.read(pic, grid);
        try d.applyRange(pic, edits, allocator, null, .calibration, .calibration, .regions);
        try d.parallel(pic, mix, Partial.finish);
    }

    // The piece has its own sensor margin. Only the profile sees that origin.
    // All subsequent passes work in upright coordinates on the full canvas.
    fn readPiece(self: Original, pic: *d.Picture, mix: ?*const Mix) !void {
        const origin = pic.origin;
        var piece = try preview.piece(self.camera.frame, mix, .{ .x = origin[0], .y = origin[1], .width = pic.width, .height = pic.height });
        defer piece.deinit();
        pic.origin = piece.origin;
        try preview.profileSection(&piece.frame, self.camera.settings, pic, false);
        pic.origin = origin;
        pic.camera = .{ .meter = self.camera.frame.meter };
        pic.cancelled = self.camera.settings.cancelled;
    }

    fn floorSource(self: Original, pic: *d.Picture, s: d.Settings, grid: bool, mix: ?*const Mix) !@import("develop_cache.zig").Stage {
        if (s.film.partialPrint()) {
            try self.partialPrint(pic, s, grid, mix);
            return .saturation;
        }
        if (mix != null) try self.readPiece(pic, mix) else try self.read(pic, grid);
        return .calibration;
    }

    pub fn floor(self: Original, size: Size, s: d.Settings) !f32 {
        return self.liveFloor(size, s, null, null);
    }

    pub fn liveFloor(self: Original, size: Size, s: d.Settings, mix: ?*const Mix, guides: ?*@import("guides.zig").Guides) !f32 {
        if (@min(size[0], size[1]) < 2) return 0;
        // Pack the 32 x 32 pairs of diagonals in the same order as export.
        // On a tiny original the grid would be larger than the picture.
        const sparse = @max(size[0], size[1]) >= 64;
        const area = if (sparse) Rect{ .width = 64, .height = 64 } else Rect{ .width = size[0], .height = size[1] };
        var grid = try area.picture(size);
        defer allocator.free(grid.pixels);
        if (mix == null and s.texture == 0 and guides == null) {
            const first = try self.floorSource(&grid, s, sparse, null);
            try d.applyRange(&grid, s, allocator, null, first, .calibration, .grading);
            return noise.noiseFloor(&grid);
        }

        // Texture must see real neighbours before we gather the diagonals.
        // Combine overlapping rows, keeping only one padded band at a time.
        const margin: usize = if (s.texture != 0) @import("texture.zig").radius else 0;
        var first: usize = 0;
        while (first < area.height) {
            const y = coordinate(first, size[1], 0, sparse);
            var end = @min(first + 2, area.height);
            while (end < area.height and coordinate(end, size[1], 0, sparse) - y < 256) {
                if (size[1] > 256 and coordinate(end, size[1], 0, sparse) > coordinate(end - 1, size[1], 0, sparse) + 2 * margin + 1) break;
                end = @min(end + 2, area.height);
            }
            const rows = Rect{ .y = y, .width = size[0], .height = coordinate(end - 1, size[1], 0, sparse) + 1 - y };
            var band = try rows.expanded(size, margin).picture(size);
            defer allocator.free(band.pixels);
            const stage = try self.floorSource(&band, s, false, mix);
            if (stage == .calibration) try d.applyRange(&band, s, allocator, null, .calibration, .calibration, .contrast);
            band.guides = guides;
            try d.applyRange(&band, s, allocator, null, if (stage == .calibration) .highlights else stage, .calibration, .dehaze);
            for (first..end) |j| {
                const row = coordinate(j, size[1], 0, sparse) - band.origin[1];
                const source = band.rows(row, row + 1);
                for (grid.rows(j, j + 1), 0..) |*pixel, i| pixel.* = source[coordinate(i, size[0], 0, sparse)];
            }
            first = end;
        }
        return noise.noiseFloor(&grid);
    }

    fn useMetal(self: Original, size: Size, s: d.Settings) bool {
        const area = size[0] * size[1];
        const stages = preview.Stages.init(s, &.{}, false, 0);
        // Stay within the native frame budget and the plan's pass count.
        // Glow needs its own working light.
        if (!stages.wide() and (self != .camera or s.masks != null)) return false;
        if (stages.has(.glow) or area <= 2048 * 2048 or area > 65_000_000 or @max(size[0], size[1]) > 16384) return false;
        return switch (self) {
            .camera => |src| preview.nativeAvailable(src.frame),
            .picture => preview.nativeMetal(),
        };
    }

    pub fn startScene(self: Original, pic: *d.Picture, s: d.Settings) !@import("develop_cache.zig").Stage {
        if (s.film.partialPrint()) {
            try self.partialPrint(pic, s, false, null);
            return .saturation;
        }
        const size = pic.canvas orelse Size{ pic.width, pic.height };
        if (pic.full_long_edge != @max(size[0], size[1]) or !self.useMetal(size, s)) {
            try self.read(pic, false);
            return .calibration;
        }

        self.attach(pic);
        const source = if (self == .camera) self.camera else null;
        for (0..2) |_| {
            // RAW always reads immutable samples. RGB starts in the
            // working plane, which a failed command may have changed.
            if (self == .picture) try self.read(pic, false);
            if (preview.nativeScene(pic, s, source)) |first| return first else |err| {
                if (err != error.Metal) return err;
            }
        }
        return error.Metal;
    }

    fn develop(self: Original, size: Size, src: *d.Picture, s: d.Settings, scene: ?*Scene, maps: ?*const Native) !void {
        // A local adjustment is anchored to the entire upright image. Process
        // the spatial passes before extracting the requested rectangle.
        if (s.masks != null) {
            const r = Rect{ .x = src.origin[0], .y = src.origin[1], .width = src.width, .height = src.height };
            if (scene) |slot| if (slot.restore(self, src, r)) return;
            var whole = try (Rect{ .width = size[0], .height = size[1] }).picture(size);
            defer allocator.free(whole.pixels);
            const first = try self.startScene(&whole, s);
            try d.applyRange(&whole, s, allocator, null, first, .calibration, .distortion);
            extract(whole, src);
            // Masked detail is already complete up to geometry, including
            // noise and sharpening. A pan must not apply those stages twice.
            if (scene) |slot| slot.save(&whole, Scene.nearby(size, r, false), null);
            return;
        }
        const stages = preview.Stages.init(s, &.{}, false, 0);
        const needs_floor = stages.needsFloor();
        // A pyramid or surround map depends on the whole scene. A pan
        // can reuse that work up to the first finite detail filter.
        // The 64 by 64 noise sample would exceed a tiny original.
        const whole_noise = needs_floor and (stages.has(.texture) or @max(size[0], size[1]) < 64);
        if (stages.wide() or stages.has(.glow) or whole_noise) {
            const r = Rect{ .x = src.origin[0], .y = src.origin[1], .width = src.width, .height = src.height };
            if (scene == null or !scene.?.restore(self, src, r)) {
                // An idle slider preparation may already have measured the
                // entire photo. Its finite windows belong to the old view.
                const ready = if (maps) |n| n.ready.load(.acquire) else false;
                // Without another wide filter or a noise sample, no
                // pixel after Glow can affect a distant part of the frame.
                const crop = !s.film.partialPrint() and stages.has(.texture) and !needs_floor and !stages.surrounds() and
                    r.width * r.height < size[0] * size[1] / 4 and !self.useMetal(size, s);
                const keep = if (scene != null) Scene.nearby(size, r, ready or crop) else null;
                const full = Rect{ .width = size[0], .height = size[1] };
                const area = (keep orelse r).expanded(size, if (stages.has(.texture)) @import("texture.zig").radius else 0);
                var work = try (if (ready) area else full).picture(size);
                defer allocator.free(work.pixels);
                var guides: @import("guides.zig").Guides = undefined;
                var first: @import("develop_cache.zig").Stage = .calibration;
                if (ready) {
                    try self.read(&work, false);
                    guides = maps.?.guides;
                    guides.reuse.texture = false;
                    work.guides = &guides;
                } else if (crop and !area.holds(full)) {
                    try self.read(&work, false);
                    try d.applyRange(&work, s, allocator, null, .calibration, .calibration, .glow);
                    var part = try area.picture(size);
                    extract(work, &part);
                    allocator.free(work.pixels);
                    work = part;
                    first = .vibrance;
                } else first = try self.startScene(&work, s);
                if (first != .luminance) try d.applyRange(&work, s, allocator, null, first, .calibration, .dehaze);
                if (needs_floor) src.noise_floor = if (ready) maps.?.floor else noise.noiseFloor(&work);
                extract(work, src);
                if (scene) |slot| {
                    // A gesture may have cancelled refinement during the last pass.
                    if (work.cancelled) |ask| if (ask()) return error.Cancelled;
                    slot.save(&work, keep, src.noise_floor);
                }
            }
        } else {
            const first = try self.startScene(src, s);
            if (needs_floor and first != .distortion) src.noise_floor = try self.floor(size, s);
            return d.applyRange(src, s, allocator, null, first, .calibration, .distortion);
        }
        try d.applyRange(src, s, allocator, null, .luminance, .calibration, .distortion);
    }

    fn encode(self: Original, dst: *d.Picture, r: Rect, output: [*]Pixel) !void {
        if (self == .camera and preview.nativeAvailable(self.camera.frame))
            return preview.deliverNative(dst, r, output);
        const Rows = struct {
            rect: Rect,
            out: [*]Pixel,
            camera: bool,
            pic: *d.Picture,
            fn run(ctx: @This(), begin: usize, end: usize) void {
                for (begin..end) |j| {
                    const y = ctx.rect.y + j - ctx.pic.origin[1];
                    const row = ctx.pic.rows(y, y + 1)[ctx.rect.x - ctx.pic.origin[0] ..][0..ctx.rect.width];
                    for (row, ctx.out[j * ctx.rect.width ..][0..ctx.rect.width]) |pixel, *v| v.* = sdr.deliveryCodes(pixel, ctx.camera);
                }
            }
        };
        d.strips(Rows{ .rect = r, .out = output, .camera = self == .camera, .pic = dst }, r.height, @min(32, r.height), Rows.run);
    }

    fn draw(self: Original, size: Size, s: d.Settings, r: Rect, output: [*]Pixel, scene: ?*Scene, maps: ?*const Native) !void {
        const view = try Section.init(size, s, r, false);
        var src = try view.source.picture(size);
        defer allocator.free(src.pixels);
        try self.develop(size, &src, s, scene, maps);
        try view.finish(self, &src, s, output);
    }
};

fn extract(whole: d.Picture, src: *d.Picture) void {
    src.camera = whole.camera;
    src.cancelled = whole.cancelled;
    const Rows = struct {
        from: *const d.Picture,
        to: *d.Picture,

        fn run(ctx: @This(), first: usize, end: usize) void {
            const x = ctx.to.origin[0] - ctx.from.origin[0];
            const y = ctx.to.origin[1] - ctx.from.origin[1];
            for (first..end) |j| {
                const row = ctx.from.rows(j + y, j + y + 1);
                @memcpy(ctx.to.rows(j, j + 1), row[x..][0..ctx.to.width]);
            }
        }
    };
    d.strips(Rows{ .from = &whole, .to = src }, src.height, d.stripCount(src.width, src.height), Rows.run);
}

// Maximum native filter supports, in application order.
pub fn support(s: d.Settings) usize {
    return preview.Stages.init(s, &.{}, false, 0).support();
}

pub const Section = struct {
    size: Size,
    plan: geometry.Plan,
    canvas: Size,
    rect: Rect,
    moved: bool,
    target: Rect,
    source: Rect,

    fn init(size: Size, s: d.Settings, r: Rect, prepare: bool) !Section {
        const plan = try geometry.Plan.init(size[0], size[1], s);
        const canvas = Size{ plan.width, plan.height };
        if (s.edge != 0 or r.width == 0 or r.height == 0 or r.x +| r.width > plan.width or r.y +| r.height > plan.height) return error.InvalidPicture;
        const target = try r.withGrain(plan, @max(size[0], size[1]), s);
        const moved = !geometry.unchanged(size[0], size[1], s);
        const region = if (moved) target.source(plan, size) else target;
        return .{ .size = size, .plan = plan, .canvas = canvas, .rect = r, .moved = moved, .target = target, .source = region.expanded(size, if (prepare) 21 + 43 + 6 + 6 else support(s)) };
    }

    fn finish(view: Section, original: Original, src: *d.Picture, s: d.Settings, output: [*]Pixel) !void {
        var dst = if (view.moved) try view.target.picture(view.canvas) else src.*;
        defer if (view.moved) allocator.free(dst.pixels);
        const alpha = if (original == .picture)
            try rgb.project(src, &dst, original.picture.pixels, view.plan, allocator)
        else
            null;
        defer if (alpha) |a| allocator.free(a.pixels);
        if (original == .camera and view.moved) try geometry.project(src.*, &dst, view.plan);
        dst.full_long_edge = @max(view.size[0], view.size[1]);
        dst.grain_edge = view.plan.grain_edge;
        dst.cancelled = src.cancelled;
        try d.applyFrom(&dst, s, allocator, null, .vignette, .calibration);
        try original.encode(&dst, view.rect, output);
        if (alpha) |a| {
            const r = view.rect;
            for (0..r.height) |j| {
                const y = r.y + j - a.origin[1];
                rgb.applyAlpha(output[j * r.width ..][0..r.width], a.rows(y, y + 1)[r.x - a.origin[0] ..][0..r.width]);
            }
        }
    }
};

// The engine queue owns just the newest viewport. One fixed allocation
// includes the post-contrast RGB, the full first pyramid level and all
// local fields. No allocation depends on how many sliders were visited.
const Native = struct {
    view: Section,
    original: Original,
    saved: @import("develop_cache.zig").Cache = .{},
    guides: @import("guides.zig").Guides = .{},
    base: []f32 = &.{},
    /// The base has another Noise than the frame these guides were made from.
    mixed: bool = false,
    floor: f32 = 0,

    live: ?*preview.Preview = null,
    ready: std.atomic.Value(bool) = .init(false),

    fn scene(n: *Native, original: Original, s: d.Settings, visible: ?*d.Picture) !void {
        const size = n.view.size;
        var whole = try (Rect{ .width = size[0], .height = size[1] }).picture(size);
        defer allocator.free(whole.pixels);
        const camera = original.camera;
        whole.cancelled = camera.settings.cancelled;
        whole.camera = .{ .meter = camera.frame.meter };
        try preview.profileNative(camera.frame, camera.settings, whole.rows(0, whole.height));
        try d.applyRange(&whole, s, allocator, null, .calibration, .calibration, .contrast);
        if (visible) |src| extract(whole, src);
        // Build in the unused tail. The published section can still use
        // the immutable prefix while the whole-photo fields are measured.
        var late = @import("guides.zig").Guides{ .storage = n.guides.storage };
        whole.guides = &late;
        try d.applyRange(&whole, s, allocator, null, .highlights, .calibration, .dehaze);
        if (visible != null) {
            n.floor = noise.noiseFloor(&whole);
            n.guides.storage = late.storage;
        }
        n.guides.scene = late.scene;
        n.guides.tone = late.tone;
        n.guides.enhance = late.enhance;
        n.guides.soften = late.soften;
        n.guides.haze = late.haze;
        n.guides.light_source = late.light_source;
        n.ready.store(true, .release);
    }

    fn prepare(n: *Native, s: d.Settings, local: bool) !void {
        const r = n.view.source;
        var src = try r.picture(n.view.size);
        n.saved.work = src.pixels;
        src.cancelled = n.original.camera.settings.cancelled;
        // The first field starts at byte zero for Metal's colour pass.
        n.base = try n.guides.storage.allocator().alloc(f32, src.pixels.len);
        if (n.view.moved and !@import("grain.zig").on(s)) {
            const rect = n.view.rect;
            n.guides.taps = try n.guides.storage.allocator().alloc(geometry.Tap, rect.width * rect.height);
            const Rows = struct {
                view: *const Section,
                src: *const d.Picture,
                taps: []geometry.Tap,

                fn run(ctx: @This(), first: usize, end: usize) void {
                    const box = ctx.view.rect;
                    const source = ctx.view.source;
                    const origin: geometry.Point = .{ @floatFromInt(source.x), @floatFromInt(source.y) };
                    for (first..end) |y| {
                        for (ctx.taps[y * box.width ..][0..box.width], 0..) |*t, x| {
                            const pos = Rect.point(ctx.view.plan, box.x + x, box.y + y);
                            t.* = if (pos) |p| geometry.tap(ctx.src.*, p - origin) else .{};
                        }
                    }
                }
            };
            d.strips(Rows{ .view = &n.view, .src = &src, .taps = n.guides.taps }, rect.height, d.stripCount(rect.width, rect.height), Rows.run);
        }
        if (local) {
            try n.original.read(&src, false);
            try d.applyRange(&src, s, allocator, null, .calibration, .calibration, .contrast);
            n.floor = try n.original.floor(n.view.size, s);
        } else {
            try n.scene(n.original, s, &src);
        }
        @memcpy(n.base, src.pixels);
        src.guides = &n.guides;
        src.noise_floor = n.floor;
        n.guides.phase = .section;
        try d.applyRange(&src, s, allocator, null, .highlights, .calibration, .sharpen);
        n.guides.phase = .drag;
        try n.saved.remember(s);
    }

    /// Noise comes before everything these guides hold. The section starts again
    /// from the camera's samples. The fields of the whole photo behind Highlights,
    /// Clarity and Dehaze stay as they are until the drag ends.
    fn rebase(n: *Native, edits: raw.Settings, s: d.Settings, noise_: ?*const Mix) !void {
        const original = Original{ .camera = .{ .frame = n.original.camera.frame, .settings = edits } };
        var src = n.view.source.wrap(n.view.size, n.base);
        n.mixed = true;
        try original.readPiece(&src, noise_);
        try d.applyRange(&src, s, allocator, null, .calibration, .calibration, .contrast);
        n.mixed = noise_ != null;
    }

    pub fn drawLive(n: *Native, edits: raw.Settings, fit: ?*preview.Preview, noise_: ?*const Mix, target: ?*anyopaque) ![*]const Pixel {
        const s = (edits.develop orelse return error.Invalidated).*;
        if (@import("grain.zig").on(s)) return error.Invalidated;
        const again = noise_ != null or n.mixed;
        if (!n.matches(edits, s, again)) return error.Invalidated;
        if (again) try n.rebase(edits, s, noise_);
        if (n.live == null) n.live = preview.guided(n.original.camera.frame, n.view.source, n.guides.storage.buffer) orelse return error.Metal;
        n.live.?.fit = fit;
        defer n.live.?.fit = null;
        // Only the moving frame needs a new measurement. Keep the resting
        // floor and the published whole-photo fields intact for release.
        var level = n.floor;
        if (noise_ != null and s.sharpen != 0) {
            const original = Original{ .camera = .{ .frame = n.original.camera.frame, .settings = edits } };
            const wide = preview.Stages.init(s, &.{}, false, 0).wide();
            level = try original.liveFloor(n.view.size, s, noise_, if (wide) &n.guides else null);
        }
        return preview.renderGuides(n.live.?, &n.guides, n.view, level, edits, target);
    }

    fn matches(n: *Native, edits: raw.Settings, s: d.Settings, rebased: bool) bool {
        if (s.masks != null) return false;
        const stages = preview.Stages.init(s, &.{}, false, 0);
        if (!n.ready.load(.acquire) and stages.wide()) return false;
        var camera = edits;
        camera.develop = null;
        camera.cancelled = null;
        if (!std.meta.eql(n.original.camera.settings, camera)) return false;
        const old = n.saved.settings;
        var fixed = s;
        inline for (.{ "lens_amount", "lens_midpoint", "highlights", "shadows", "glow", "texture", "clarity", "dehaze", "luminance", "luma_detail", "luma_contrast", "chroma", "chroma_detail", "smoothness", "sharpen", "radius", "detail", "masking", "noise_done" }) |name|
            @field(fixed, name) = @field(old, name);
        if (!n.saved.sameCurves(fixed)) return false;
        fixed.curves = old.curves;
        if (!std.meta.eql(old, fixed)) return false;

        // Never apply a stale whole-photo measurement. A finite filter
        // downstream of a changed slider can run again on the padded tile.
        const tone = s.highlights != old.highlights or s.shadows != old.shadows;
        const lit = tone or !std.meta.eql(s.glow, old.glow);
        const texture = lit or s.texture != old.texture;
        const clarity = texture or s.clarity != old.clarity;
        const haze = clarity or s.dehaze != old.dehaze;
        if ((texture and (stages.has(.soften) or stages.has(.enhance))) or (clarity and stages.has(.dehaze)) or
            (haze and stages.needsFloor())) return false;
        const colour = s.chroma != old.chroma or (s.chroma != 0 and (s.smoothness != old.smoothness or s.chroma_detail != old.chroma_detail));
        const light = s.luminance != old.luminance or (s.luminance != 0 and (s.luma_detail != old.luma_detail or s.luma_contrast != old.luma_contrast));
        n.guides.reuse = .{
            .texture = !rebased and !lit,
            .colour = !rebased and old.chroma != 0 and s.smoothness == old.smoothness,
            .light = !rebased and !colour,
            .sharpen = !rebased and !haze and !colour and !light and @max(1, s.radius) == @max(1, old.radius),
        };
        return true;
    }

    fn render(n: *Native, edits: raw.Settings, output: [*]Pixel) !void {
        const s = edits.develop.?.*;
        if (n.mixed or !n.matches(edits, s, false)) return error.Invalidated;
        // The glow starts from the light after these two sliders.
        const old = n.saved.settings;
        if (s.glow.on() and (!n.ready.load(.acquire) or s.highlights != old.highlights or s.shadows != old.shadows)) return error.Invalidated;
        const r = n.view.source;
        var src = d.Picture{ .origin = .{ r.x, r.y }, .canvas = n.view.size, .width = r.width, .height = r.height, .full_long_edge = @max(n.view.size[0], n.view.size[1]), .pixels = n.saved.work };
        src.guides = &n.guides;
        src.noise_floor = n.floor;
        src.camera = .{ .meter = n.original.camera.frame.meter };
        src.cancelled = edits.cancelled;
        @memcpy(src.pixels, n.base);
        try d.applyRange(&src, s, allocator, null, .highlights, .calibration, .distortion);
        src.guides = null;
        try n.view.finish(n.original, &src, s, output);
    }
};

pub export fn sg_guides_prepare(frame: *const raw.Prepared, edits: *const raw.Settings, rect: Rect, allow_scene: bool) ?*Native {
    const settings = edits.develop orelse return null;
    const local = settings.highlights == 0 and settings.shadows == 0 and settings.clarity == 0 and settings.dehaze == 0 and settings.texture == 0 and !settings.glow.on();
    // A cached guide describes one scene. A partial print needs two.
    if (settings.film.partialPrint() or (!local and !allow_scene)) return null;
    if (settings.masks != null or !edits.valid() or frame.reduced or frame.width * frame.height > 65_000_000 or
        frame.colour.storage.len < frame.width * frame.height) return null;
    const view = Section.init(.{ frame.width, frame.height }, settings.*, rect, true) catch return null;
    // RGB, Texture, Luminance and Sharpening. RAW colour noise is
    // normally filtered before the profile, so only reserve a second
    // colour field when the settings actually request one.
    const stride: usize = 12 + 32 + 8 + 16 + @as(usize, if (settings.chroma != 0) 32 else 0);
    const area = view.source.width * view.source.height;
    const pyramid = ((frame.width + 1) / 2) * ((frame.height + 1) / 2);
    const taps = if (view.moved and !@import("grain.zig").on(settings.*)) rect.width * rect.height * @sizeOf(geometry.Tap) else 0;
    // The surround maps, the light for Glow and alignment take the rest.
    const bytes = area * stride + pyramid * 4 + taps + 12 * 1024 * 1024;
    const retained = bytes + area * 12;
    if (retained > 384 * 1024 * 1024) return null;
    // Both eager and deferred preparation need the whole linear scene.
    // Pyramid levels and Texture scratch are live at different times.
    // Leave 1.6 GB for the original, Fit, Metal and the rest of the app.
    const pixels = frame.width * frame.height;
    const texture = if (settings.texture == 0) 0 else @import("texture.zig").scratchBytes(frame.width, frame.height);
    const scene = pixels * 12 + @max(pixels * 2, texture);
    if (retained + @max(scene, area * 32) > 1_400_000_000) return null;
    const n = allocator.create(Native) catch return null;
    n.* = .{ .view = view, .original = .{ .camera = .{ .frame = frame, .settings = edits.* } } };
    const memory = allocator.alloc(u8, bytes) catch {
        allocator.destroy(n);
        return null;
    };
    n.guides.storage = .init(memory);
    n.prepare(settings.*, local) catch {
        sg_guides_release(n);
        return null;
    };
    n.original.camera.settings.develop = null;
    n.original.camera.settings.cancelled = null;
    return n;
}

// Only the preparing task writes the deferred fields. Cancellation leaves
// the finite guides usable and the scene unpublished.
pub export fn sg_guides_complete(n: *Native, edits: *const raw.Settings) bool {
    if (n.ready.load(.acquire)) return true;
    const settings = edits.develop orelse return false;
    var original = n.original;
    original.camera.settings = edits.*;
    n.scene(original, settings.*, null) catch return false;
    return true;
}

// The whole photo at Fit lends its glow while a slider moves.
pub export fn sg_guides_texture(n: *Native, edits: *const raw.Settings, fit: ?*preview.Preview, noise_: ?*const Mix, target: *anyopaque) bool {
    _ = n.drawLive(edits.*, fit, noise_, target) catch return false;
    return true;
}

pub export fn sg_guides_release(n: *Native) void {
    preview.sg_preview_release(n.live);
    n.saved.deinit();
    allocator.free(n.guides.storage.buffer);
    allocator.destroy(n);
}

pub export fn sg_guides_render(n: *Native, edits: *const raw.Settings, output: [*]Pixel) bool {
    if (edits.develop == null) return false;
    n.render(edits.*, output) catch return false;
    return true;
}

pub export fn sg_native_region(camera: ?*const raw.Prepared, settings: ?*const raw.Settings, picture: ?[*]const Pixel, edits: ?*const rgb.Settings, width: usize, height: usize, region: Rect, output: [*]Pixel, scene: ?*Scene, maps: ?*const Native) c_int {
    if (width == 0 or height == 0 or @max(width, height) > 65535 or (camera == null) == (picture == null)) return 2;
    var s: d.Settings = .{};
    const src: Original = if (camera) |frame| blk: {
        const options = settings orelse return 1;
        if (width != frame.width or height != frame.height or frame.colour.storage.len < width * height or !options.valid()) return 2;
        if (options.develop) |v| s = v.*;
        break :blk .{ .camera = .{ .frame = frame, .settings = options.* } };
    } else blk: {
        const options = edits orelse return 1;
        if (options.develop) |v| s = v.*;
        break :blk .{ .picture = .{ .pixels = picture.?[0 .. width * height], .settings = options.* } };
    };
    src.draw(.{ width, height }, s, region, output, scene, maps) catch |err| return switch (err) {
        error.Cancelled => 9,
        else => 7,
    };
    return 0;
}

test "adjacent native sections reproduce a turned RGB export with detail and grain" {
    var prng = std.Random.DefaultPrng.init(128);
    inline for ([_]Size{ .{ 173, 97 }, .{ 57, 41 }, .{ 119, 83 } }, 0..) |size, i| {
        const w, const h = size;
        var source: [w * h]Pixel = undefined;
        for (&source) |*pixel| {
            for (pixel[0..3]) |*code| code.* = prng.random().int(u16);
            pixel[3] = 65535;
        }
        if (i == 2) for (source[0 .. w * 30]) |*pixel| {
            for (pixel) |*code| code.* /= 2;
        };
        const split = (h + 1) / 2;
        var full: [w * h]Pixel = undefined;
        var tile: [split * w]Pixel = undefined;
        const edits = d.Settings{
            .turns = 1,
            .black_and_white = i == 1,
            .grey_mix = @splat(18),
            .sharpen = 95,
            .luminance = 47,
            .vignette = -35,
            .grain = if (i == 2) 0 else 62,
            .film_grain = if (i == 0) .{} else @import("grain.zig").sg_film_grain("n6", 100),
        };
        const settings = rgb.Settings{ .develop = &edits, .exposure_ev = 0.35 };
        try std.testing.expectEqual(0, rgb.sg_rgb_look(&source, w, h, w, &settings, &full, h, w));
        for ([_]usize{ 0, split }) |x| {
            const rect = Rect{ .x = x, .width = @min(split, h - x), .height = w };
            try std.testing.expectEqual(0, sg_native_region(null, null, &source, &settings, w, h, rect, &tile, null, null));
            for (0..w) |y| {
                const row = y * h + x;
                try std.testing.expectEqualSlices(Pixel, full[row..][0..rect.width], tile[y * rect.width ..][0..rect.width]);
            }
        }
    }
}

test "native export delivers rotated bands up to Stop and keeps the final short row" {
    if (!preview.sg_metal_available()) return error.SkipZigTest;
    const w = 4096;
    const h = 1025;
    const samples = try allocator.alloc([3]u16, w * h);
    defer allocator.free(samples);
    for (samples, 0..) |*pixel, i| pixel.* = .{ @truncate(i * 181), @truncate(i * 373), @truncate(i * 233) };
    const frame = raw.Prepared{
        .model = .{ .a7iv = .compressed },
        .camera_profile = @import("camera_profiles.zig").a7iv,
        .colour = .{ .storage = wrap(samples) },
        .width = w,
        .height = h,
        .rotation = .right,
        .neutral = .{ 0.5, 1, 0.625 },
        .baseline = 0,
    };
    // A sloping edge between two flat fields crosses every band.
    // Exercise the edge and uniform sky independently of sensor order.
    for (0..h) |y| {
        for (w - 256..w) |x| {
            samples[frame.sensorIndex(x, y)] = if (x < w - 192 + y / 8) .{ 7300, 19300, 21600 } else .{ 500, 900, 300 };
        }
    }
    const Stop = struct {
        var first: *Pixel = undefined;
        fn ask() callconv(.c) bool {
            return first[3] != 0;
        }
    };
    const full = try allocator.alloc(Pixel, w * h);
    defer allocator.free(full);
    for ([_]d.Settings{
        .{ .contrast = 45 },
        .{ .contrast = 45, .sharpen = 90, .radius = 0.5 },
        .{ .contrast = 45, .sharpen = 90, .radius = 3 },
        .{ .contrast = 45, .texture = 65 },
        .{ .contrast = 45, .texture = -90, .sharpen = 90, .radius = 3 },
        .{ .contrast = 45, .texture = 55, .clarity = 60, .dehaze = 40, .luminance = 75 },
        .{ .contrast = 45, .texture = -55, .clarity = -60, .dehaze = -40, .luminance = 75 },
        .{ .contrast = 45, .luminance = 75 },
        .{ .contrast = 45, .luminance = 75, .sharpen = 90, .radius = 0.5 },
        .{ .contrast = 45, .luminance = 75, .sharpen = 90, .radius = 3 },
    }) |edits| {
        Stop.first = &full[0];
        @memset(full, @splat(0));
        var options = raw.Settings{ .develop = &edits, .exposure_ev = 0.75, .cancelled = Stop.ask };
        try std.testing.expectEqual(9, raw.sg_raw_profile(&frame, 1, full.ptr, w, h, &options));
        const rows: usize = if (edits.texture != 0) 128 else if (edits.luminance != 0) 64 else 256;
        try std.testing.expectEqual(65535, full[rows * w - 1][3]);
        try std.testing.expectEqual(0, full[rows * w][3]);
        options.cancelled = null;
        try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, 1, full.ptr, w, h, &options));
        for ([_]usize{ rows - 1, 255, 511, 767, 1023 }) |y| {
            var tile: [2 * 256]Pixel = undefined;
            const rect = Rect{ .x = w - 256, .y = y, .width = 256, .height = 2 };
            try std.testing.expectEqual(0, sg_native_region(&frame, &options, null, null, w, h, rect, &tile, null, null));
            for (0..2) |j| {
                const expected = tile[j * 256 ..][0..256];
                const actual = full[(y + j) * w + rect.x ..][0..256];
                if (edits.luminance == 0) {
                    try std.testing.expectEqualSlices(Pixel, expected, actual);
                } else for (expected, actual) |a, b| {
                    for (a, b) |x, z| try std.testing.expect(@max(x, z) - @min(x, z) <= 5);
                }
            }
        }
    }
    {
        // An offset destination still stops after one completed band. Leave
        // the caller's prefix alone and deliver the same short last row.
        const shifted = try allocator.alloc(Pixel, w * h + 1);
        defer allocator.free(shifted);
        const edits = d.Settings{ .texture = 55, .clarity = 60, .dehaze = 40, .luminance = 75 };
        @memset(shifted, @splat(0));
        Stop.first = &shifted[1];
        var options = raw.Settings{ .develop = &edits, .cancelled = Stop.ask };
        try std.testing.expectEqual(9, raw.sg_raw_profile(&frame, 1, shifted.ptr + 1, w, h, &options));
        try std.testing.expectEqual(65535, shifted[128 * w][3]);
        try std.testing.expectEqual(0, shifted[128 * w + 1][3]);
        options.cancelled = null;
        try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, 1, full.ptr, w, h, &options));
        try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, 1, shifted.ptr + 1, w, h, &options));
        try std.testing.expectEqualSlices(Pixel, full, shifted[1..]);
        try std.testing.expectEqual(@as(Pixel, @splat(0)), shifted[0]);
    }
}

test "native sections match export across seams, the noise grid and the corners of a rotated camera" {
    const w = 351;
    const h = 223;
    // An in-place sensor crop can leave a longer backing allocation.
    const codes = try allocator.alloc([3]u16, w * h + 1);
    defer allocator.free(codes);
    for (codes, 0..) |*pixel, i| {
        const l = 2000 + (i * 37 % 30500);
        pixel.* = .{ @intCast(l / 2), @intCast(l), @intCast(l / 2 + i % 271) };
    }
    const frame = raw.Prepared{ .meter = .{ .bright = 0.5, .dark = 0.03 }, .iso = 51200, .model = .{ .a7iv = .compressed }, .camera_profile = @import("camera_profiles.zig").a7iv, .colour = .{ .storage = wrap(codes) }, .width = w, .height = h, .rotation = .right, .neutral = .{ 0.5, 1, 0.625 }, .baseline = 0 };
    const full = try std.testing.allocator.alloc(Pixel, w * h);
    defer std.testing.allocator.free(full);
    const patch = try std.testing.allocator.alloc(Pixel, 47 * 53);
    defer std.testing.allocator.free(patch);
    const m = @import("masks.zig");
    var masks = try m.Set.init(&.{
        .{ .edits = .{ .exposure = 1, .contrast = 30, .highlights = -60, .shadows = 40, .whites = 20, .texture = 40, .clarity = 40, .dehaze = 30, .saturation = 40, .noise = 40, .sharpness = 50 }, .components = &.{.{ .shape = .{ .linear = .{ .start = .{ 0.3, 0.2 }, .end = .{ 0.6, 0.8 } } } }} },
        .{ .edits = .{ .exposure = -1, .temperature = 40 }, .components = &.{.{ .invert = true, .shape = .{ .radial = .{ .centre = .{ 0.5, 0.5 }, .radii = .{ 0.35, 0.2 }, .angle = 30 } } }} },
    });
    masks.orientation = 6;
    defer masks.deinit();
    const cases = [_]d.Settings{
        .{ .sharpen = 85, .chroma = 45, .luminance = 30, .lens_amount = 40, .vignette = -30, .grain = 55, .size = 80 },
        .{ .contrast = 28, .highlights = -25, .shadows = 35, .vibrance = 45, .whites = 60, .blacks = -40, .texture = 25, .turns = 1, .crop_ratio = 1.3, .centre_x = 0.2, .grain = 33 },
        .{ .highlights = -45, .shadows = 32, .dehaze = 20, .clarity = 43, .texture = 37, .sharpen = 80, .distortion = 28, .rotation = 5, .chroma = 45, .grain = 25 },
        .{ .masks = &masks },
        .{ .masks = &masks, .highlights = -45, .sharpen = 80, .distortion = 28, .rotation = 5, .chroma = 45, .crop_ratio = 1.3, .grain = 25, .upright = .{ 1, 0.03, 0, -0.02, 1, 0, 0.09, 0.14, 1 } },
        .{ .shadows = 30, .clarity = 20, .luminance = 25, .straighten = 4, .crop = .{ 0.05, 0.05, 0.95, 0.95 }, .glow = .{ .count = 2, .entries = .{ .{ .amount = 60 }, .{ .style = .diffusion, .amount = 40 }, .{}, .{}, .{} } } },
    };
    const textures = @import("grain.zig").texture_count;
    const check = struct {
        fn pixel(case_name: []const u8, section: usize, rect: Rect, i: usize, expected: Pixel, actual: Pixel, tolerance: u16, comparison: []const u8) !void {
            for (expected, actual, 0..) |a, b, channel| {
                if (@max(a, b) - @min(a, b) <= tolerance) continue;
                std.debug.print("\n{s}: case {s}, section {d} at ({d},{d}), pixel ({d},{d}), channel {d}: expected {d}, got {d}, tolerance {d}\n", .{
                    comparison, case_name, section, rect.x, rect.y, rect.x + i % rect.width, rect.y + i / rect.width, channel, a, b, tolerance,
                });
                return error.TestUnexpectedResult;
            }
        }
    };
    const case_names = [_][]const u8{ "detail and grain", "turn and crop", "warped detail", "masks", "warped masks", "glow" };
    for (0..cases.len + 2 * textures) |index| {
        // Compare each texture at 1:1 on the whole photo and a quarter-width crop.
        const s = if (index < cases.len) cases[index] else d.Settings{
            .grain = 60,
            .size = 67,
            .grain_type = @intCast((index - cases.len) % textures),
            .crop = if (index < cases.len + textures) .{ 0, 0, 1, 1 } else .{ 0.375, 0.375, 0.625, 0.625 },
        };
        const plan = try geometry.Plan.init(w, h, s);
        var label: [48]u8 = undefined;
        const case_name = if (index < cases.len) case_names[index] else try std.fmt.bufPrint(&label, "grain {d} ({s})", .{
            s.grain_type, if (index < cases.len + textures) "whole" else "crop",
        });
        const settings = raw.Settings{ .develop = &s, .exposure_ev = 0.35 };
        try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, 1, full.ptr, plan.width, plan.height, &settings));
        // Native detail projects in f64. Check tile boundaries against a
        // single native viewport too when Metal projects in f32.
        const warped = s.distortion != 0 or s.straighten != 0 or s.rotation != 0;
        // Masked sections run spatial passes on the CPU. The Metal export's
        // floating-point evaluation can put Shadows two delivery codes apart.
        const tolerance: u16 = if (warped) 8 else if (s.masks != null and preview.nativeAvailable(&frame)) 2 else 1;
        const reference = try std.testing.allocator.alloc(Pixel, if (warped) plan.width * plan.height else 0);
        defer std.testing.allocator.free(reference);
        if (warped) {
            const all = Rect{ .x = 0, .y = 0, .width = plan.width, .height = plan.height };
            try std.testing.expectEqual(0, sg_native_region(&frame, &settings, null, null, w, h, all, reference.ptr, null, null));
        }
        var scene = Scene{ .whole = s.glow.on() };
        defer sg_scene_release(&scene);
        // Measure the scene at one viewport, then jump to unrelated
        // sections. Only the whole-photo fields can survive the move.
        const measured = if (s.masks == null and (s.glow.on() or s.dehaze != 0) and preview.sg_metal_available())
            sg_guides_prepare(&frame, &settings, .{ .x = 86, .y = 53, .width = 47, .height = 53 }, true) orelse return error.NoGuides
        else
            null;
        defer if (measured) |n| sg_guides_release(n);
        for ([_]Size{ .{ 0, 0 }, .{ 54, 35 }, .{ 101, 35 }, .{ plan.width - 47, plan.height - 53 } }, 0..) |xy, index_in_case| {
            if (xy[0] + 47 > plan.width or xy[1] + 53 > plan.height) continue;
            const rect = Rect{ .x = xy[0], .y = xy[1], .width = 47, .height = 53 };
            try std.testing.expectEqual(0, sg_native_region(&frame, &settings, null, null, w, h, rect, patch.ptr, null, null));
            var repeated: [47 * 53]Pixel = undefined;
            // Pan on an original saved before the slider maps arrived.
            // Then drop it and check the maps alone on the same edits.
            if (index_in_case == 2) sg_scene_release(&scene);
            const maps = if (scene.whole and index_in_case == 0) null else measured;
            try std.testing.expectEqual(0, sg_native_region(&frame, &settings, null, null, w, h, rect, &repeated, &scene, maps));
            if (s.glow.on() and scene.pixels == null) {
                std.debug.print("\ncase {s}, section {d} at ({d},{d}): missing repeated scene\n", .{ case_name, index_in_case, rect.x, rect.y });
                return error.TestUnexpectedResult;
            }
            for (patch, 0..) |pixel, i| {
                const at = (rect.y + i / rect.width) * plan.width + rect.x + i % rect.width;
                try check.pixel(case_name, index_in_case, rect, i, pixel, repeated[i], 0, "repeated");
                try check.pixel(case_name, index_in_case, rect, i, full[at], pixel, tolerance, "full export");
                if (warped) try check.pixel(case_name, index_in_case, rect, i, reference[at], pixel, 1, "full native viewport");
            }
        }
    }
    if (!preview.sg_metal_available()) return;
    // Reuse the same projection during a high ISO drag. The falloff
    // changes before the crop and uses the centre of the full photo.
    const tile = Rect{ .x = 34, .y = 17, .width = 47, .height = 53 };
    var crop = d.Settings{ .crop = .{ 0.125, 0.1, 0.85, 0.93 }, .straighten = 3.2 };
    const camera = raw.Settings{ .develop = &crop };
    const prepared = sg_guides_prepare(&frame, &camera, tile, true) orelse return error.NoGuides;
    defer sg_guides_release(prepared);
    for ([_]f32{ -75, 48 }) |amount| {
        crop.lens_amount = amount;
        crop.sharpen = 40;
        const live = try prepared.drawLive(camera, null, null, null);
        try std.testing.expectEqual(0, sg_native_region(&frame, &camera, null, null, w, h, tile, patch.ptr, null, null));
        for (patch, 0..) |pixel, i| for (pixel, live[i]) |u, v| try std.testing.expect(@max(u, v) - @min(u, v) <= 257);
    }
    // Sweep a single idle snapshot, including a change of sign and
    // changes to both finite window radii. Never reuse an invalid scene.
    const rect = Rect{ .x = 113, .y = 84, .width = 47, .height = 53 };
    var edits = d.Settings{};
    var options = raw.Settings{ .develop = &edits };
    const guides = sg_guides_prepare(&frame, &options, rect, true) orelse return error.NoGuides;
    defer sg_guides_release(guides);
    edits.clarity = 40;
    try std.testing.expect(!sg_guides_render(guides, &options, patch.ptr));
    edits = .{ .texture = 35 };
    try std.testing.expect(sg_guides_render(guides, &options, patch.ptr));
    edits = .{};
    try std.testing.expect(sg_guides_complete(guides, &options));
    for ([_]d.Settings{
        .{ .highlights = -85, .shadows = 63 },
        .{ .clarity = 40 },
        .{ .clarity = -75 },
        .{ .dehaze = 33 },
        .{ .texture = -55 },
        .{ .luminance = 68 },
        .{ .chroma = 73 },
        .{ .chroma = 72, .smoothness = 95, .luminance = 38 },
        .{ .sharpen = 66 },
        .{ .sharpen = 100, .radius = 2.3 },
        .{ .texture = 30, .glow = .{ .count = 1, .entries = .{ .{ .amount = 70, .range = 90 }, .{}, .{}, .{}, .{} } } },
    }) |change| {
        edits = change;
        try std.testing.expect(sg_guides_render(guides, &options, patch.ptr));
        if (change.glow.on()) {
            // Without the whole photo there is no light to show.
            try std.testing.expectError(error.Invalidated, guides.drawLive(options, null, null, null));
        } else {
            const live = try guides.drawLive(options, null, null, null);
            for (patch, 0..) |pixel, i| for (pixel, live[i]) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 257);
        }
        try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, 1, full.ptr, w, h, &options));
        // The scene fields now start from a float32 camera transform.
        // The unassisted release comparison above stays independent.
        for (patch, 0..) |pixel, i| {
            const expected = full[(rect.y + i / rect.width) * w + rect.x + i % rect.width];
            for (expected, pixel) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 1);
        }
    }
    edits = .{ .shadows = 12, .glow = .{ .count = 1, .entries = .{ .{ .amount = 70 }, .{}, .{}, .{}, .{} } } };
    try std.testing.expectError(error.Invalidated, guides.render(options, patch.ptr));
    edits = .{ .clarity = 21, .highlights = 12 };
    try std.testing.expectError(error.Invalidated, guides.render(options, patch.ptr));
    edits = .{ .clarity = 21 };
    options.exposure_ev = 0.5;
    try std.testing.expectError(error.Invalidated, guides.render(options, patch.ptr));
}

test "live sections follow a crop, a turn and Transform with every control that needs no whole photo" {
    if (!preview.sg_metal_available()) return error.SkipZigTest;
    const w = 351;
    const h = 223;
    const codes = try allocator.alloc([3]u16, w * h);
    defer allocator.free(codes);
    for (codes, 0..) |*pixel, i| {
        const l = 2000 + (i * 37 % 30500);
        pixel.* = .{ @intCast(l / 2), @intCast(l), @intCast(l / 2 + i % 271) };
    }
    const frame = raw.Prepared{ .meter = .{ .bright = 0.5, .dark = 0.03 }, .iso = 800, .model = .{ .a7iv = .compressed }, .camera_profile = @import("camera_profiles.zig").a7iv, .colour = .{ .storage = wrap(codes) }, .width = w, .height = h, .rotation = .right, .neutral = .{ 0.5, 1, 0.625 }, .baseline = 0 };
    const rect = Rect{ .x = 23, .y = 31, .width = 67, .height = 53 };
    const patch = try std.testing.allocator.alloc(Pixel, rect.width * rect.height);
    defer std.testing.allocator.free(patch);
    const live = preview.sg_preview_region(&frame, rect) orelse return error.Metal;
    defer preview.sg_preview_release(live);
    const m = @import("masks.zig");
    const gradient = m.Component{ .shape = .{ .linear = .{ .start = .{ 0.1, 0.1 }, .end = .{ 0.28, 0.4 } } } };
    var mask = try m.Set.init(&.{.{ .components = &.{gradient}, .edits = .{ .exposure = 1 } }});
    defer mask.deinit();
    var spatial = try m.Set.init(&.{.{ .components = &.{gradient}, .edits = .{ .texture = 50, .sharpness = 70 } }});
    defer spatial.deinit();
    var wide = try m.Set.init(&.{.{ .components = &.{gradient}, .edits = .{ .highlights = -40 } }});
    defer wide.deinit();
    // One preview serves the whole drag, so every step has to load what it needs.
    for ([_]d.Settings{
        .{},
        .{ .masks = &mask },
        .{ .contrast = 30, .saturation = -20 },
        .{ .crop = .{ 0.1, 0.12, 0.9, 0.88 }, .straighten = 4 },
        .{ .turns = 1, .crop_ratio = 0.8, .lens_amount = -40, .vignette = -35 },
        .{ .vertical = 45, .horizontal = -30, .rotation = 6 },
        .{ .turns = 3, .scale = 50, .distortion = 60, .sharpen = 20 },
        .{ .scale = 150, .offset_x = 20, .distortion = -80 },
        .{ .texture = -40 },
        .{ .grain = 55, .size = 15 },
        .{ .grain = 85, .size = 90, .roughness = 80, .vignette = -40 },
        .{ .grain = 85, .size = 90, .turns = 1, .sharpen = 40 },
        .{},
    }) |edits| {
        for ([_]f64{ 0, 0.7 }) |ev| {
            const options = raw.Settings{ .develop = &edits, .exposure_ev = ev };
            try std.testing.expectEqual(0, sg_native_region(&frame, &options, null, null, w, h, rect, patch.ptr, null, null));
            var seconds: f64 = undefined;
            const drawn = preview.sg_preview_render(live, &options, &seconds) orelse return error.Metal;
            for (patch, 0..) |pixel, i| for (pixel, drawn[i]) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 257);
        }
    }
    // The grid can now read neighbours for Texture even at Noise zero.
    // Masks before sharpening still need the full scene.
    for ([_]d.Settings{
        .{ .masks = &spatial },
        .{ .masks = &mask, .turns = 1, .sharpen = 35 },
        .{ .crop = .{ 0.1, 0.12, 0.9, 0.88 }, .straighten = 4, .contrast = 40, .texture = 30, .sharpen = 60 },
    }) |edits| {
        const plan = try geometry.Plan.init(w, h, edits);
        const full = try std.testing.allocator.alloc(Pixel, plan.width * plan.height);
        defer std.testing.allocator.free(full);
        for ([_]f64{ 0, 0.7 }) |ev| {
            const options = raw.Settings{ .develop = &edits, .exposure_ev = ev };
            var seconds: f64 = undefined;
            const drawn = preview.sg_preview_render(live, &options, &seconds);
            if (edits.masks != null) {
                try std.testing.expect(!preview.sg_preview_local(&edits) and drawn == null);
            } else try std.testing.expect(drawn != null);
            try std.testing.expectEqual(0, raw.sg_raw_profile(&frame, 1, full.ptr, plan.width, plan.height, &options));
            try std.testing.expectEqual(0, sg_native_region(&frame, &options, null, null, w, h, rect, patch.ptr, null, null));
            for (patch, 0..) |pixel, i| {
                const expected = full[(rect.y + i / rect.width) * plan.width + rect.x + i % rect.width];
                for (pixel, expected) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 257);
                if (drawn) |step| for (step[i], expected) |a, b| try std.testing.expect(@max(a, b) - @min(a, b) <= 257);
            }
        }
    }
    // These need the whole photo. Never guess them from a section.
    for ([_]d.Settings{ .{ .highlights = 1 }, .{ .shadows = 1 }, .{ .clarity = 1 }, .{ .dehaze = 1 }, .{ .luminance = 1 }, .{ .chroma = 1 }, .{ .masks = &wide } }) |edits| {
        var seconds: f64 = undefined;
        try std.testing.expect(!preview.sg_preview_local(&edits) and preview.sg_preview_render(live, &.{ .develop = &edits }, &seconds) == null);
    }
}
