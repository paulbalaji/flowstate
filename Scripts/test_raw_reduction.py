"""Full-size reference reduction checks."""
import unittest

import numpy as np

if __package__:
    from . import prophoto
else:
    import prophoto


def _axis(source, target):
    if not isinstance(target, (int, np.integer)) or not 1 <= target <= source:
        raise ValueError("Expected a positive integer no larger than the source axis")
    # Each input pixel spans target units and each output pixel spans source.
    # Divide only after measuring the overlap in integer coordinates.
    start = np.arange(target, dtype=np.int64)[:, None] * source
    taps = (source + target - 1) // target + (source % target != 0)
    index = start // target + np.arange(taps)
    left = np.maximum(start, index * target)
    right = np.minimum(start + source, (index + 1) * target)
    weight = np.maximum(right - left, 0) / source
    return np.minimum(index, source - 1), weight


def area(rgb, w, h):
    """Return an (h, w, 3) float64 linear ProPhoto image from uint16 RGB."""
    if rgb.ndim != 3 or rgb.shape[2] != 3:
        raise ValueError("Expected an upright RGB image")
    rows, wy = _axis(rgb.shape[0], h)
    cols, wx = _axis(rgb.shape[1], w)
    out = np.empty((h, w, 3), dtype=np.float64)
    # Decode only the rows needed for this strip. Avoid a full RGB64F input.
    for top in range(0, h, 32):
        part = slice(top, top + 32)
        linear = prophoto._linear(rgb[rows[part]])
        vertical = np.einsum("ij,ijkc->ikc", wy[part], linear)
        np.einsum("ij,kijc->kic", wx, vertical[:, cols], out=out[part])
    return out


def shrink(rgb, w, h):
    """Apply area pooling in linear light and encode the result once as RGB16."""
    return prophoto.encode(area(rgb, w, h))


class AreaTests(unittest.TestCase):
    def test_fractional_footprints_in_linear_light(self):
        rgb = np.arange(45, dtype=np.uint16).reshape(3, 5, 3) * 1489
        # A 5 by 3 frame reduced to 3 by 2. The middle column straddles
        # three inputs, and the middle source row contributes to both rows.
        x = np.array([[3, 2, 0, 0, 0], [0, 1, 3, 1, 0], [0, 0, 0, 2, 3]]) / 5
        y = np.array([[2, 1, 0], [0, 1, 2]]) / 3
        linear = (rgb / 65535) ** (461 / 256)
        expected = np.stack([y @ channel @ x.T for channel in np.moveaxis(linear, 2, 0)], axis=2)
        np.testing.assert_allclose(area(rgb, 3, 2), expected, rtol=0, atol=1e-15)
        encoded = np.rint(65535 * expected ** (256 / 461)).astype(np.uint16)
        np.testing.assert_array_equal(shrink(rgb, 3, 2), encoded)

    def test_portrait_rotation_and_strip_boundaries(self):
        # Both long and short dimensions cross a 32-row strip boundary.
        rgb = np.random.default_rng(81).integers(0, 65536, (75, 104, 3), dtype=np.uint16)
        wide = shrink(rgb, 51, 35)
        for turns in (-1, 1):
            with self.subTest(turns=turns):
                tall = shrink(np.rot90(rgb, turns), 35, 51)
                np.testing.assert_array_equal(tall, np.rot90(wide, turns))

    def test_native_axes_cover_the_full_crop(self):
        for source, target in ((6000, 2048), (4000, 1366)):
            with self.subTest(source=source):
                index, weight = _axis(source, target)
                np.testing.assert_allclose(weight.sum(axis=1), 1, rtol=0, atol=1e-15)
                coverage = np.bincount(index.ravel(), weights=weight.ravel())
                np.testing.assert_allclose(coverage, np.full(source, target / source), rtol=0, atol=1e-15)
