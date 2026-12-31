"""python3 merge.py new.dng original1 original2 [original3 ...]"""

import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile


def exposure(tags):
    # Omit a missing factor from every frame (e.g. a manual lens).
    import numpy as np

    levels = np.ones(len(tags))
    for key, power in (("ExposureTime", 1), ("ISO", 1), ("FNumber", -2)):
        values = np.array([t.get(key, 0) for t in tags], float)
        if np.all(values > 0):
            levels *= values**power
    return np.exp(np.mean(np.log(levels))) / levels


def worker(paths):
    import cv2 as cv
    import numpy as np
    import rawpy
    import stitch

    cv.setNumThreads(2)
    cv.setRNGSeed(1234)
    tags = json.loads(
        subprocess.check_output(
            [
                "exiftool",
                "-j",
                "-n",
                "-Make",
                "-Model",
                "-ISO",
                "-ExposureTime",
                "-FNumber",
                "-ImageWidth",
                "-ImageHeight",
                *paths,
            ],
            timeout=40,
        )
    )
    if [t["SourceFile"] for t in tags] != paths or len(
        {(t["Make"], t["Model"]) for t in tags}
    ) != 1:
        raise ValueError("Use RAWs from the same camera")
    if any(t.get("ImageWidth", 0) * t.get("ImageHeight", 0) > 50_000_000 for t in tags):
        raise ValueError("Need RAWs up to 50 MP")
    seed = exposure(tags)
    profile = {"SONY": 1, "CANON": 2}.get(tags[0]["Make"].upper(), 3)
    proofs, linear, sizes = [], [], []
    with tempfile.TemporaryFile(dir=".") as src:
        src.seek(stitch.prefix)
        for i, path in enumerate(paths):
            with rawpy.imread(path) as raw:
                w, h = raw.sizes.width, raw.sizes.height
                if raw.num_colors != 3 or raw.raw_pattern is None or w * h > 50_000_000:
                    raise ValueError("Need three-colour mosaic RAW up to 50 MP")
                if not i:
                    wb = np.asarray(raw.camera_whitebalance[:3])
                    if not np.all(wb > 0):
                        raise ValueError("Missing camera white balance")
                    neutral = wb.min() / wb
                if shutil.disk_usage(".").free < w * h * 6:
                    raise ValueError("Insufficient scratch space")
                # Use only black subtraction, demosaic, scaling and orientation.
                rgb = raw.postprocess(
                    output_bps=16,
                    output_color=rawpy.ColorSpace.raw,
                    user_wb=[1, 1, 1, 1],
                    gamma=(1, 1),
                    no_auto_bright=True,
                    highlight_mode=rawpy.HighlightMode.Ignore,
                    adjust_maximum_thr=0,
                )
            src.write(rgb)
            sizes.append(rgb.shape[1::-1])
            ratio = min(1, 768 / max(rgb.shape))
            small = (
                cv.resize(
                    rgb, None, fx=ratio, fy=ratio, interpolation=cv.INTER_AREA
                ).astype("f")
                / 65535
            )
            del rgb
            linear.append(small)
            # Expose only the feature detector's view, keeping linear values
            # and a common capture white for the actual merge.
            luma = small.mean(axis=2)
            grey = np.uint8(
                np.clip(
                    np.sqrt(luma / max(0.0001, np.percentile(luma, 98))) * 220, 0, 255
                )
            )
            proofs.append(cv.cvtColor(grey, cv.COLOR_GRAY2BGR))
        found, cameras = stitch.solve(proofs)
        if not cameras or found != len(paths):
            raise ValueError("Cannot align every frame")
        _, w, h = stitch.layout(
            src, linear, *stitch.plan(proofs, cameras), sizes, seed, profile, neutral
        )
        if (
            shutil.disk_usage(".").free
            < ((w + 255) // 256) * ((h + 255) // 256) * (256 * 256 * 6 + 8) + 1024
        ):
            raise ValueError("Insufficient space for the panorama")
        os.dup2(src.fileno(), 0)
        os.execv(stitch.exe, [str(stitch.exe)])


def merge(output, paths):
    if output.suffix.lower() != ".dng" or not 2 <= len(paths) <= 32:
        raise ValueError(__doc__)
    if output.exists():
        raise FileExistsError(output)
    paths = [str(Path(path).resolve(strict=True)) for path in paths]
    if len(set(paths)) != len(paths):
        raise ValueError("Repeated input")

    # A supervisor can cancel even while the worker is inside a decoder.
    # Only the supervisor owns the temporary name. Hard-link publication
    # fails if a different file acquired the requested name during the job.
    def stop(*_):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, stop)
    with tempfile.NamedTemporaryFile(dir=output.parent, prefix=".pano-") as dst:
        proc = subprocess.Popen(
            [sys.executable, str(Path(__file__).resolve()), "--worker", *paths],
            cwd=output.parent,
            stdout=dst,
            start_new_session=True,
        )
        try:
            if proc.wait() != 0:
                raise ValueError("Merge failed")
            os.fsync(dst.fileno())
            os.link(dst.name, output)
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()


if __name__ == "__main__":
    try:
        if len(sys.argv) < 4:
            raise ValueError(__doc__)
        if sys.argv[1] == "--worker":
            worker(sys.argv[2:])
        else:
            merge(Path(sys.argv[1]), sys.argv[2:])
    except KeyboardInterrupt:
        sys.exit("Cancelled")
    except Exception as error:
        sys.exit(str(error))
