"""Exercise the shared Zig Develop stages on prepared linear ProPhoto pictures."""
import argparse
from collections import Counter
from contextlib import ExitStack
import ctypes as ct
import itertools
import json
from pathlib import Path
import random
import sys
import time
from threading import Event, Thread

import numpy as np
from PIL import Image, ImageCms, ImageOps

if __package__:
    from . import metrics, profile_render, prophoto, reference_score
else:
    import metrics, profile_render, prophoto, reference_score


# Low, high and small step in the native units of the control. Crop edges
# stay on their own side of the centre, even in opposite extreme pairs.
LIMITS = {
    "vignette_style": (1, 3, 1),
    "radius": (.5, 3, .1), "sharpen": (0, 150, 1), "scale": (50, 150, 1),
    "rotation": (-10, 10, .1), "straighten": (-45, 45, .1), "turns": (0, 3, 1),
    "centre_x": (0, 1, .01), "centre_y": (0, 1, .01), "crop_ratio": (.5, 2, .01),
    "splits.0": (1, 49, 1), "splits.1": (26, 74, 1), "splits.2": (51, 99, 1),
    "exposure_ev": (-5, 5, .05), "tint": (-150, 150, 1),
    "temperature": (2000, 50000, 50), "monochrome": (0, 1, 1), "black_and_white": (0, 1, 1),
}
for key in ("luminance luma_detail luma_contrast chroma chroma_detail smoothness detail "
            "masking lens_midpoint midpoint feather vignette_highlights grain size roughness blending").split():
    LIMITS[key] = (0, 100, 1)


def limits(key):
    if key.startswith("curves."):
        return 0, 1, 1 / 255
    if key.startswith("crop."):
        return (0, .45, .01) if key[-1] in "01" else (.55, 1, .01)
    if key.startswith("grading."):
        if key.endswith(".hue"):
            return 0, 360, 1
        if key.endswith(".saturation"):
            return 0, 100, 1
    return LIMITS.get(key, (-100, 100, 1))


# Activate conditional children without overriding an explicit parent value.
PARENTS = {
    "radius detail masking": {"sharpen": 60},
    "luma_detail luma_contrast": {"luminance": 45},
    "chroma_detail smoothness": {"chroma": 45},
    "lens_midpoint": {"lens_amount": -50},
    "midpoint feather roundness vignette_highlights vignette_style": {"vignette": -50},
    "size roughness": {"grain": 40},
    "centre_x centre_y": {"crop_ratio": 1},
    "blending balance": {"grading.0.saturation": 25, "grading.2.hue": 220,
                         "grading.2.saturation": 30},
}
PARENT = {k: group for keys, group in PARENTS.items() for k in keys.split()}
for i in range(4):
    PARENT[f"grading.{i}.hue"] = {f"grading.{i}.saturation": 30}
for i in range(3):
    PARENT[f"splits.{i}"] = {f"regions.{i}": 50}


def active(values, raw):
    edits = {}
    for k in values:
        edits.update(PARENT.get(k, {}))
        if raw and k.startswith("grey_mix."):
            edits["monochrome"] = 1
    edits.update(values)
    return edits


def positions(key, neutral):
    lo, hi, step = limits(key)
    if key in ("turns", "monochrome", "black_and_white", "vignette_style"):
        return list(range(lo, hi + 1))
    if key == "crop_ratio":
        neutral = 1
    points = [lo, hi, (lo + hi) / 2, -50, 50]
    points.extend(neutral + i * step for i in range(-3, 4))
    points.extend(i * step for i in range(4))
    return sorted({round(x, 8) for x in points if lo <= x <= hi})


