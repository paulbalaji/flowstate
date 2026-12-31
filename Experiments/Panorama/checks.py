"""Small, deterministic pixel regressions. Run with python3 checks.py."""

import cv2 as cv
import numpy as np
from overlap import gains, owners, radius2


def exposure():
    h, w = 320, 480
    k = np.float32([[400, 0, 240], [0, 400, 160], [0, 0, 1]])
    poses = [
        (k, cv.Rodrigues(np.array([0.0, t, 0.0]))[0].astype("f"))
        for t in [-0.22, 0, 0.22]
    ]
    y, x = np.indices((h, w))
    radial = np.exp(-0.48 * radius2(x, y, w, h))
    views = [
        np.repeat(np.float32((0.14 * 2**e) * radial)[:, :, None], 3, axis=2)
        for e in (-1, 0, 1)
    ]
    g, b = gains(views, poses, np.array([2.0, 1.0, 0.5]))
    print("linear gains", g, "corner correction", b)
    assert abs(b - 0.48) < 0.02 and np.max(abs(np.log2(g / [2.0, 1.0, 0.5]))) < 0.02


def movement():
    # Two positions of a narrow object straddling the bisector.
    w, h = 320, 240
    k = np.float32([[300, 0, 160], [0, 300, 120], [0, 0, 1]])
    poses = [
        (k, cv.Rodrigues(np.array([0.0, t, 0.0]))[0].astype("f")) for t in [-0.25, 0.25]
    ]
    for name in ["walker", "car", "waves", "branches"]:
        images = []
        for i, (intrinsic, rotation) in enumerate(poses):
            im = np.full((h, w, 3), 0.15, "f")
            x = 160 + int(300 * np.tan((1 - 2 * i) * 0.217))
            ink = (0.9, 0.45, 0.15)
            if name == "walker":
                cv.circle(im, (x, 87), 8, ink, -1)
                for end in [x - 8, x + 8]:
                    cv.line(im, (x, 97), (end, 155), ink, 7)
            if name == "car":
                cv.rectangle(im, (x - 30, 110), (x + 30, 137), ink, -1)
            if name == "waves":
                for j in range(90, 145, 10):
                    cv.line(im, (x - 53, j + i * 3), (x + 53, j - 5 + i * 3), ink, 3)
            if name == "branches":
                for end in [x - 21, x, x + 21]:
                    cv.line(im, (x, 158), (end, 78), ink, 3)
            images.append(im)
        labels = owners(images, 300.0, poses, (-240, 351, 480, 240))
        support = np.zeros_like(labels)
        warp = cv.PyRotationWarper("spherical", 300.0)
        for im, (k, r) in zip(images, poses):
            (u, v), mask = warp.warp(
                np.uint8(im[:, :, 0] > 0.5), k, r, cv.INTER_NEAREST, cv.BORDER_CONSTANT
            )
            y, x = v - 351, u + 240
            support[y : y + mask.shape[0], x : x + mask.shape[1]] |= mask
        region = labels[support > 0]
        print(name, np.unique(region))
        assert np.unique(region).size == 1 and region[0] < 2


if __name__ == "__main__":
    cv.setNumThreads(2)
    exposure()
    movement()
