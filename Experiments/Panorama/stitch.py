"""Stitch upright, rendered previews. Usage: python stitch.py output.png a.jpg b.jpg ..."""

from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import cv2 as cv
import numpy as np

from overlap import correct, gains, owners, upright

D = cv.detail


def solve(imgs):
    finder = cv.SIFT_create(1400, contrastThreshold=0.012)
    feats = [D.computeImageFeatures2(finder, img) for img in imgs]
    # A high inlier count can mean real overlap. Keep pairs above the
    # default confidence cap of 3, including tightly spaced portrait frames.
    matcher = D.BestOf2NearestMatcher_create(False, 0.35, 6, 6, 4.0)
    matches = matcher.apply2(feats)
    n = len(D.leaveBiggestComponent(feats, matches, 0.7))
    if n != len(imgs):
        return n, None
    ok, cams = D.HomographyBasedEstimator().apply(feats, matches, None)
    if not ok:
        return n, None
    for c in cams:
        c.R = c.R.astype("f")
    adj = D.BundleAdjusterRay()
    adj.setConfThresh(0.7)
    adj.setTermCriteria((cv.TERM_CRITERIA_COUNT | cv.TERM_CRITERIA_EPS, 40, 1e-5))
    ok, cams = adj.apply(feats, matches, cams)
    if not ok:
        return n, None
    upright(imgs, cams)
    return n, cams


def plan(imgs, cams):
    scale = float(np.median([c.focal for c in cams]))
    if not 25 < scale < 8000:
        raise ValueError("focal")
    warp = cv.PyRotationWarper("spherical", scale)
    poses = [(c.K().astype("f"), c.R) for c in cams]
    rois = [warp.warpRoi(im.shape[1::-1], k, r) for im, (k, r) in zip(imgs, poses)]
    left = min(x for x, y, w, h in rois)
    top = min(y for x, y, w, h in rois)
    width = max(x + w - left for x, y, w, h in rois)
    height = max(y + h - top for x, y, w, h in rois)
    if (
        min(width, height) < 20
        or width * height > 14000000
        or sum(w * h for _, _, w, h in rois) > 24000000
    ):
        raise ValueError("bounds")
    return scale, poses, (left, top, width, height)


exe = Path(__file__).resolve().parents[2] / ".build" / "pano"
# Maximum ownership plane and camera table. Reserve a sparse prefix so
# the Zig reader gets the plan and the sources in one sequential read.
prefix = 15_000_000


def rectangle(labels):
    """Largest entirely covered rectangle, using a histogram per row."""
    heights = np.zeros(labels.shape[1] + 1, np.int32)
    area = 0
    for y, row in enumerate(labels):
        heights[:-1] = np.where(row == 255, 0, heights[:-1] + 1)
        stack = []
        for x, h in enumerate(heights.tolist()):
            first = x
            while stack and stack[-1][1] > h:
                first, old = stack.pop()
                if old * (x - first) > area:
                    area = old * (x - first)
                    box = (first, y + 1 - old, x, y + 1)
            if h and (not stack or stack[-1][1] < h):
                stack.append((first, h))
    if not area:
        raise ValueError("No covered rectangle")
    return box


def layout(
    stream, linear, scale, poses, roi, sizes, seed, profile=0, neutral=(1, 1, 1)
):
    gain, shade = gains(linear, poses, seed)
    images = [correct(im, g, shade) for im, g in zip(linear, gain)]
    labels = owners(images, scale, poses, roi)
    left, top, _, _ = roi
    factor = 1
    ev = 0
    if profile:
        x, y, right, bottom = rectangle(labels)
        labels = labels[y:bottom, x:right].copy()
        left += x
        top += y
        factor = float(np.median([w / a.shape[1] for (w, h), a in zip(sizes, linear)]))
        # Keep corrected highlights up to the brightest possible camera code.
        ev = max(0, float(np.log2(gain.max()) + shade / np.log(2)))
    rows, cols = labels.shape
    width, height = round(cols * factor), round(rows * factor)
    if max(width, height) > 65535 or width * height > 320_000_000:
        raise ValueError("Canvas too large")
    header = struct.pack(
        "<5I2i3fI3f",
        len(images),
        width,
        height,
        cols,
        rows,
        left,
        top,
        scale,
        shade,
        ev,
        profile,
        *neutral,
    )
    for i, ((k, r), (w, h), im) in enumerate(zip(poses, sizes, linear)):
        sy, sx = h / im.shape[0], w / im.shape[1]
        resize = np.array([[sx, 0, (sx - 1) / 2], [0, sy, (sy - 1) / 2], [0, 0, 1]])
        header += struct.pack("<3If9f", w, h, i, gain[i], *(resize @ k @ r.T).ravel())
    start = prefix - labels.size - len(header)
    stream.seek(start)
    stream.write(header)
    stream.write(labels)
    stream.seek(start)
    if profile:
        print(
            "pixels",
            width,
            height,
            "seed",
            seed.round(4),
            "gain",
            gain.round(4),
            "shading",
            round(shade, 4),
            "headroom",
            round(ev, 4),
            file=sys.stderr,
            flush=True,
        )
    return labels, width, height


def preview(imgs, scale, poses, roi):
    linear = [(im.astype("f") / 255) ** 2.2 for im in imgs]
    with tempfile.TemporaryFile() as src, tempfile.TemporaryFile() as dst:
        src.seek(prefix)
        for im in linear:
            src.write(np.uint16(np.round(im * 65535)))
        labels, w, h = layout(
            src,
            linear,
            scale,
            poses,
            roi,
            [a.shape[1::-1] for a in imgs],
            np.ones(len(imgs)),
        )
        subprocess.run([exe], stdin=src, stdout=dst, check=True, timeout=30)
        dst.seek(0)
        tiles = np.fromfile(dst, np.uint16).reshape(
            (h + 255) // 256, (w + 255) // 256, 256, 256, 3
        )
        pixels = tiles.transpose(0, 2, 1, 3, 4).reshape(-1, tiles.shape[1] * 256, 3)[
            :h, :w
        ]
        display = np.uint8(np.round(255 * (pixels.astype("f") / 65535) ** (1 / 2.2)))
        return np.dstack([display, np.uint8(labels != 255) * 255])


def main(paths):
    if not 3 <= len(paths) <= 33:
        raise ValueError(__doc__)
    imgs = []
    for path in paths[1:]:
        im = cv.imread(path)
        if im is None or min(im.shape[:2]) < 2 or max(im.shape[:2]) > 1024:
            raise ValueError(f"Need an upright preview up to 1024 px for {path}")
        imgs.append(im)
    cv.setNumThreads(2)
    cv.setRNGSeed(1234)
    found, cameras = solve(imgs)
    if not cameras or found != len(imgs):
        raise ValueError(f"Could not align all {len(imgs)} photos. Check the overlap.")
    output = preview(imgs, *plan(imgs, cameras))
    with open(paths[0], "xb") as f:
        f.write(cv.imencode(".png", output)[1].tobytes())


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, cv.error, subprocess.SubprocessError) as error:
        sys.exit(str(error))