def cases(defaults, full, seed):
    raw = "exposure_ev" in defaults
    yield "default", {}, None
    for key, neutral in defaults.items():
        for x in positions(key, neutral):
            yield f"{key}={x:g}", active({key: x}, raw), (key, x)
    pairs = list(itertools.combinations(defaults, 2))
    if not full:
        pairs = random.Random(seed).sample(pairs, len(defaults))
    for a, b in pairs:
        for x, y in itertools.product(limits(a)[:2], limits(b)[:2]):
            # Moving the middle split past the outer split is forbidden.
            if a.startswith("splits.") and b.startswith("splits.") and x >= y:
                y = x + 1
            yield f"{a}={x:g},{b}={y:g}", active({a: x, b: y}, raw), None
    rng = random.Random(seed)
    for index in range(200):
        mono = index % 2
        edits = {}
        for key in defaults:
            if key.startswith("grey_mix.") and not mono:
                continue
            if key.startswith("mixer.") and mono:
                continue
            if key in ("centre_x", "centre_y", "crop_ratio", "turns", "monochrome", "black_and_white"):
                continue
            lo, hi, _ = limits(key)
            edits[key] = rng.randint(lo, hi) if key == "vignette_style" else rng.uniform(lo, hi)
        for i, x in enumerate(sorted(rng.sample(range(1, 100), 3))):
            edits[f"splits.{i}"] = x
        edits["turns"] = rng.randrange(4)
        edits["monochrome" if raw else "black_and_white"] = mono
        yield f"random-{seed}-{index:03}", edits, None


Size, Ptr = ct.c_size_t, ct.c_void_p
Bytes = ct.c_char_p


RAW_KEYS = {"monochrome", "temperature", "tint", "exposure_ev"}


class Stages:
    def __init__(self):
        lib = self.lib = profile_render._library("develop_sweep.zig")
        names, values, size = (Bytes * 256)(), (ct.c_double * 256)(), Size()
        count = lib.sweep_controls(names, values, ct.byref(size))
        self.names = {s.decode(): i for i, s in enumerate(names[:count])}
        self.values = np.array(values[:count], np.float64)
        self.recipe = ct.create_string_buffer(size.value)
        # EXIF orientation is metadata. The requested delivery size is
        # selected independently of the slider under test.
        self.defaults = {k: float(self.values[i]) for k, i in self.names.items()
                         if k not in ("sensor_orientation", "edge")}
        lib.sweep_resident_bytes.restype = Size
        lib.sweep_settings.argtypes = [Ptr, Ptr]
        lib.sweep_settings.restype = Ptr
        lib.sweep_apply.argtypes = [Ptr, Ptr, Size, Size, Size, Ptr]
        lib.sweep_apply.restype = Bytes
        lib.sweep_reduce.argtypes = [Ptr, Size, Size, Ptr, Size, Size]
        lib.sweep_reduce.restype = None
        lib.sg_develop_size.argtypes = [Size, Size, Ptr, Ptr, Ptr]

    def settings(self, edits):
        values = self.values.copy()
        for key, value in edits.items():
            if key not in self.defaults and key not in RAW_KEYS:
                raise ValueError(f"Unknown control {key}")
            if not np.isfinite(value) or (key in ("turns", "vignette_style") and value not in positions(key, 0)):
                raise ValueError(f"Invalid {key}")
            if key not in RAW_KEYS:
                values[self.names[key]] = value
        return self.lib.sweep_settings(self.recipe, values.ctypes.data)

    def reduce(self, pixels, shape):
        if pixels.shape[:2] == shape:
            return pixels
        h, w = pixels.shape[:2]
        dst = np.empty((*shape, 3), np.float32)
        self.lib.sweep_reduce(pixels.ctypes.data, w, h, dst.ctypes.data, shape[1], shape[0])
        return dst

    def dimensions(self, shape, settings):
        w, h = Size(), Size()
        if self.lib.sg_develop_size(shape[1], shape[0], settings, ct.byref(w), ct.byref(h)):
            raise ValueError("InvalidGeometry")
        return h.value, w.value

    def apply(self, pixels, edge, settings, bench):
        h, w = pixels.shape[:2]
        shape = self.dimensions((h, w), settings)
        result = (Size * 3)()
        data = pixels.copy()
        start = time.perf_counter_ns() if bench else 0
        err = self.lib.sweep_apply(settings, data.ctypes.data, w, h, edge, result)
        ms = (time.perf_counter_ns() - start) / 1e6 if bench else None
        if err:
            raise ValueError(err.decode())
        if shape != (result[1], result[0]):
            raise ValueError("SizeMismatch")
        out = data.reshape(-1, 3)[:shape[0]*shape[1]].reshape(*shape, 3)
        return out, dict(ms=ms, peak_bytes=result[2]) if bench else {}


