"""Render, relink and capture with the tools that Scripts/zig.sh tools builds. Set RENDER_PAIRS and SCREENSHOTS to their absolute paths."""
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest
from urllib.parse import unquote, urlsplit

from PIL import Image

if __package__:
    from .tone_metrics import read_tiff
else:
    from tone_metrics import read_tiff

SETTINGS = '''<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
    crs:Exposure2012="1.0"/></rdf:RDF>'''


def records(project):
    with sqlite3.connect(project) as db:
        return [json.loads(row[0]) for row in db.execute("SELECT record FROM photos ORDER BY rowid")]


@unittest.skipUnless(os.getenv("RENDER_PAIRS") and os.getenv("SCREENSHOTS"), "requires Scripts/zig.sh tools")
class AppToolTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.source, self.settings = self.root / "source.jpg", self.root / "settings.xmp"
        Image.new("RGB", (96, 64), (80, 80, 80)).save(self.source)
        self.settings.write_text(SETTINGS)

    def render(self, *arguments):
        return subprocess.check_output([os.environ["RENDER_PAIRS"], *arguments])

    def test_an_xmp_adjustment_reaches_the_jpeg_and_the_tiff(self):
        pair = {"raw": str(self.source), "settings": str(self.settings)}
        (self.root / "inputs.json").write_text(json.dumps([pair, dict(pair, tiff=True)]))
        self.render(self.root)
        result = json.loads((self.root / "0.json").read_text())
        self.assertTrue(result["written"], result)
        self.assertIn("Exposure2012", result["supported"])
        with Image.open(self.root / "0/frame-0001.jpg") as output:
            self.assertEqual(output.size, (96, 64))
            self.assertGreater(output.convert("RGB").getpixel((48, 32))[0], 80)
        rgb = read_tiff(self.root / "1/frame-0001.tif")
        self.assertEqual(rgb.shape, (64, 96, 3))
        self.assertGreater(rgb[32, 48, 0], 80 * 257)

    def test_a_mirrored_project_survives_recovery_and_relinking(self):
        manifest, project = self.root / "manifest.json", self.root / "fixture.flowstate"
        row = dict(raw=str(self.source), albums=["Selects"], rating=4, flag="pick")
        manifest.write_text(json.dumps([dict(row, id="master", settings=str(self.settings)),
                                        dict(row, id="copy", master="master", mono=True)]))
        original = self.source.read_bytes()
        mirror = ["--mirror", manifest, project, self.root]
        journal = self.root / "fixture.flowstate-journal"
        journal.write_bytes(b"recovery")
        refused = subprocess.run([os.environ["RENDER_PAIRS"], *mirror], capture_output=True, text=True)
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("A catalogue recovery file already exists here.", refused.stderr)
        self.assertEqual(journal.read_bytes(), b"recovery")
        self.assertFalse(project.exists())
        journal.unlink()

        self.render(*mirror)
        saved = records(project)
        self.assertEqual(len(saved), 2)
        self.assertEqual(saved[0]["url"], saved[1]["url"])
        self.assertEqual(saved[0]["edits"]["exposure"], 1)
        self.assertEqual(saved[1]["virtualCopy"], "copy")
        self.assertEqual(saved[1]["edits"]["basic"]["profile"], "Monochrome")
        self.assertEqual([photo["albums"] for photo in saved], [["Selects"]] * 2)
        self.assertEqual(self.source.read_bytes(), original)

        moved = self.root / "new location.jpg"
        self.source.rename(moved)
        candidate, = json.loads(self.render("--find-original", project, self.source, self.root))
        self.assertTrue(moved.samefile(candidate))
        self.render("--relink", project, self.source, moved)
        updated = records(project)
        target = updated[0]["url"]
        self.assertTrue(moved.samefile(unquote(urlsplit(target).path)))
        self.assertEqual(updated, [dict(photo, url=target) for photo in saved])
        self.assertEqual(moved.read_bytes(), original)

    def test_both_demo_workspaces_can_be_captured(self):
        subprocess.run([os.environ["SCREENSHOTS"], self.root, self.source], check=True)
        for scene in ("develop", "library"):
            with Image.open(self.root / f"{scene}.jpg") as frame:
                self.assertGreaterEqual(frame.width, 1320)
                self.assertGreaterEqual(frame.height, 830)
                self.assertEqual(frame.width * 830, frame.height * 1320)


if __name__ == "__main__":
    unittest.main()
