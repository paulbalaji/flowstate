"""Render, relink and capture with the tools that Scripts/zig.sh tools builds."""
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
    from .mcp_checks import Client, check_cancel, check_wire
else:
    from tone_metrics import read_tiff
    from mcp_checks import Client, check_cancel, check_wire

SETTINGS = '''<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
    crs:Exposure2012="1.0"/></rdf:RDF>'''


def records(project):
    with sqlite3.connect(project) as db:
        return [json.loads(row[0]) for row in db.execute("SELECT record FROM photos ORDER BY rowid")]


@unittest.skipUnless(all(os.getenv(key) for key in ("FLOWSTATE_CLI", "RENDER_PAIRS", "SCREENSHOTS")), "requires Scripts/zig.sh tools")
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

    def cli(self, *arguments, input=None, timeout=30):
        return subprocess.check_output([os.environ["FLOWSTATE_CLI"], *arguments], input=input, timeout=timeout)

    def test_an_xmp_adjustment_reaches_the_jpeg_and_the_tiff(self):
        pair = {"raw": str(self.source), "settings": str(self.settings)}
        result, tiff = json.loads(self.cli("render", "--pairs", self.root, input=json.dumps([pair, dict(pair, tiff=True)]).encode()))
        self.assertTrue(result["written"], result)
        self.assertTrue(tiff["written"], tiff)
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
        self.assertIn("A project recovery file already exists here.", refused.stderr)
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

    def test_read_only_commands_and_exclusive_output(self):
        inputs = self.root / "inputs"
        inputs.mkdir()
        original = inputs / self.source.name
        self.source.rename(original)
        project = inputs / "fixture.flowstate"
        manifest = self.root / "project.json"
        manifest.write_text(json.dumps([dict(id="master", raw=str(original), rating=4, flag="pick")]))
        self.render("--mirror", manifest, project, self.root)

        def snapshot():
            return (inputs.stat().st_mtime_ns,
                    {p.name: (p.stat().st_mtime_ns, p.read_bytes()) for p in inputs.iterdir()})

        before = snapshot()
        photo, = json.loads(self.cli("photos", project))
        self.assertEqual((photo["flag"], photo["stars"], photo["name"]), ("pick", 4, original.name))
        row, = json.loads(self.cli("photos", inputs))
        self.assertEqual((row["flag"], row["stars"], row["id"]), ("none", 0, photo["id"]))

        numbers = json.loads(self.cli("preview", original, "--numbers", "--region", "2,5,3,4"))
        self.assertNotIn("jpeg", numbers)
        self.assertEqual((numbers["width"], numbers["height"]), (3, 4))
        self.assertEqual(sum(numbers["numbers"]["histogram"]["red"]), 12)
        self.assertEqual(numbers["numbers"]["medianColour"], dict(red=80, green=80, blue=80))
        self.assertAlmostEqual(numbers["numbers"]["sharpness"], 0)
        self.assertEqual(snapshot(), before)

        edit = self.root / "edit.json"
        recipe = dict(renderingVersion=numbers["renderingVersion"], edits=records(project)[0]["edits"])
        for invalid, expected in (
            (dict(recipe, renderingVersion=recipe["renderingVersion"] + 1), b"rendering version"),
            (dict(recipe, edits=dict(recipe["edits"], white=dict(temperature=5500, tint=0, future=1))), b"white.future"),
        ):
            edit.write_text(json.dumps(invalid))
            failure = subprocess.run([os.environ["FLOWSTATE_CLI"], "preview", original, "--record", edit, "--numbers"],
                                     capture_output=True, timeout=30)
            self.assertEqual(failure.stdout, b"")
            self.assertEqual(failure.returncode, 3)
            self.assertIn(expected, failure.stderr)

        output = self.root / "result.jpg"
        self.cli("render", original, "--output", output)
        saved = output.read_bytes()
        for target in (output, original, project):
            refused = subprocess.run([os.environ["FLOWSTATE_CLI"], "render", original, "--output", target],
                                     capture_output=True, timeout=30)
            self.assertIn(refused.returncode, (2, 5))
            self.assertEqual(refused.stdout, b"")
        self.assertEqual(output.read_bytes(), saved)
        refused = subprocess.run([os.environ["FLOWSTATE_CLI"], "preview", original, "--jpeg", output],
                                 capture_output=True, timeout=30)
        self.assertEqual(refused.returncode, 5)
        self.assertIn(os.fsencode(output), refused.stderr)
        self.assertIn(b"Choose a new output name", refused.stderr)
        absent = self.root / "missing.json"
        refused = subprocess.run([os.environ["FLOWSTATE_CLI"], "preview", original, "--edits", absent, "--numbers"],
                                 capture_output=True, timeout=30)
        self.assertEqual(refused.returncode, 3)
        self.assertIn(os.fsencode(absent), refused.stderr)
        self.assertIn(b"file is missing", refused.stderr)
        self.assertEqual(snapshot(), before)

        recovery = project.with_name(project.name + "-wal")
        recovery.write_bytes(b"keep")
        pending = snapshot()
        refused = subprocess.run([os.environ["FLOWSTATE_CLI"], "photos", project], capture_output=True, timeout=30)
        self.assertEqual(refused.returncode, 3)
        self.assertEqual(refused.stdout, b"")
        self.assertEqual(snapshot(), pending)

        newer = self.root / "future.flowstate"
        newer.write_bytes(project.read_bytes())
        with sqlite3.connect(newer) as db:
            db.execute("PRAGMA user_version = 999")
        refused = subprocess.run([os.environ["FLOWSTATE_CLI"], "photos", newer], capture_output=True, timeout=30)
        self.assertEqual(refused.returncode, 3)
        self.assertIn(b"newer version", refused.stderr)

    def test_output_refuses_a_dangling_link(self):
        target = self.root / "unwritten.jpg"
        link = self.root / "linked.jpg"
        link.symlink_to(target.name)
        result = subprocess.run([os.environ["FLOWSTATE_CLI"], "render", self.source, "--output", link],
                                capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 5, result.stderr)
        self.assertEqual(link.readlink(), Path(target.name))
        self.assertFalse(target.exists())

    def test_the_edit_guide_and_saved_preset_round_trip(self):
        guide = json.loads(self.cli("edits", self.source))
        exposure, = (row for row in guide["sliders"] if row["key"] == "exposure")
        self.assertEqual((exposure["name"], exposure["range"], exposure["start"]), ("Exposure", [-5, 5], 0))
        self.assertEqual(exposure["value"], 0)
        self.assertNotIn("record", guide)
        recipe = dict(exposure=0.75, contrast=20, shadows=-30)
        edit = self.root / "edits.json"
        edit.write_text(json.dumps(recipe))
        preset = self.root / "Saved.fspreset"
        result = json.loads(self.cli("preset", self.source, "--edits", edit, "--output", preset))
        self.assertEqual(result["name"], "Saved")
        self.assertEqual(result["unsupported"], [])
        bytes_before = preset.read_bytes()
        rejected = subprocess.run([os.environ["FLOWSTATE_CLI"], "preset", self.source, "--edits", edit, "--output", preset],
                                  capture_output=True, timeout=30)
        self.assertEqual(rejected.returncode, 5)
        self.assertEqual(preset.read_bytes(), bytes_before)
        original, reapplied = self.root / "recipe.tif", self.root / "preset.tif"
        self.cli("render", self.source, "--edits", edit, "--output", original)
        self.cli("render", self.source, "--preset", preset, "--output", reapplied)
        self.assertEqual(original.read_bytes(), reapplied.read_bytes())

    def test_slider_values_are_sparse_and_invalid_edits_precede_decode(self):
        edit = self.root / "edits.json"
        edit.write_text(json.dumps(dict(exposure=0.503, contrast=20, saturation=-20, temperature=5200, shadows=-30)))
        guide = json.loads(self.cli("edits", self.source, "--edits", edit))
        values = {row["key"]: row["value"] for row in guide["sliders"]}
        self.assertEqual([values[key] for key in ("exposure", "contrast", "saturation", "temperature", "shadows")],
                         [0.5, 20, -20, 5200, -30])
        self.assertEqual(guide["used"], dict(exposure=0.5))
        self.assertEqual(values["highlights"], 0)

        def reject(arguments, fragment):
            # An invalid adjustment must win even when the source cannot be opened.
            result = subprocess.run([os.environ["FLOWSTATE_CLI"], "preview", self.root / "missing.jpg", "--numbers", *arguments],
                                    capture_output=True, timeout=30)
            self.assertEqual(result.returncode, 3, result.stderr)
            self.assertIn(fragment, result.stderr)
            self.assertFalse(result.stdout)

        for settings, reason in [
            ('{"exposure":50}', b"Exposure (exposure) got 50"),
            ('{"contrast":101}', b"Contrast (contrast) got 101"),
            ('{"exposure":"0.5"}', b'got the text "0.5"'),
            ('{"exposure":"NaN"}', b"Exposure"),
            ('{"exposure":true}', b"got true"),
            ('{"exposre":0.5}', b"Did you mean exposure?"),
            ('{"Contrast":20}', b"Use contrast."),
            ('{"filmGrain":20}', b"Did you mean film.grain?"),
            ('{"temp":5200}', b"unavailable"),
            ('{"profile":"Imaginary"}', b"Profile got"),
            ('{"profile":"Fast","film.push":0}', b"Fast has no Push slider"),
            ('{"profile":"Soft","film.push":2.01}', b"Push (film.push) got 2.01"),
            ('{"curves.shadowSplit":60,"curves.midtoneSplit":51}', b"Curve boundaries"),
            ('{"exposure":1,}', b"cannot end"),
            ('{"exposure":1,"exposure":2}', b'Duplicate key "exposure"'),
            ('{"exposure":1,"exposure":500}', b'Duplicate key "exposure"'),
            (r'{"\u0065xposure":1,"exposure":2}', b'Duplicate key "exposure"'),
        ]:
            edit.write_text(settings)
            reject(["--edits", edit], reason)
        edit.write_bytes('{"exposure":1,"exposure":2}'.encode("utf-16"))
        reject(["--edits", edit], b"Use UTF-8 JSON")

        record = self.root / "edits-record.json"
        project = self.root / "values.flowstate"
        manifest = self.root / "values-project.json"
        manifest.write_text(json.dumps([dict(id="fixture", raw=str(self.source))]))
        self.render("--mirror", manifest, project, self.root)
        initial, = records(project)
        rendering = json.loads(self.cli("preview", self.source, "--numbers"))["renderingVersion"]
        base = initial["edits"]
        for key, value in [("contrast", 20), ("turns", 7), ("centerX", 5), ("centerY", -1)]:
            record.write_text(json.dumps(dict(renderingVersion=rendering, edits={**base, key: value})))
            reject(["--record", record], key.encode())
        record.write_text(f'{{"renderingVersion":{rendering},"edits":{{"exposure":1,"exposure":500}}}}')
        reject(["--record", record], b'Duplicate key "exposure"')

        record.write_text(json.dumps(dict(renderingVersion=rendering,
                                          edits={**base, "framing": dict(rect=[0.1, 0.1, 0.9, 0.9], angle=-6)})))
        guide = json.loads(self.cli("edits", self.source, "--record", record))
        angle, = (row for row in guide["sliders"] if row["key"] == "angle")
        self.assertEqual(angle["value"], 6)
        reject([], b"file is missing")

    def test_dormant_slider_values_are_reported(self):
        edit = self.root / "dormant.json"
        edit.write_text(json.dumps({"finishing.lumaDetail": 30, "finishing.masking": 60, "colour.grayMixer.Red": 80}))
        report = json.loads(self.cli("edits", self.source, "--edits", edit))
        self.assertEqual(set(report["noEffect"]), {"finishing.lumaDetail", "finishing.masking", "colour.grayMixer.Red"})
        edit.write_text(json.dumps(dict(profile="Monochrome", saturation=20)))
        report = json.loads(self.cli("edits", self.source, "--edits", edit))
        self.assertEqual(report["noEffect"], ["saturation"])

    def test_slider_inputs_refuse_a_step_past_either_end(self):
        guide = json.loads(self.cli("edits", self.source))
        self.assertGreaterEqual(len(guide["sliders"]), 55)
        edit = self.root / "slider.json"
        for row in guide["sliders"]:
            key = row["key"]
            low, high = row["range"]
            fields = dict(profile="Soft") if key.startswith("film.") else {}
            for value in [low - 0.01, high + 0.01]:
                edit.write_text(json.dumps({key: value, **fields}))
                result = subprocess.run([os.environ["FLOWSTATE_CLI"], "edits", self.source, "--edits", edit],
                                        capture_output=True, timeout=180)
                self.assertEqual(result.returncode, 3, (key, value, result.stderr))
                self.assertIn(row["name"].encode(), result.stderr)

    def test_mcp_protocols_and_folder_boundaries(self):
        check_wire(self, os.environ["FLOWSTATE_CLI"], self.root, self.source)

    def test_mcp_refuses_a_replaced_photo(self):
        inputs, outputs = self.root / "photos", self.root / "exports"
        inputs.mkdir()
        outputs.mkdir()
        original = inputs / "Numbered.jpg"
        self.source.rename(original)
        with Client(os.environ["FLOWSTATE_CLI"], inputs, outputs, modern=True) as client:
            client.connect()
            self.assertEqual(client.data("photos")["photos"][0]["width"], 96)
            replacement = self.root / "replacement.jpg"
            Image.new("RGB", (120, 80), "orange").save(replacement)
            replacement.replace(original)
            for tool, arguments in [("controls", {}), ("look", {}), ("export", {"format": "jpeg"})]:
                error = client.call(tool, photo=1, **arguments)
                self.assertTrue(error["isError"], tool)
                self.assertEqual(error["content"][0]["text"], "Photo 1 changed. List the photos again.")
            self.assertEqual(list(outputs.iterdir()), [])
            listed = client.data("photos")
            self.assertEqual(listed["total"], 1)
            self.assertEqual([(row["photo"], row["width"]) for row in listed["photos"]], [(2, 120)])
            for tool, arguments in [("controls", {}), ("look", {}), ("export", {"format": "jpeg"})]:
                error = client.call(tool, photo=1, **arguments)
                self.assertTrue(error["isError"], tool)
                self.assertEqual(error["content"][0]["text"], "Photo 1 changed. List the photos again.")
            self.assertEqual(client.data("export", photo=2, format="jpeg")["file"], "Photo-2.jpg")

    def test_mcp_keeps_numbered_photos_after_refresh(self):
        inputs, outputs = self.root / "photos", self.root / "exports"
        inputs.mkdir()
        outputs.mkdir()
        source = self.source.read_bytes()
        for number in range(1, 17):
            (inputs / f"B{number:02}.jpg").write_bytes(source)
        Image.new("RGB", (120, 80), "orange").save(inputs / "B17.jpg")
        edits = {"contrast": 20}
        with Client(os.environ["FLOWSTATE_CLI"], inputs, outputs, save_presets=True) as client:
            client.connect()
            self.assertEqual(client.data("photos")["next"], 17)
            last = client.data("photos", start=17)["photos"][0]
            look = client.call("look", photo=17, edits=edits)
            controls = client.call("controls", photo=17)
            (inputs / "A.jpg").write_bytes(source)
            first = client.data("photos")
            self.assertEqual((first["total"], first["next"]), (18, 17))
            self.assertEqual([row["photo"] for row in first["photos"]], list(range(1, 17)))
            refreshed = client.call("look", photo=17, edits=edits)
            self.assertEqual(json.loads(refreshed["content"][0]["text"])["width"], 120)
            self.assertEqual(refreshed, look)
            self.assertEqual(client.call("controls", photo=17), controls)
            delivery = client.data("export", photo=17, edits=edits, format="jpeg")
            with Image.open(outputs / delivery["file"]) as image:
                self.assertEqual(image.size, (120, 80))
            self.assertEqual(client.data("save_preset", name="Last Photo", edits=edits)["file"], "Last Photo.fspreset")
            later = client.data("photos", start=first["next"])["photos"]
            self.assertEqual(later[0], last)
            self.assertEqual([(row["photo"], row["width"]) for row in later], [(17, 120), (18, 96)])

    def test_mcp_paginates_across_removed_photo_numbers(self):
        inputs, outputs = self.root / "photos", self.root / "exports"
        inputs.mkdir()
        outputs.mkdir()
        source = self.source.read_bytes()
        for number in range(1, 36):
            (inputs / f"{number:02}.jpg").write_bytes(source)
        with Client(os.environ["FLOWSTATE_CLI"], inputs, outputs, modern=True) as client:
            client.connect()
            self.assertEqual(client.data("photos")["total"], 35)
            (inputs / "03.jpg").unlink()
            expected = [number for number in range(1, 36) if number != 3]
            page = client.data("photos")
            self.assertEqual(page["next"], 18)
            (inputs / "18.jpg").unlink()
            expected.remove(18)
            page = client.data("photos")
            self.assertEqual(page["next"], 19)
            self.assertEqual(client.data("photos", start=18), client.data("photos", start=19))
            for offset in (0, 16, 32):
                self.assertEqual(page["total"], len(expected))
                self.assertEqual([row["photo"] for row in page["photos"]], expected[offset:offset + 16])
                # Resume at the next existing number, including across gaps.
                next_page = expected[offset + 16:offset + 17]
                self.assertEqual(page.get("next"), next_page[0] if next_page else None)
                if next_page:
                    page = client.data("photos", start=page["next"])
            for number in (3, 18):
                refused = client.call("look", photo=number)
                self.assertTrue(refused["isError"])
                self.assertEqual(refused["content"][0]["text"], f"Photo {number} changed. List the photos again.")

    def test_mcp_explains_curve_split_errors(self):
        outputs = self.root / "exports"
        inputs = self.root / "photos"
        outputs.mkdir()
        inputs.mkdir()
        self.source.rename(inputs / self.source.name)
        with Client(os.environ["FLOWSTATE_CLI"], inputs, outputs, modern=True) as client:
            client.connect()
            for edits, shown in [({"curves.shadowSplit": 49.49}, "49.49"),
                                 ({"curves.shadowSplit": 20.2, "curves.midtoneSplit": 21.1}, "[20.2, 21.1]")]:
                with self.subTest(edits=edits):
                    refused = client.call("look", photo=1, edits=edits)
                    message = refused["content"][0]["text"]
                    self.assertTrue(refused["isError"])
                    self.assertIn("Curve boundaries must run from Shadows to Midtones to Highlights, at least one step apart.", message)
                    self.assertIn(shown, message)
                    if len(edits) == 1:
                        self.assertIn("Enter a number from 1 to 49.", message)
            refused = client.call("look", photo=1, edits={"curves.highlightSplit": 99.4})
            self.assertTrue(refused["isError"])
            self.assertIn("got 99.4. Enter a number", refused["content"][0]["text"])

    def test_mcp_cancel_busy_work_and_close_stdin(self):
        check_cancel(self, os.environ["FLOWSTATE_CLI"], self.root)

    def test_command_line_examples(self):
        import shlex

        if __package__:
            from .synthetic_dng import write_target
        else:
            from synthetic_dng import write_target

        originals = self.root / "photos"
        originals.mkdir()
        photo = originals / "Chart.dng"
        write_target(photo)
        project = self.root / "closed.flowstate"
        manifest = self.root / "manifest.json"
        manifest.write_text(json.dumps([dict(id="chart", raw=str(photo))]))
        self.render("--mirror", manifest, project, self.root)

        docs = Path(__file__).resolve().parents[1] / "docs/command-line.md"
        script = docs.read_text().split("```sh\n", 1)[1].split("```", 1)[0]
        values = dict(cli=os.environ["FLOWSTATE_CLI"], photo=photo, folder=originals, project=project)
        lines = [f"{line.partition('=')[0]}={shlex.quote(str(values[line.partition('=')[0]]))}"
                 if line.partition("=")[0] in values else line for line in script.splitlines()]
        result = subprocess.run(["/bin/bash", "-e", "-o", "pipefail", "-c", "\n".join(lines)],
                                cwd=self.root, capture_output=True, text=True, timeout=180)
        self.assertEqual(result.returncode, 0, result.stderr)
        replies = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual(len(replies), 9)
        self.assertEqual(replies[-1]["format"], "TIFF")
        for name in ("preview.jpg", "crop.jpg", "recipe.json", "delivery.jpg", "treatment.fspreset", "print.tif"):
            self.assertGreater((self.root / name).stat().st_size, 0, name)

    def test_both_demo_workspaces_can_be_captured(self):
        subprocess.run([os.environ["SCREENSHOTS"], self.root, self.source], check=True)
        for scene in ("develop", "library"):
            with Image.open(self.root / f"{scene}.jpg") as frame:
                self.assertGreaterEqual(frame.width, 1320)
                self.assertGreaterEqual(frame.height, 830)
                self.assertEqual(frame.width * 830, frame.height * 1320)


if __name__ == "__main__":
    unittest.main()