def preview_edge(edge, requested):
    return requested if requested < edge else max(1, edge // 2)


def scaled(shape, edge):
    return tuple(max(1, int(n * edge / max(shape) + .5)) for n in shape)


def picture(name, edge):
    if name == "ramp":
        # Uniform in output codes to avoid over-weighting the brightest stop.
        row = np.linspace(0, 1, edge, dtype=np.float32) ** (461 / 256)
        return np.broadcast_to(row[None, :, None], (8, edge, 3)).copy()
    if name == "hue":
        t = np.arange(edge)[:, None] / edge
        rgb = .5 + .48 * np.cos(2 * np.pi * (t - np.arange(3) / 3))
        light = np.linspace(.02, 1.1, edge // 2)
        return (light[:, None, None] * rgb[None]).astype(np.float32)
    path = Path(name)
    if path.suffix.lower() == ".npy":
        data = np.load(path, allow_pickle=False)
        if data.ndim != 3 or data.shape[2] != 3 or not data.size or not np.isfinite(data).all():
            raise ValueError("Expected finite linear ProPhoto RGB")
        return np.ascontiguousarray(data, np.float32)
    if path.suffix.lower() in (".tiff", ".tif"):
        return prophoto._LINEAR.astype(np.float32)[prophoto.read_tiff(path, mmap=True)]
    with Image.open(path) as im:
        if im.format != "JPEG":
            raise ValueError("Expected JPEG, ProPhoto RGB16 TIFF or linear ProPhoto .npy")
        image = ImageOps.exif_transpose(im).convert("RGB")
        srgb = ImageCms.createProfile("sRGB")
        if im.info.get("icc_profile"):
            from io import BytesIO
            image = ImageCms.profileToProfile(image, BytesIO(im.info["icc_profile"]), srgb)
        columns = [c[0] for c in (srgb.red_colorant, srgb.green_colorant, srgb.blue_colorant)]
        transform = np.linalg.solve(prophoto._XYZ, np.array(columns).T)
        return np.einsum("...c,dc->...d", metrics._LINEAR[np.asarray(image)], transform).astype(np.float32)


class RawSettings(ct.Structure):
    _fields_ = [("exposure_ev", ct.c_double), ("temperature", ct.c_double), ("tint", ct.c_double),
                ("monochrome", ct.c_bool), ("custom_white", ct.c_bool), ("develop", Ptr)]


def check(code, operation):
    if code:
        raise ValueError(f"{operation} returned {code}")


class Raw:
    """Use prepare once. Keep the source and reduced frame alive for all edits."""
    def __init__(self, stack, path, dcp, profiles):
        lib = self.lib = profile_render._library("raw_develop.zig")
        lib.sg_raw_prepare.argtypes = [Bytes, Size, Ptr, Ptr, Ptr]
        lib.sg_raw_release.argtypes = [Ptr]
        lib.sg_raw_release.restype = None
        lib.sg_raw_reduce.argtypes = [Ptr, Size, Size, Ptr]
        lib.sg_raw_as_shot.argtypes = [Ptr, Bytes, Size, Ptr]
        lib.sg_raw_look.argtypes = [Ptr, Bytes, Size, Ptr, Size, Size, Size, Size,
                                   Bytes, Size, Bytes, Size, Ptr]
        buf = Path(path).read_bytes()
        self.full = Ptr()
        w, h = Size(), Size()
        check(lib.sg_raw_prepare(buf, len(buf), ct.byref(self.full), ct.byref(w), ct.byref(h)), "prepare")
        stack.callback(lib.sg_raw_release, self.full)
        self.shape = h.value, w.value
        self.dcp = dcp.read_bytes()
        self.profiles = [profile_render._look(profiles / f"Adobe {name}.xmp", monochrome=i == 1)[1]
                         for i, name in enumerate(("Color", "Monochrome"))]
        self.white = RawSettings()
        check(lib.sg_raw_as_shot(self.full, self.dcp, len(self.dcp), ct.byref(self.white)), "white")
        self.defaults = dict(exposure_ev=0, temperature=self.white.temperature,
                             tint=self.white.tint, monochrome=0)

    def reduce(self, stack, edge):
        if edge >= max(self.shape):
            return self.full, self.shape
        small = Ptr()
        h, w = scaled(self.shape, edge)
        check(self.lib.sg_raw_reduce(self.full, w, h, ct.byref(small)), "reduce")
        stack.callback(self.lib.sg_raw_release, small)
        return small, (h, w)

    def benchmark(self, source, stages, settings, edits):
        resident = stages.lib.sweep_resident_bytes
        peak = resident()
        if not peak:
            raise ValueError("Resident size unavailable")
        stop = Event()

        def sample():
            nonlocal peak
            while not stop.wait(.002):
                peak = max(peak, resident())

        worker = Thread(target=sample)
        worker.start()
        try:
            start = time.perf_counter_ns()
            output = self.render(source, stages, settings, edits)
            ms = (time.perf_counter_ns() - start) / 1e6
        finally:
            stop.set()
            worker.join()
        peak = max(peak, resident())
        del output
        return dict(ms=ms, peak_resident_bytes=peak, shape=source[1])

    def options(self, settings, edits):
        options = RawSettings.from_buffer_copy(self.white)
        options.develop = settings
        for key in self.defaults.keys() & edits.keys():
            setattr(options, key, edits[key])
        options.custom_white = "tint" in edits or "temperature" in edits
        return options

    def render(self, source, stages, settings, edits):
        frame, shape = source
        h, w = shape
        options = self.options(settings, edits)
        output = np.empty((*stages.dimensions(shape, settings), 4), np.uint16)
        check(self.lib.sg_raw_look(frame, self.dcp, len(self.dcp), output.ctypes.data, w, h,
                                   output.nbytes, output.strides[0], *self.profiles[options.monochrome],
                                   ct.byref(options)), "render")
        return output[:, :, :3]


class PreviewSource(ct.Structure):
    _fields_ = [("frame", Ptr), ("profile", Bytes), ("profile_len", Size),
                ("table", Bytes), ("table_len", Size), ("points", Bytes), ("points_len", Size)]


class Metal:
    """Keep the same reduced input across edits, including preview restarts."""
    def __init__(self, stack, small, edge, raw, mono):
        lib = self.lib = profile_render._library("preview.zig")
        lib.sg_preview_prepare.argtypes = [Size, Size, Size, Ptr, Ptr]
        lib.sg_preview_prepare.restype = Ptr
        lib.sg_preview_render.argtypes = [Ptr, Ptr, Ptr]
        lib.sg_preview_render.restype = ct.POINTER(ct.c_uint16)
        lib.sg_preview_release.argtypes = [Ptr]
        lib.sg_preview_release.restype = None
        h, w = small[1] if raw else small.shape[:2]
        source = None
        if raw:
            self.source = PreviewSource(small[0], raw.dcp, len(raw.dcp), *raw.profiles[mono])
            source = ct.byref(self.source)
        pixels = Ptr()
        self.handle = lib.sg_preview_prepare(w, h, edge, source, ct.byref(pixels))
        if not self.handle:
            raise ValueError("Metal preview preparation failed")
        stack.callback(lib.sg_preview_release, self.handle)
        if not raw:
            ct.memmove(pixels, small.ctypes.data, small.nbytes)

    def compare(self, options, view, record):
        output = self.lib.sg_preview_render(self.handle, ct.byref(options), ct.byref(ct.c_double()))
        if not output:
            raise ValueError("Metal preview render failed")
        packed = np.ctypeslib.as_array(output, shape=(*view.shape[:2], 4))
        rgb = prophoto._LINEAR[packed[:, :, :3]]
        # Match the Zig preview test. Measure before reducing the export so
        # downsampling differences cannot obscure a stale Metal stage.
        peak = float(np.max(np.abs(rgb - np.clip(view, 0, 1))))
        record["metal_max"] = peak
        if peak > .00015:
            record["faults"].append("metal")
            record["metal_mean"], record["metal_p95"] = differences(view, rgb)


def differences(a, b):
    """Every preview pixel, in the same D50 Lab as full-frame reference scores."""
    errors = np.empty(a.shape[:2], np.float32)
    for y in range(0, len(a), 128):
        rows = slice(y, y + 128)
        labs = [np.moveaxis(prophoto.lab(prophoto.encode(data[rows])), -1, 0) for data in (a, b)]
        errors[rows] = metrics._delta_e_00(*labs)
    return float(errors.mean(dtype=np.float64)), float(np.percentile(errors, 95, overwrite_input=True))


def smooth(edits):
    return edits.get("scale", 100) >= 100 and not any(edits.get(k) for k in
        ("grain", "vignette", "lens_amount", "rotation", "vertical", "horizontal",
         "offset_x", "offset_y", "distortion", "straighten", "turns"))


def ramp_faults(rgb, edits):
    # These effects deliberately break a spatially uniform horizontal ramp.
    if not smooth(edits):
        return []
    faults = []
    row = np.clip(rgb[len(rgb)//2], 0, 1)
    tinted = any((k == "calibration.shadow_tint" and v != 0) or
                 (k.startswith("curves.") and k != "curves.0" and v != .5) or
                 (k.startswith("grading.") and k.endswith(".saturation") and v != 0)
                 for k, v in edits.items())
    if not tinted and np.ptp(row, axis=1).max() > .001:
        faults.append("cast")
    codes = np.power(np.einsum("ic,c->i", row, prophoto._XYZ[1]), 256 / 461)
    slope = np.diff(codes)
    if np.any(slope < -1 / 1024):
        faults.append("reversal")
    # A long interior plateau bounded by two visible steps. Ignore clipped
    # black/white runs and smooth, low-gradient shoulders.
    steps = np.flatnonzero(slope > 1 / 255)
    for i, j in zip(steps, steps[1:]):
        if j - i >= 4 and np.max(np.abs(slope[i+1:j])) < 1 / 65535:
            faults.append("banding")
            break
    return faults


def seam(rgb):
    # Search both axes on a smooth chart. A full step along most of one
    # boundary must stand out from both neighbouring steps.
    for axis in (0, 1):
        delta = np.abs(np.diff(rgb, axis=axis)).max(axis=2)
        strength = np.median(delta, axis=1-axis)
        if np.any(strength[1:-1] > .01 + 5 * np.maximum(strength[:-2], strength[2:])):
            return True
    return False


class Neighbours:
    """Compare equally spaced slider steps on a fixed, normalised grid."""
    def __init__(self):
        self.baseline = None
        self.previous = None
        self.steps = []

    def jump(self, position, rgb):
        key, x = position
        h, w = rgb.shape[:2]
        sample = rgb[np.linspace(0, h-1, min(h, 24), dtype=int)[:, None],
                     np.linspace(0, w-1, min(w, 64), dtype=int)]
        sample = np.sqrt(np.clip(sample, 0, 1))
        prev = self.previous
        self.previous = (key, x, sample)
        if (prev is None or key != prev[0] or sample.shape != prev[2].shape or
                abs(x - prev[1] - limits(key)[2]) > 1e-6):
            self.steps.clear()
            return None
        self.steps.append((prev[1], x, float(np.abs(sample - prev[2]).mean())))
        if len(self.steps) >= 3:
            a, b, c = self.steps[-3:]
            if b[2] > max(.002, 3 * a[2], 3 * c[2]):
                return dict(control=key, interval=b[:2], changes=[a[2], b[2], c[2]])
        return None


def score_export(output, item):
    ref, repeat = [prophoto.read_tiff(Path(item[k]), mmap=True) for k in ("reference", "repeat")]
    if ref.shape != output.shape or repeat.shape != output.shape:
        raise ValueError("ReferenceSizeMismatch")
    if not reference_score.identical(ref, repeat):
        raise ValueError("ReferenceRepeatMismatch")
    tiles = reference_score.registration.tiles(output, ref)
    scores, _ = reference_score._measure(output, ref)
    return dict(scores=scores, registered=reference_score.aligned(tiles), tiles=tiles)


def inspect_pair(stages, view, export, edits, name, record, position, neighbours):
    faults = record["faults"]
    if not np.isfinite(view).all() or not np.isfinite(export).all():
        faults.append("invalid")
        return
    if name == "ramp":
        faults.extend(ramp_faults(export, edits))
    if name in ("hue", "ramp") and smooth(edits):
        if seam(export) or seam(view):
            faults.append("seam")
    if position:
        key, value = position
        if (name == "hue" and key in ("whites", "blacks", "shadows", "highlights", "contrast",
                                     "vibrance", "saturation", "texture", "clarity", "dehaze")
                and abs(value) == 100 and np.array_equal(export, neighbours.baseline)):
            faults.append("unchanged")
        jump = neighbours.jump(position, view)
        if jump:
            faults.append("jump")
            record["jump"] = jump
    reduced = stages.reduce(np.clip(export, 0, 1), view.shape[:2])
    mean, p95 = differences(view, reduced)
    record.update(mean=mean, p95=p95)
    if mean >= 1 or p95 >= 3:
        faults.append("preview")


def sweep(stages, name, args, stack, log):
    defaults = stages.defaults.copy()
    raw = None
    if args.dcp:
        raw = Raw(stack, name, args.dcp, args.profiles)
        defaults.update(raw.defaults)
        edge = max(raw.shape)
        large = raw.reduce(stack, args.edge or edge)
        small = raw.reduce(stack, preview_edge(max(large[1]), args.preview))
    else:
        native = picture(name, args.edge or (512 if name == "ramp" else 96))
        edge = max(native.shape)
        large = stages.reduce(native, scaled(native.shape[:2], min(args.edge or edge, edge)))
        small = stages.reduce(large, scaled(large.shape[:2], preview_edge(max(large.shape[:2]), args.preview)))
    recipes = cases(defaults, args.full, args.seed)
    reference = {}
    if args.recipes:
        reference = json.loads(args.recipes.read_text())
        for item in reference.values():
            if ("reference" in item) != ("repeat" in item):
                raise ValueError("Reference and repeat must be supplied together")
            if "reference" in item and (not raw or args.edge or args.bench):
                raise ValueError("Lightroom comparisons require the original RAW at native size")
            if not raw and RAW_KEYS.intersection(item["edits"]):
                raise ValueError("Camera adjustments require a prepared RAW")
        recipes = ((label, item["edits"], None) for label, item in reference.items())
    neighbours = Neighbours()
    previews = {}
    counts = Counter()
    slowest = {}
    total = failed = 0
    for index, (label, edits, position) in enumerate(recipes):
        if index < args.start:
            continue
        if args.count and total >= args.count:
            break
        total += 1
        record = dict(index=index, picture=str(name), case=label, edits=edits, faults=[])
        try:
            settings = stages.settings(edits)
            if raw and args.bench:
                original = raw.benchmark(large, stages, settings, edits)
                preview = raw.benchmark(small, stages, settings, edits)
            elif raw:
                result = raw.render(large, stages, settings, edits)
                item = reference.get(label, {})
                if "reference" in item:
                    record.update(score_export(result, item))
                    if not record["registered"]:
                        record["faults"].append("registration")
                    if not reference_score._passes(record["scores"]):
                        record["faults"].append("lightroom")
                linear = prophoto._LINEAR.astype(np.float32)
                export = linear[result]
                view = linear[raw.render(small, stages, settings, edits)]
            else:
                export, original = stages.apply(large, edge, settings, args.bench)
                view, preview = stages.apply(small, edge, settings, args.bench)
                if args.bench:
                    original.update(shape=large.shape[:2])
                    preview.update(shape=small.shape[:2])
                    del view, export
            if args.bench:
                for kind, sample in (("full", original), ("preview", preview)):
                    record[kind] = sample
                    if sample["ms"] > slowest.get(kind, {}).get("ms", -1):
                        slowest[kind] = dict(case=label, **sample)
            else:
                if label == "default" and name == "hue":
                    neighbours.baseline = export
                inspect_pair(stages, view, export, edits, name, record, position, neighbours)
                if "invalid" not in record["faults"]:
                    options = raw.options(settings, edits) if raw else RawSettings(develop=settings)
                    mono = options.monochrome
                    if mono not in previews:
                        previews[mono] = Metal(stack, small, edge, raw, mono)
                    previews[mono].compare(options, view, record)
        except (ValueError, FloatingPointError) as exc:
            record["faults"].append("error")
            record["error"] = str(exc)
        counts.update(record["faults"])
        failed += bool(record["faults"])
        print(json.dumps(record, allow_nan=False), file=log)
        if total % 100 == 0:
            log.flush()
    if name == "ramp" and not (args.bench or args.start or args.count or args.recipes):
        # More than 4 * 32768 sites to engage at least five strips. Keep the
        # surrounding rows identical so a boundary has no natural edge.
        chart = np.tile(picture("ramp", 1024), (20, 1, 1))
        for sign in (-100, 100):
            edits = dict(texture=sign, clarity=sign, dehaze=sign, luminance=70, chroma=80, sharpen=120)
            faults = []
            try:
                image, _ = stages.apply(chart, 1024, stages.settings(edits), False)
                if not np.isfinite(image).all():
                    faults.append("invalid")
                elif seam(image) or np.ptp(image, axis=0).max() > .001:
                    faults.append("seam")
            except ValueError as exc:
                faults.append(str(exc))
            total += 1
            counts.update(faults)
            failed += bool(faults)
            print(json.dumps(dict(picture=name, case=f"strips-{sign}", edits=edits, faults=faults)), file=log)
    if not total:
        raise ValueError("Empty sweep")
    print(json.dumps(dict(picture=str(name), controls=len(defaults), cases=total, failed=failed,
                          faults=counts, slowest=slowest)), file=sys.stderr, flush=True)
    return failed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pictures", nargs="*", help="ramp, hue, JPEG, TIFF, .npy or RAW with --dcp")
    parser.add_argument("--full", action="store_true", help="every pair at all four extremes")
    parser.add_argument("--edge", type=int, help="test on a reduced input or set chart width")
    parser.add_argument("--preview", type=int, default=2048)
    parser.add_argument("--seed", type=int, default=74)
    parser.add_argument("--start", type=int, default=0)
    parser.add_argument("--count", type=int)
    parser.add_argument("--bench", action="store_true", help="measure renders without scoring, under slot.py quiet")
    parser.add_argument("--dcp", type=Path, help="prepare RAW with this camera profile")
    parser.add_argument("--profiles", type=Path, help="local Adobe Raw XMP folder for reference checks")
    parser.add_argument("--recipes", type=Path, help="named JSON edits and optional reference/repeat paths")
    args = parser.parse_args()
    if bool(args.dcp) != bool(args.profiles) or (args.dcp and not args.pictures):
        parser.error("Supply RAW pictures with --dcp and --profiles.")
    if args.preview < 1 or (args.edge is not None and args.edge < 2):
        parser.error("Invalid edge")
    stages = Stages()
    failed = 0
    for name in args.pictures or ["ramp", "hue"]:
        with ExitStack() as stack:
            failed += sweep(stages, name, args, stack, sys.stdout)
    return int(failed > 0)


if __name__ == "__main__":
    sys.exit(main())
