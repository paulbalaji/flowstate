"""Check the offline Monochrome renderer without a Lightroom export of the subject."""
import os
from pathlib import Path
import tempfile
import unittest

from PIL import Image, TiffImagePlugin

if __package__:
    from . import mono_render
    from .test_reference_capture import COLOR
else:
    import mono_render
    from test_reference_capture import COLOR


class MonoRenderTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        root = Path(scratch.name)
        self.raw = root / "test.dng"
        self.out = root / "new.tif"
        self.dcp = root / "profile.dcp"
        self.profile = root / "mono.xmp"
        self.options = dict(renderer=root / "RenderPairs")

    def source(self, model, compression=None, iso=None, *, dng=False, orientation=1):
        tags = {272: model}
        if model == "NIKON ZR":
            self.raw = self.raw.with_suffix(".NEF")
            tags.update({271: "NIKON CORPORATION", 274: 1})
        if model == "ILCE-7M4":
            self.raw = self.raw.with_suffix(".ARW")
            tags.update({271: "SONY", 274: 1})
        if compression is not None:
            # Only the mosaic SubIFD carries the sensor compression.
            tags[330] = {256: 8, 257: 8, 258: 14, 259: compression, 262: 32803, 273: 1, 279: 1}
        if iso is not None:
            tags[34665] = {34855: iso}
        if dng:
            tags[50706] = bytes((1, 4, 0, 0))
        if model == "Canon EOS 5D Mark IV":
            # A CR2 starts IFD0 at byte 16. Only the routing metadata is
            # needed here, as RenderPairs owns the mosaic checks.
            self.raw = self.raw.with_suffix(".CR2")
            header = bytes.fromhex("49492a00 10000000 43520200 00000000")
            page = TiffImagePlugin.ImageFileDirectory_v2()
            page.update({256: 1, 257: 1, 271: "Canon", 273: 0, 274: orientation, 279: 1})
            page.update(tags)
            self.raw.write_bytes(header + page.tobytes(offset=16) + b"\0")
            return
        Image.new("L", (8, 8)).save(self.raw, format="TIFF", tiffinfo=tags)

    def render(self, **options):
        mono_render.render(self.raw, self.dcp, self.profile, self.out, **self.options, **options)

    def test_rejects_other_models_and_unsafe_destinations(self):
        os.mkfifo(self.raw)
        with self.assertRaisesRegex(ValueError, "regular"):
            self.render()
        self.raw.unlink()
        self.source("RICOH GR IIIx")
        with self.assertRaisesRegex(ValueError, "DNG"):
            self.render()
        self.out.write_bytes(b"original")
        with self.assertRaises(FileExistsError):
            self.render()
        self.assertEqual(self.out.read_bytes(), b"original")
        self.out.unlink()
        self.out.symlink_to(self.dcp)
        with self.assertRaises(FileExistsError):
            self.render()
        self.out = self.out.with_suffix(".jpg")
        with self.assertRaisesRegex(ValueError, "TIFF"):
            self.render()

    def test_rejects_color_profile(self):
        self.source("iPhone 18 Pro")
        self.profile.write_text(COLOR)
        with self.assertRaisesRegex(ValueError, "Monochrome"):
            self.render()
