"""Wire and confinement checks against the packaged command."""
import base64
import io
import json
import os
from pathlib import Path
import select
import subprocess
import stat
import time

from PIL import Image, TiffImagePlugin


class Client:
    def __init__(self, command, photo_dir, output_dir, *, modern=False, names=False, save_presets=False):
        self.modern = modern
        self.home = output_dir.parent / "headless-app-home"
        switches = [flag for enabled, flag in ((names, "--names"), (save_presets, "--save-presets")) if enabled]
        self.process = subprocess.Popen(
            [command, "mcp", "--photos", photo_dir, "--export", output_dir, *switches],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0,
            env={**os.environ, "FLOWSTATE_HOME": str(self.home), "FLOWSTATE_BACKGROUND": "1"},
        )
        self.next = 0
        self.waiting = bytearray()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.process.stdin.close()
        try:
            code = self.process.wait(timeout=15)
            if exc[0] is None:
                if code != 0:
                    raise AssertionError(self.process.stderr.read().decode())
                assert not self.home.exists(), "MCP opened an app settings directory"
        finally:
            if self.process.poll() is None:
                self.process.kill()
                self.process.wait()
            self.process.stdout.close()
            self.process.stderr.close()

    def send(self, method, params=None, *, notification=False):
        message = {"jsonrpc": "2.0", "method": method}
        params = dict(params or {})
        if self.modern and not notification:
            meta = params.setdefault("_meta", {})
            meta.setdefault("io.modelcontextprotocol/protocolVersion", "2026-07-28")
            meta.setdefault("io.modelcontextprotocol/clientCapabilities", {})
        if not notification:
            self.next += 1
            message["id"] = self.next
        if params:
            message["params"] = params
        self.raw(json.dumps(message).encode())
        return message.get("id")

    def raw(self, message):
        data = memoryview(message + b"\n")
        while data:
            data = data[self.process.stdin.write(data):]

    def receive(self, seconds=30):
        end = time.monotonic() + seconds
        while b"\n" not in self.waiting:
            timeout = max(0, end - time.monotonic())
            if not select.select([self.process.stdout], [], [], timeout)[0]:
                raise AssertionError("No MCP reply")
            chunk = os.read(self.process.stdout.fileno(), 8192)
            if not chunk:
                raise AssertionError("MCP closed stdout")
            self.waiting.extend(chunk)
        line, _, rest = self.waiting.partition(b"\n")
        self.waiting = bytearray(rest)
        return json.loads(line)

    def result(self, method, params=None):
        identifier = self.send(method, params)
        result = self.receive()
        assert result["id"] == identifier, result
        return result

    def connect(self):
        if self.modern:
            found = self.result("server/discover")["result"]
            assert found["supportedVersions"] == ["2026-07-28"], found
            assert found["resultType"] == "complete", found
            assert found["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "flowstate", found
            assert found["cacheScope"] == "private" and found["ttlMs"] == 0, found
        else:
            found = self.result("initialize", {
                "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "checks", "version": "1"},
            })["result"]
            assert found["protocolVersion"] == "2025-11-25", found
            self.send("notifications/initialized", notification=True)
        return self.result("tools/list")["result"]["tools"]

    def call(self, tool, **arguments):
        result = self.result("tools/call", {"name": tool, "arguments": arguments})
        body = result["result"]
        assert (body.get("resultType") == "complete") == self.modern, result
        return body

    def data(self, tool, **arguments):
        body = self.call(tool, **arguments)
        assert not body["isError"], body
        return json.loads(body["content"][0]["text"])


def check_wire(test, command, root, source):
    photos = root / "wire-photos"
    outputs = root / "wire-exports"
    photos.mkdir()
    outputs.mkdir()
    photo = photos / "private original.jpg"
    with Image.open(source) as image:
        exif = Image.Exif()
        exif[270] = "Private source description"
        exif[306] = "2027:01:01 22:00:00"
        exif[315] = "Private source artist"
        exif[34665] = {42036: "Private lens model"}
        rational = TiffImagePlugin.IFDRational
        exif[34853] = {1: "S", 2: (rational(12), rational(30), rational(0)),
                       3: "E", 4: (rational(34), rational(15), rational(0))}
        image.save(photo, exif=exif)
    project = photos / "project.flowstate"
    project.write_bytes(b"original project fixture")
    outside = root / "outside.jpg"
    Image.new("RGB", (640, 480), "magenta").save(outside)
    (photos / "outside.jpg").symlink_to(outside)
    (photos / "outside-folder").symlink_to(root, target_is_directory=True)
    absent = root / "unwritten.jpg"
    (outputs / "Photo-1.jpg").symlink_to(absent)
    (outputs / "Guarded.fspreset").symlink_to(absent)
    mode_reference = root / "ordinary-file"
    mode_reference.touch()
    untouched = {p: p.read_bytes() for p in (photo, project, outside)}
    before = sorted(p.name for p in photos.iterdir())
    for modern in (False, True):
        with Client(command, photos, outputs, modern=modern) as client:
            schemas = client.connect()
            test.assertEqual([tool["name"] for tool in schemas], ["photos", "controls", "look", "export"])
            refused = client.result("tools/call", {"name": "save_preset", "arguments": {"name": "Disabled", "edits": {}}})
            test.assertEqual(refused["error"]["message"], "Unknown tool.")
            test.assertFalse((outputs / "Disabled.fspreset").exists())
        with Client(command, photos, outputs, modern=modern, save_presets=True) as client:
            schemas = client.connect()
            test.assertEqual([tool["name"] for tool in schemas], ["photos", "controls", "look", "export", "save_preset"])
            test.assertFalse(any("path" in tool["inputSchema"]["properties"] for tool in schemas))
            row, = client.data("photos")["photos"]
            test.assertEqual((row["photo"], row["width"], row["height"]), (1, 96, 64))
            test.assertTrue({"name", "date", "captureTime", "location", "path", "lens"}.isdisjoint(row))
            test.assertIn("contrast -100", client.call("controls", photo=1)["content"][0]["text"])
            controls = client.call("controls", photo=1, group="All")["content"][0]["text"]
            test.assertIn("colour.mixer.Red.hue", controls)
            test.assertRegex(controls, r"curves\.composite\.points\.0\.y[^\n]* start 0:")
            test.assertRegex(controls, r"curves\.composite\.points\.1\.y[^\n]* start 255:")
            test.assertNotIn("*", controls)
            film = client.call("controls", group="Profile")["content"][0]["text"]
            for item in ("Soft", "Fast has no Push", "film.strength 0…100 start 100",
                         "film.push 0…2 start 0", "film.grain 0…100 start 25"):
                test.assertIn(item, film)
            fast = client.call("look", photo=1, edits={"profile": "Fast", "film.push": 0})
            test.assertTrue(fast["isError"])
            test.assertIn("Fast has no Push slider", fast["content"][0]["text"])
            groups = client.call("controls", photo=1, group="Strange")["content"][0]["text"]
            test.assertIn("Basic", groups)
            test.assertIn("Colour Mixer", groups)
            look_schema = next(tool for tool in schemas if tool["name"] == "look")
            example = json.JSONDecoder().raw_decode(look_schema["description"].split("Example: ", 1)[1])[0]
            test.assertEqual(example["photos"], [1, 2])
            test.assertEqual(set(example["edits"]), {"exposure", "contrast"})
            failures = client.call("look", photo=1, edits={"Exposure": 1, "Contrast": 20, "exposre": 1, "highlights": 150})
            test.assertTrue(failures["isError"])
            for reason in ("Use exposure.", "Use contrast.", "Did you mean exposure?", "Highlights"):
                test.assertIn(reason, failures["content"][0]["text"])
            look = client.call("look", photo=1, edits={"contrast": 20},
                               region={"x": 2, "y": 5, "width": 3, "height": 4})
            image = look["content"][1]
            test.assertEqual(image["mimeType"], "image/jpeg")
            with Image.open(io.BytesIO(base64.b64decode(image["data"]))) as preview:
                test.assertEqual(preview.size, (3, 4))
                exif = preview.getexif()
                # ImageIO adds its own resolution and pixel dimensions.
                test.assertTrue({270, 306, 315, 34853}.isdisjoint(exif))
                test.assertTrue({36867, 36868}.isdisjoint(exif.get_ifd(34665)))
            warm = client.call("look", photo=1, edits={"exposure": 0.5})["content"][1]["data"]
            with Client(command, photos, outputs, modern=modern) as fresh:
                fresh.connect()
                cold = fresh.call("look", photo=1, edits={"exposure": 0.5})["content"][1]["data"]
            test.assertEqual(warm, cold)
            test.assertTrue(client.call("look", photo=2)["isError"])
            test.assertTrue(client.call("look", photo=1, path=str(outside))["isError"])
            bounds = client.call("look", photo=1, region=dict(x=150, y=0, width=2, height=2))
            test.assertEqual(bounds["content"][0]["text"], "The region is outside the preview of photo 1.")
            invalid = client.call("look", photo=1, edits={"exposure": 50})
            test.assertIn("Exposure", invalid["content"][0]["text"])
            test.assertTrue(client.call("save_preset", name="../outside", edits={"contrast": 20})["isError"])
            test.assertTrue(client.call("save_preset", name="https://example.org", edits={"contrast": 20})["isError"])
            name = client.data("export", photo=1, edits={"contrast": 20}, format="jpeg")["file"]
            test.assertIn(name, ("Photo-1-2.jpg", "Photo-1-3.jpg"))
            test.assertTrue((outputs / name).is_file())
            test.assertEqual(stat.S_IMODE((outputs / name).stat().st_mode), stat.S_IMODE(mode_reference.stat().st_mode))
            test.assertTrue(client.call("save_preset", name="Guarded", edits={})["isError"])
            test.assertFalse(absent.exists())
            tiff = client.data("export", photo=1, edits={}, format="tiff")["file"]
            with Image.open(outputs / tiff) as delivered:
                bits = delivered.tag_v2[258]
                test.assertIn(len(bits), (3, 4))
                test.assertEqual(bits, (16,) * len(bits))
            preset = f"Night {int(modern)}"
            test.assertEqual(client.data("save_preset", edits={"contrast": 20}, name=preset)["file"], preset + ".fspreset")
            test.assertTrue(client.call("save_preset", edits={"contrast": -20}, name=preset)["isError"])
            client.raw(b"x" * (64 * 1024 + 1))
            test.assertEqual(client.receive()["error"]["code"], -32600)
            client.raw(b"{")
            test.assertEqual(client.receive()["error"]["code"], -32700)
            test.assertIn("result", client.result("ping"))
            if modern:
                wrong = client.result("tools/list", {"_meta": {
                    "io.modelcontextprotocol/protocolVersion": "2030-01-01",
                    "io.modelcontextprotocol/clientCapabilities": {},
                }})
                test.assertEqual(wrong["error"]["code"], -32022)
    with Client(command, photos, outputs, names=True) as client:
        client.connect()
        row = client.data("photos")["photos"][0]
        test.assertEqual(row["name"], photo.name)
        test.assertEqual(row["lens"], "Private lens model")
        test.assertEqual(row["location"], {"latitude": -12.5, "longitude": 34.25})
        # A link replacing a known photo number after discovery is refused.
        parked = photos / "parked.jpg"
        photo.rename(parked)
        photo.symlink_to(outside)
        test.assertTrue(client.call("look", photo=1)["isError"])
        photo.unlink()
        parked.rename(photo)
        number = client.data("photos")["photos"][0]["photo"]
        # A new directory or symlink at the chosen output path cannot move writes.
        moved = root / "export-anchor"
        outputs.rename(moved)
        outputs.symlink_to(root, target_is_directory=True)
        filename = client.data("export", photo=number, format="jpeg")["file"]
        test.assertTrue((moved / filename).is_file())
        test.assertFalse((root / filename).exists())
        outputs.unlink()
        moved.rename(outputs)
    test.assertEqual({p: p.read_bytes() for p in untouched}, untouched)
    test.assertEqual(sorted(p.name for p in photos.iterdir()), before)
    test.assertTrue((outputs / "Photo-1.jpg").is_symlink())
    test.assertEqual((outputs / "Photo-1.jpg").readlink(), absent)
    test.assertEqual((outputs / "Guarded.fspreset").readlink(), absent)
    test.assertFalse(absent.exists())
    test.assertFalse(any(p.name.endswith(".partial") for p in outputs.iterdir()))
    check_set(test, command, root, source)


def check_set(test, command, root, source):
    photos = root / "set-photos"
    photos.mkdir()
    (photos / "1.jpg").write_bytes(source.read_bytes())
    # This deliberately makes one large preview to fill the encoded reply.
    Image.frombytes("RGB", (512, 512), os.urandom(512 * 512 * 3)).save(photos / "2.jpg", quality=97)
    for modern in (False, True):
        output = root / f"set-output-{modern}"
        output.mkdir()
        with Client(command, photos, output, modern=modern) as client:
            client.connect()
            listed = client.data("photos")
            test.assertEqual([row["raw"] for row in listed["photos"]], [False, False])
            controls = client.call("controls")["content"][0]["text"]
            test.assertIn("RAW uses temp 2000…50000 kelvin instead of temperature", controls)
            test.assertIn("colour.mixer.Red.hue", controls)
            batch = client.call("look", photos=[1, 3, {"photo": 2, "edits": {"exposure": 0.33},
                                                      "region": dict(x=0, y=0, width=20, height=30)}],
                                edits={"exposure": 0.333}, region=dict(x=0, y=0, width=8, height=9))
            metadata = [json.loads(item["text"]) for item in batch["content"] if item["type"] == "text"]
            test.assertEqual([row["photo"] for row in metadata], [1, 3, 2])
            test.assertEqual((metadata[0]["width"], metadata[0]["used"]), (8, {"exposure": 0.33}))
            test.assertIn("unavailable", metadata[1]["error"])
            test.assertEqual((metadata[2]["width"], metadata[2]["height"], metadata[2]["used"]), (20, 30, {}))
            for item, size in zip((item for item in batch["content"] if item["type"] == "image"), [(8, 9), (20, 30)]):
                with Image.open(io.BytesIO(base64.b64decode(item["data"]))) as image:
                    test.assertEqual(image.size, size)
            test.assertTrue(client.call("look", photo=1, photos=[1])["isError"])
            test.assertTrue(client.call("look", photos=[1] * 17)["isError"])
            result = client.data("export", photos=[1, {"photo": 2, "path": str(source)}, 3,
                                                    {"photo": 2, "edits": {"exposure": -0.25}}],
                                 edits={"exposure": 0.333}, format="jpeg")["photos"]
            test.assertEqual([row["photo"] for row in result], [1, 2, 3, 2])
            test.assertEqual(result[0]["used"], {"exposure": 0.33})
            test.assertIn("arguments", result[1]["error"])
            test.assertIn("unavailable", result[2]["error"])
            test.assertEqual(result[3]["used"], {})
            test.assertEqual(sorted(file.name for file in output.iterdir()), ["Photo-1.jpg", "Photo-2.jpg"])
            if modern:
                large = client.call("look", photos=[2] * 16)
                items = large["content"]
                test.assertLess(len(json.dumps(large, separators=(",", ":")).encode()), 1024 * 1024)
                test.assertGreater(sum(item["type"] == "image" for item in items), 0)
                test.assertTrue(any(item["type"] == "text" and "reply is full" in item["text"] for item in items))


def check_cancel(test, command, root):
    photos, outputs = root / "cancel-photos", root / "cancel-exports"
    photos.mkdir()
    outputs.mkdir()
    Image.new("RGB", (5000, 3500), (50, 100, 190)).save(photos / "large.jpg")
    with Client(command, photos, outputs, modern=True) as client:
        client.connect()
        active = client.send("tools/call", {"name": "export", "_meta": {"progressToken": "started"}, "arguments": {
            "photo": 1, "edits": {"contrast": 20, "finishing.sharpen": 150}, "format": "tiff",
        }})
        notification = client.receive()
        test.assertEqual(notification["method"], "notifications/progress")
        test.assertEqual(notification["params"]["progressToken"], "started")
        # An accepted ping with the export still pending proves the protocol loop
        # is live during image work. The next image request hits the work limit.
        ping = client.send("ping")
        test.assertEqual(client.receive()["id"], ping)
        waiting = client.send("tools/call", {"name": "look", "arguments": {"photo": 1}})
        response = client.receive()
        test.assertEqual(response["id"], waiting)
        test.assertEqual(response["error"]["code"], -32000)
        client.send("notifications/cancelled", {"requestId": active}, notification=True)
        test.assertIn("result", client.result("ping"))
    test.assertEqual(list(outputs.iterdir()), [])
    # End-of-file cancels ongoing work and joins the renderer.
    with Client(command, photos, outputs, modern=True) as client:
        client.connect()
        client.send("tools/call", {"name": "export", "arguments": {"photo": 1, "format": "tiff"}})
    test.assertEqual(list(outputs.iterdir()), [])
