"""Import takes a card file for a photo it already has if name, size and second agree and so does the first megabyte.

That holds only while a camera puts something of its own into every photo's first megabyte. This compares real photos,
which stay out of git: .build/samples in the main checkout or SAMPLES. It leaves out formats without any there."""
from collections import defaultdict
import hashlib
import os
from pathlib import Path
import subprocess
import unittest

FORMATS = {  # The text each camera writes, or none for any JPEG.
    "iPhone DNG": (".dng", b"iPhone"),
    "Sony ARW": (".arw", b"SONY"),
    "Ricoh DNG": (".dng", b"RICOH"),
    "JPEG": (".jpg", b""),
}


def samples():
    root = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd=Path(__file__).parent,
                          capture_output=True, text=True).stdout.strip()
    return Path(os.environ.get("SAMPLES") or Path(root).parent / ".build/samples")


@unittest.skipUnless(samples().is_dir(), "needs photos from cameras")
class FirstMegabyteTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.photos = defaultdict(dict)
        for path in samples().rglob("*"):
            if path.suffix.lower() in {suffix for suffix, _ in FORMATS.values()}:
                with path.open("rb") as file:
                    start = file.read(1 << 20)
                for name, (suffix, maker) in FORMATS.items():
                    if path.suffix.lower() == suffix and maker in start:
                        cls.photos[name][path] = start

    def check(self, name):
        photos = self.photos[name]
        if len(photos) < 2:
            self.skipTest(f"needs two photos: {name}")
        shots = defaultdict(set)
        for path, start in photos.items():
            shots[hashlib.sha256(start).digest()].add(path)
        for paths in shots.values():
            contents = {hashlib.sha256(path.read_bytes()).digest() for path in paths} if len(paths) > 1 else paths
            self.assertEqual(len(contents), 1, "two photos share their first megabyte. Compare whole files for this format")
        # Equal headers alone wouldn't tell two shots of a burst apart. Most of the megabyte has to be the picture.
        starts = list(photos.values())
        for i, a in enumerate(starts):
            for b in starts[:i]:
                if a != b:
                    different = [x != y for x, y in zip(a[::4096], b[::4096])]
                    self.assertGreater(sum(different), len(different) / 2)

    def test_iphone_dng(self): self.check("iPhone DNG")
    def test_sony_arw(self): self.check("Sony ARW")
    def test_ricoh_dng(self): self.check("Ricoh DNG")
    def test_jpeg(self): self.check("JPEG")


if __name__ == "__main__":
    unittest.main()
