"""Stitch upright, rendered previews. Usage: python stitch.py output.png a.jpg b.jpg ..."""

from pathlib import Path
import struct
import subprocess
import sys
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


def preview(imgs, scale, poses, roi):
    left, top, width, height = roi
    header = struct.pack("<IIIiif", len(imgs), width, height, left, top, scale)
    linear = [(im.astype("f") / 255) ** 2.2 for im in imgs]
    gain, shade = gains(linear, poses, np.ones(len(imgs)))
    images = [correct(im, g, shade) for im, g in zip(linear, gain)]
    labels = owners(images, scale, poses, roi)
    pixels = []
    for im, (k, r) in zip(images, poses):
        header += struct.pack("<IIIf9f", *im.shape[1::-1], 0, 1, *(k @ r.T).ravel())
        display = np.uint8(np.round(255 * np.minimum(im, 1) ** (1 / 2.2)))
        pixels.append(cv.cvtColor(display, cv.COLOR_BGR2BGRA).tobytes())
    pixels.append(labels.tobytes())
    exe = Path(__file__).resolve().parents[2] / ".build" / "pano"
    data = subprocess.check_output([exe], input=header + b"".join(pixels), timeout=15)
    return np.frombuffer(data, np.uint8).reshape(height, width, 4)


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
