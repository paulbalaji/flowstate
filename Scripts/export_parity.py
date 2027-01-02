"""Compare the app and CLI using native TIFFs. Run after Scripts/package.sh app-checks.

    python3 Scripts/export_parity.py PUBLIC_RAW PUBLIC_JPEG

Use inputs with distinct stems so the workspace exports them separately.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import numpy as np

if __package__:
    from .prophoto import read_tiff
else:
    from prophoto import read_tiff


BUILD = Path(__file__).resolve().parent.parent / ".build"
CLI = Path(os.environ.get("FLOWSTATE_CLI", BUILD / "flowstate.app/Contents/MacOS/flowstate"))


def same_pixels(app, cli):
    a, b = (read_tiff(path, mmap=True) for path in (app, cli))
    if a.shape != b.shape:
        raise RuntimeError(f"Export dimensions differ: {a.shape} versus {b.shape}")
    changed = sum(np.count_nonzero(np.any(a[y:y+128] != b[y:y+128], axis=-1))
                  for y in range(0, a.shape[0], 128))
    count = a.shape[0] * a.shape[1]
    if changed:
        raise AssertionError(f"{changed:,}/{count:,} pixels differ")
    return count


def compare(root, source, *, changed):
    record = root / f"{source.stem}.json"
    if changed:
        recipe = json.loads(record.read_text())
        recipe["edits"]["exposure"] += 0.5
        record = root / f"{source.stem}-changed.json"
        record.write_text(json.dumps(recipe))
    cli = root / f"{source.stem}-{'changed' if changed else 'cli'}.tif"
    subprocess.run([CLI, "render", source, "--record", record, "--output", cli],
                   check=True, timeout=100, stdout=subprocess.DEVNULL)
    return same_pixels(root / "Export" / f"{source.stem}.tif", cli)


def main():
    if len(sys.argv) != 3:
        raise SystemExit("Usage: export_parity.py PUBLIC_RAW PUBLIC_JPEG")
    sources = [(label, Path(path).absolute()) for label, path in zip(("RAW", "JPEG"), sys.argv[1:])]
    with tempfile.TemporaryDirectory(prefix="export-parity-") as work:
        root = Path(work)
        environment = {**os.environ, "FLOWSTATE_HOME": str(root / "Home"), "FLOWSTATE_BACKGROUND": "1"}
        output = subprocess.run([BUILD / "AppChecks", "export-records", root, *(path for _, path in sources)],
                                env=environment, capture_output=True, text=True, timeout=100)
        if output.returncode:
            raise RuntimeError(output.stdout + output.stderr)
        for label, source in sources:
            try:
                compare(root, source, changed=True)
            except AssertionError as mismatch:
                print(f"RED {label}: {mismatch}", flush=True)
            else:
                raise AssertionError(f"{label}: the changed exposure did not fail the pixel check")
        for label, source in sources:
            count = compare(root, source, changed=False)
            print(f"GREEN {label}: all {count:,} pixels match", flush=True)


if __name__ == "__main__":
    main()
