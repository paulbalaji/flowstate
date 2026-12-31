"""Camera-space exposure fit and a single owner for each projected ray."""

import cv2 as cv
import numpy as np


def upright(imgs, cams):
    # A vertical sweep has little spread along the horizon. In that case
    # waveCorrect can roll the whole picture by ninety degrees.
    rotations = np.array([c.R for c in cams])
    down = rotations[:, :, 1].mean(axis=0)
    down /= np.linalg.norm(down)
    front = rotations[:, :, 2].mean(axis=0)
    right = np.cross(down, front)
    right /= np.linalg.norm(right)
    basis = np.stack([right, down, np.cross(right, down)])
    rays = basis @ rotations[:, :, 2].T
    if np.ptp(rays[0]) > np.ptp(rays[1]):
        corrected = cv.detail.waveCorrect(
            list(rotations.copy()), cv.detail.WAVE_CORRECT_HORIZ
        )
        if np.mean([r[1, 1] for r in corrected]) > 0.7:
            rotations = np.array(corrected)
            basis = np.eye(3)

    # Long verticals constrain the world down vector. Each line defines
    # a plane through the camera. Fit their intersection, rejecting outliers.
    planes = []
    detector = cv.createLineSegmentDetector()
    for img, c, r in zip(imgs, cams, rotations):
        lines = detector.detect(cv.cvtColor(img, cv.COLOR_BGR2GRAY))[0]
        if lines is None:
            continue
        ends = lines.reshape(-1, 2, 2)
        length = np.linalg.norm(ends[:, 0] - ends[:, 1], axis=1)
        ends = ends[length > 0.09 * max(img.shape)]
        q = (
            np.pad(ends, ((0, 0), (0, 0), (0, 1)), constant_values=1)
            @ np.linalg.inv(c.K()).T
            @ r.T
            @ basis.T
        )
        normal = np.cross(q[:, 0], q[:, 1])
        normal /= np.linalg.norm(normal, axis=1)[:, None]
        planes.extend(normal[abs(normal[:, 1]) < 0.15])
    if len(planes) >= 8:
        normals = np.array(planes)
        tilt = np.zeros(2)
        a, b = normals[:, [0, 2]], -normals[:, 1]
        for _ in range(6):
            weights = 1 / (1 + ((a @ tilt - b) / 0.025) ** 2)
            tilt = np.linalg.solve(
                a.T @ (weights[:, None] * a) + 0.2 * np.eye(2), a.T @ (weights * b)
            )
        if np.count_nonzero(abs(a @ tilt - b) < 0.015) > len(b) * 0.55:
            basis = cv.Rodrigues(np.array([-tilt[1], 0, tilt[0]]))[0] @ basis
    for c, r in zip(cams, rotations):
        c.R = np.float32(basis @ r)


def radius2(x, y, w, h):
    return ((x - (w - 1) / 2) ** 2 + (y - (h - 1) / 2) ** 2) * (4 / (w * w + h * h))


def gains(imgs, poses, seed):
    # Solve log gain residuals and a shared radial falloff together. Fixed
    # metadata alone cannot explain different light or aperture rounding.
    samples = []
    for i, (im, (k, r)) in enumerate(zip(imgs, poses)):
        h, w = im.shape[:2]
        y, x = np.mgrid[4:h:10, 4:w:10].reshape(2, -1)
        world = np.einsum(
            "ij,jk->ik", r @ np.linalg.inv(k), np.stack([x, y, np.ones(x.size)])
        )
        for j in range(i):
            k2, r2 = poses[j]
            q = np.einsum("ij,jk->ik", k2 @ r2.T, world)
            u, v = q[:2] / np.maximum(q[2], 1e-7)
            oh, ow = imgs[j].shape[:2]
            ok = (q[2] > 0) & (u >= 0) & (v >= 0) & (u < ow - 1) & (v < oh - 1)
            if ok.sum() < 32:
                continue
            a = im[y[ok], x[ok]]
            b = cv.remap(
                imgs[j],
                np.float32(u[ok, None]),
                np.float32(v[ok, None]),
                cv.INTER_LINEAR,
            )[:, 0]
            good = (np.maximum(a, b).max(axis=1) < 0.96) & (
                np.minimum(a, b).mean(axis=1) > 0.004
            )
            if good.sum() < 24:
                continue
            difference = radius2(x[ok], y[ok], w, h) - radius2(u[ok], v[ok], ow, oh)
            target = np.log(
                (b[good].mean(axis=1) * seed[j]) / (a[good].mean(axis=1) * seed[i])
            )
            samples.append((i, j, difference[good], target))
    n = len(imgs)
    fit = np.zeros(n + 1)
    for _ in range(7):
        lhs = np.eye(n + 1) * 2
        rhs = np.zeros(n + 1)
        for i, j, d, t in samples:
            err = fit[i] - fit[j] + fit[-1] * d - t
            weights = 1 / np.maximum(0.04, abs(err)) * 0.04
            edge = np.zeros(n + 1)
            edge[i], edge[j] = 1, -1
            lhs += np.outer(edge, edge) * weights.sum()
            cross = edge * np.sum(weights * d)
            lhs[-1] += cross
            lhs[:, -1] += cross
            lhs[-1, -1] += np.sum(weights * d * d)
            rhs += edge * np.sum(weights * t)
            rhs[-1] += np.sum(weights * d * t)
        fit = np.linalg.solve(lhs, rhs)
    gains = seed * np.exp(fit[:-1])
    if min(gains) < 1 / 32 or max(gains) > 32:
        raise ValueError("Exposure range too wide")
    return gains, float(np.clip(fit[-1], 0, 1.2))


