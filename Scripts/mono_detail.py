"""Study the missing +8 local contrast on greyscale ProPhoto RGB16 controls."""
import argparse
import ctypes as ct
from pathlib import Path

import numpy as np
import tifffile

if __package__:
    from . import profile_render, prophoto
else:
    import profile_render
    import prophoto


# Weights for the means of reflected neighbour groups in row-major
# order. Red and blue share weights across axes. The two green phases
# transpose each other. See the 5D Mark IV fit in docs/raw-profiles.md.
_CANON_PHASE = (
    (-.3902, .2619, -.0797, -.0156, .0046, .1026, .1817, -.0088, -.0893, -.0212,
     -.0780, .0502, .0045, -.0152),
    (-.0307, -.0915, -.0166, -.0228, .0101, .1246, .2072, .0442, .0357, -.1115,
     .1063, -.2968, .0112, -.0423, .0400, .0377, .0907, .0119, .0112, -.0426,
     .0253, -.0594, .0080, -.0076),
    (-.2080, .1942, .0088, -.0266, .1699, -.1824, -.0001, .0487, .0962, -.0915,
     -.0036, .0024, .0104, -.0161),
)


def _phase_groups(row, col, radius=4):
    for y in range(radius + 1):
        for x in range(1 if y == 0 else 0, radius + 1):
            if row == col and y > x:
                continue
            offsets = {(sy * y, sx * x) for sy in (-1, 1) for sx in (-1, 1)}
            if row == col:
                offsets |= {(b, a) for a, b in offsets}
            elif row:
                offsets = {(b, a) for a, b in offsets}
            yield sorted(offsets)


def _neighbours(block, row, col, radius):
    def sample(y, x):
        a, b = row + 4 + y, col + 4 + x
        return block[a:block.shape[0]-4+y:2, b:block.shape[1]-4+x:2]

    centre = sample(0, 0)
    for offsets in _phase_groups(row, col, radius):
        yield sum(sample(y, x) for y, x in offsets) / len(offsets) - centre


def _correct(block, weights, limit):
    """Correct a monochrome strip with a four-pixel halo in RGGB order."""
    centre = block[4:-4, 4:-4]
    result = np.empty_like(centre)
    for row, col in ((0, 0), (0, 1), (1, 0), (1, 1)):
        z = centre[row::2, col::2]
        error = np.zeros_like(z)
        for weight, difference in zip(weights[row + col], _neighbours(block, row, col, 4)):
            error += weight * difference
        result[row::2, col::2] = z + error / (1 + (error / limit)**2)
    return result


def _canon_phase(gray, orientation):
    # The crop starts at even sensor coordinates. Work in RGGB order
    # with a four-pixel halo, including across output strip boundaries.
    if orientation not in (1, 8):
        raise ValueError("Expected 5D Mark IV orientation 1 or 8")
    src = gray if orientation == 1 else np.rot90(gray, -1)
    padded = np.pad(src, 4, mode="reflect")
    output = np.empty_like(src)
    height = len(src)
    for start in range(0, height, 128):
        end = min(start + 128, height)
        block = padded[start:end+8].astype(np.float64)
        z = block[4:-4, 4:-4]
        corrected = np.rint(_correct(block, _CANON_PHASE, 1024))
        keep = (z == 0) | (z == 65535) | (corrected <= 0) | (corrected >= 65535)
        output[start:end] = np.where(keep, z, corrected)
    return output if orientation == 1 else np.rot90(output)


def _canon_strip(gray, first, last):
    """Bound four-neighbour detail and taper it in the top quarter."""
    # Supply one neighbouring row on each side, reflecting only at frame edges.
    p = np.pad(gray.astype(np.float64), ((int(first), int(last)), (1, 1)), mode="reflect")
    z = p[1:-1, 1:-1]
    high = z - (p[:-2, 1:-1] + p[2:, 1:-1] + p[1:-1, :-2] + p[1:-1, 2:]) / 4
    boost = np.rint(z + high / 8 / (1 + (high / 2048)**2))
    keep = (boost <= 0) | (boost >= 65535) | (z == 0) | (z == 65535)
    change = np.where(keep, 0, boost - z)
    return np.rint(z + change * np.minimum(1, (65535 - z) / 16384)).astype(np.uint16)


def render(source, output, *, canon_orientation=None):
    canon = canon_orientation is not None
    rgb = prophoto.read_tiff(source, mmap=True)
    icc = prophoto.reference_icc(source, rgb.shape)
    height, width = rgb.shape[:2]
    if min(height, width) < 32 or not np.array_equal(rgb[..., :2], rgb[..., 1:]):
        raise ValueError("Expected a greyscale RGB16 frame at least 32 pixels on each side")
    codes = np.arange(65536, dtype=np.uint16)
    table = prophoto.lab(np.repeat(codes[:, None], 3, axis=1))[:, 0]

    def strips():
        light = np.ascontiguousarray(table.astype(np.float32)[rgb[..., 0]])
        library = profile_render._library("raw_develop.zig")
        kernel = library.sg_mono_detail
        kernel.argtypes = [np.ctypeslib.ndpointer(np.float32, ndim=2, flags="C_CONTIGUOUS,WRITEABLE"),
                           ct.c_size_t, ct.c_size_t, ct.c_size_t]
        kernel.restype = ct.c_int
        if kernel(light, light.size, width, height):
            raise ValueError("Cannot filter monochrome detail")
        if canon:
            gray = np.empty((height, width), dtype=np.uint16)
        for y in range(0, height, 128):
            end = min(height, y + 128)
            rows = slice(max(0, y - int(canon)), end + int(canon))
            lab = np.zeros(rgb[rows].shape, dtype=np.float64)
            lab[..., 0] = light[rows]
            pixels = prophoto.from_lab(lab, rgb[rows])
            if canon:
                gray[y:end] = _canon_strip(pixels[..., 0], y == 0, end == height)
            else:
                yield pixels.tobytes()
        if canon:
            corrected = _canon_phase(gray, canon_orientation)
            for y in range(0, height, 128):
                yield np.repeat(corrected[y:y+128, :, None], 3, axis=-1).tobytes()

    with output.open("xb") as f:
        try:
            tifffile.imwrite(f, strips(), shape=rgb.shape, dtype=np.uint16, rowsperstrip=128,
                             photometric="rgb", iccprofile=icc, metadata=None)
        except BaseException:
            output.unlink(missing_ok=True)
            raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    render(**vars(parser.parse_args()))
