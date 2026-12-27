"""Regression checks for offline untouched-import detail experiments."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import numpy as np
import tifffile

if __package__:
    from . import colour_detail, prophoto
    from .test_prophoto import profile
else:
    import colour_detail
    import prophoto
    from test_prophoto import profile


class ImportDetailTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.source = self.root / "candidate.tif"
        self.icc = profile()

    def write(self, pixels):
        tifffile.imwrite(self.source, pixels, photometric="rgb", metadata=None, iccprofile=self.icc)

    def test_lab_inverse_and_gamut_fallback(self):
        pixels = np.random.default_rng(5).integers(0, 65536, (5, 6, 3), dtype=np.uint16)
        pixels[0] = [[0, 0, 0], [65535]*3, [0, 65535, 0], [1, 2, 3], [7, 65535, 53], [999]*3]
        lab = prophoto.lab(pixels)
        np.testing.assert_array_equal(prophoto.from_lab(lab, pixels), pixels)
        lab[2, 1] = [70, -400, 500]
        np.testing.assert_array_equal(prophoto.from_lab(lab, pixels), pixels)

    def test_both_matches_separate_passes_across_strips(self):
        # Repeat the same patch in the middle of a strip and across two seams.
        tile = np.random.default_rng(8).integers(15000, 48000, (32, 35, 3), dtype=np.uint16)
        pixels = np.tile(tile, (9, 1, 1))
        self.write(pixels.astype(">u2"))
        before = self.source.read_bytes()
        colour, sharp, both, sequential = [self.root / f"{name}.tif" for name in ("c", "s", "b", "cs")]
        colour_detail.apply_import(self.source, colour, "chroma")
        colour_detail.apply_import(self.source, sharp, "sharpen")
        colour_detail.apply_import(colour, sequential, "sharpen")
        colour_detail.apply_import(self.source, both)
        result = prophoto.read_tiff(both)
        np.testing.assert_array_equal(result, prophoto.read_tiff(sequential))
        self.assertEqual(prophoto.reference_icc(both, pixels.shape), self.icc)
        self.assertEqual(self.source.read_bytes(), before)
        for path in (colour, sharp, both):
            values = prophoto.read_tiff(path)
            self.assertFalse(np.array_equal(pixels, values))
            for y in (128, 256):
                np.testing.assert_array_equal(values[48:80], values[y-16:y+16])
        self.assertLess(np.max(abs(prophoto.lab(prophoto.read_tiff(colour))[..., 0] -
                                   prophoto.lab(pixels)[..., 0])), .003)

    def test_raised_baseline_uses_four_rows_across_strips(self):
        tile = np.random.default_rng(12).integers(15000, 48000, (32, 35, 3), dtype=np.uint16)
        pixels = np.tile(tile, (9, 1, 1))
        pixels[:, 0, 1] = 65535
        pixels[:, 1, 2] = 0
        self.write(pixels)
        path = self.root / "raised.tif"
        colour_detail.apply_import(self.source, path, baseline_sharpness=1.33)
        result = prophoto.read_tiff(path)
        for y in (128, 256):
            np.testing.assert_array_equal(result[48:80], result[y-16:y+16])
        colour = self.root / "colour.tif"
        sequential = self.root / "sequential.tif"
        colour_detail.apply_import(self.source, colour, "chroma")
        colour_detail.apply_import(colour, sequential, "sharpen", baseline_sharpness=1.33)
        np.testing.assert_array_equal(result, prophoto.read_tiff(sequential))
        for value in (0, 65535):
            np.testing.assert_array_equal(result == value, pixels == value)
        delta = prophoto.lab(result) - prophoto.lab(prophoto.read_tiff(colour))
        self.assertGreater(np.max(abs(delta[..., 0])), 1)
        self.assertLess(np.max(abs(delta[..., 1:])), .02)
        for stage, amount in (("chroma", 1.2), ("sharpen-zr", 1.2), ("both", .9), ("sharpen", float("nan"))):
            with self.assertRaises(ValueError):
                colour_detail.apply_import(self.source, path, stage, baseline_sharpness=amount)

    def test_sharpen_lightness_preserves_input_chroma_across_strips(self):
        tile = np.random.default_rng(7).integers(15000, 48000, (32, 35, 3), dtype=np.uint16)
        pixels = np.tile(tile, (9, 1, 1))
        self.write(pixels)
        sharp, light = self.root / "sharp.tif", self.root / "light.tif"
        colour_detail.apply_import(self.source, sharp, "sharpen")
        colour_detail.apply_import(self.source, light, "sharpen-lightness")
        expected = prophoto.lab(prophoto.read_tiff(sharp))
        original = prophoto.lab(pixels)
        expected[..., 1:] = original[..., 1:]
        result = prophoto.read_tiff(light)
        np.testing.assert_array_equal(result, prophoto.from_lab(expected, pixels))
        for y in (128, 256):
            np.testing.assert_array_equal(result[48:80], result[y-16:y+16])
        delta = prophoto.lab(result) - original
        self.assertGreater(np.max(abs(delta[..., 0])), 1)
        self.assertLess(np.max(abs(delta[..., 1:])), .02)

    def test_zr_sharpening_keeps_chroma_and_strip_boundaries(self):
        tile = np.random.default_rng(9).integers(15000, 48000, (32, 35, 3), dtype=np.uint16)
        pixels = np.tile(tile, (9, 1, 1))
        self.write(pixels)
        zr, plain = self.root / "zr.tif", self.root / "plain.tif"
        colour_detail.apply_import(self.source, zr, "sharpen-zr")
        colour_detail.apply_import(self.source, plain, "sharpen-lightness")
        result = prophoto.read_tiff(zr)
        for y in (128, 256):
            np.testing.assert_array_equal(result[48:80], result[y-16:y+16])
        self.assertFalse(np.array_equal(result, prophoto.read_tiff(plain)))
        delta = prophoto.lab(result) - prophoto.lab(pixels)
        self.assertGreater(np.max(abs(delta[..., 0])), 1)
        self.assertLess(np.max(abs(delta[..., 1:])), .02)

    def test_sharpen_and_colour_preserve_channel_endpoints(self):
        pixels = np.random.default_rng(8).integers(0, 65536, (28, 32, 3), dtype=np.uint16)
        pixels[:, ::6, 1] = 65535
        pixels[::3, :, 0] = 0
        pixels[:, 1::6, 2] = 65534
        pixels[:, 3::6, 2] = 1
        self.write(pixels)
        for stage in colour_detail.STAGES:
            path = self.root / f"{stage}.tif"
            colour_detail.apply_import(self.source, path, stage)
            result = prophoto.read_tiff(path)
            for value in (0, 65535):
                np.testing.assert_array_equal(result == value, pixels == value)
                clipped = (pixels == value).any(axis=-1)
                np.testing.assert_array_equal(result[clipped], pixels[clipped])

    def test_small_neutral_and_no_overwrite(self):
        pixels = np.full((1, 1, 3), 32000, dtype=np.uint16)
        self.write(pixels)
        output = self.root / "out.tif"
        colour_detail.apply_import(self.source, output)
        with self.assertRaises(FileExistsError):
            colour_detail.apply_import(self.source, output)
        np.testing.assert_array_equal(prophoto.read_tiff(output), pixels)

    def test_reject_bad_source_and_clean_failed_output(self):
        output = self.root / "out.tif"
        self.write(np.zeros((10, 12, 3), dtype=np.uint8))
        with self.assertRaises(ValueError):
            colour_detail.apply_import(self.source, output)
        self.assertFalse(output.exists())
        self.write(np.zeros((10, 12, 3), dtype=np.uint16))
        with patch.object(colour_detail, "_chroma", return_value=lambda *_: 1):
            with self.assertRaisesRegex(ValueError, "chroma"):
                colour_detail.apply_import(self.source, output, "chroma")
        self.assertFalse(output.exists())