def correct(im, gain, shade):
    h, w = im.shape[:2]
    y, x = np.ogrid[:h, :w]
    return im * np.float32(gain * np.exp(shade * radius2(x, y, w, h)))[:, :, None]


def owners(images, scale, poses, roi):
    left, top, width, height = roi
    warp = cv.PyRotationWarper("spherical", scale)
    layers, masks, corners = [], [], []
    for im, (k, r) in zip(images, poses):
        (x, y), rgb = warp.warp(im, k, r, cv.INTER_LINEAR, cv.BORDER_REFLECT)
        _, mask = warp.warp(
            np.full(im.shape[:2], 255, np.uint8),
            k,
            r,
            cv.INTER_NEAREST,
            cv.BORDER_CONSTANT,
        )
        layers.append(np.float32(255) * np.sqrt(np.clip(rgb, 0, 1)))
        masks.append(cv.erode(mask, None, borderValue=0))
        corners.append((x - left, y - top))
    # Align all cuts to one coarse lattice. Fill narrow uncovered strips
    # from the original masks, retaining the exact valid border.
    small, valid, starts = [], [], []
    labels = np.full((height, width), 255, np.uint8)
    for i, (x, y) in enumerate(corners):
        h, w = masks[i].shape
        labels[y : y + h, x : x + w][masks[i] != 0] = i
        starts.append(((x + 3) // 4, (y + 3) // 4))
        step = np.s_[-y % 4 :: 4, -x % 4 :: 4]
        small.append(np.ascontiguousarray(layers[i][step]))
        valid.append(masks[i][step].copy())
    cuts = cv.detail.GraphCutSeamFinder("COST_COLOR_GRAD").find(small, starts, valid)
    for i, ((x, y), cut) in enumerate(zip(corners, cuts)):
        h, w = masks[i].shape
        ix = np.clip(
            (np.arange(w) + x + 2) // 4 - starts[i][0], 0, small[i].shape[1] - 1
        )
        iy = np.clip(
            (np.arange(h) + y + 2) // 4 - starts[i][1], 0, small[i].shape[0] - 1
        )
        selected = cut.get()[np.ix_(iy, ix)] & masks[i]
        labels[y : y + h, x : x + w][selected != 0] = i

    # Keep nearby displacements together, including the gap between the
    # two positions of a walker. Never claim pixels outside a frame.
    for i, (x, y) in enumerate(corners):
        for j in range(i):
            u, v = corners[j]
            l, t = max(x, u), max(y, v)
            w = min(x + masks[i].shape[1], u + masks[j].shape[1]) - l
            h = min(y + masks[i].shape[0], v + masks[j].shape[0]) - t
            if min(w, h) < 8:
                continue
            a = np.s_[t - y : t - y + h, l - x : l - x + w]
            b = np.s_[t - v : t - v + h, l - u : l - u + w]
            overlap = masks[i][a] & masks[j][b]
            patch = labels[t : t + h, l : l + w]
            motion = (
                cv.absdiff(
                    cv.GaussianBlur(layers[i][a], (5, 5), 1),
                    cv.GaussianBlur(layers[j][b], (5, 5), 1),
                ).max(axis=2)
                > 26
            )
            region = (
                cv.dilate(
                    np.uint8(motion) * overlap,
                    None,
                    iterations=max(3, int(scale * 0.025)),
                )
                & overlap
            )
            # A translated flat surface can leave two separate strips of
            # disagreement. Close across the unchanged interior too.
            span = min(101, 2 * int(scale * 0.09) + 1)
            region |= (
                cv.morphologyEx(
                    region,
                    cv.MORPH_CLOSE,
                    np.ones((span, span), np.uint8),
                    borderValue=0,
                )
                & overlap
            )
            count, idx, stats, _ = cv.connectedComponentsWithStats(region)
            # A mismatch covering much of the overlap is often parallax.
            # Keep the cut there. Voting would move it to the photo edge.
            limit = np.count_nonzero(overlap) / 2
            for k in range(1, count):
                px, py, pw, ph, area = stats[k]
                if not 12 <= area <= limit:
                    continue
                box = np.s_[py : py + ph, px : px + pw]
                ids = patch[box]
                change = (idx[box] == k) & ((ids == i) | (ids == j))
                votes = (ids[change] == i).sum()
                if 0 < votes < change.sum():
                    ids[change] = i if votes * 2 > change.sum() else j
    return labels
