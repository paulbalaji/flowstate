"""Recreate the X-Trans taps with NumPy. Only generated lines and edges enter the fit."""
import numpy as np

y, x = (np.indices((5, 5)).reshape(2, -1) - 2).astype(np.float32)
# Centre red, other colour below. Rotations and exchanging red and blue
# cover the whole tile. Use one column per colour for the DC constraints.
sites = np.array([1, 1, 0, 1, 1, 0, 2, 1, 2, 0, 1, 1, 0, 1, 1, 1, 1, 2, 1, 1, 2, 0, 1, 0, 2])
n = 13000


def coverage(t):
    return 0.5 + 0.5 * np.tanh(t * (0.79788456 + 0.0356774 * t * t))


def taps(angle):
    rng = np.random.default_rng(829)

    def uniform(a, b):
        return rng.uniform(a, b, (n, 1)).astype(np.float32)

    def normal():
        return rng.standard_normal((n, 1), dtype=np.float32)

    theta = angle + 0.095 * normal()
    distance = np.cos(theta) * x + np.sin(theta) * y + uniform(-2.1, 2.1)
    width = np.where(uniform(0, 1) < 0.6, uniform(0.55, 3.3), 16)
    distance += np.where(width > 5, 8, 0)
    sigma = uniform(0.37, 0.92)
    blur = uniform(0, 1) < 0.55
    low, high = uniform(0.005, 0.8), uniform(0.005, 0.8)
    mosaic = np.empty((n, 25))
    for c in range(3):
        d, s, dark, light = distance, sigma, low, high
        if c != 1:
            d = d + 0.29 * blur * normal()
            s = s + blur * uniform(0.06, 0.64)
            shift = normal() * 0.14
            dark = low * (1 + shift + normal() * 0.18)
            light = high * (1 + shift + normal() * 0.18)
        mask = coverage((d + width * 0.5) / s) - coverage((d - width * 0.5) / s)
        signal = dark + (light - dark) * mask
        if c == 1:
            target = signal[:, 12]
        mosaic[:, sites == c] = np.clip(signal[:, sites == c], 0, 1).astype(np.float32)

    colours = np.eye(3)[sites]
    gram = np.einsum("ij,ik->jk", mosaic, mosaic) + n * 0.008**2 * np.eye(25)
    matrix = np.block([[gram, colours], [colours.T, np.zeros((3, 3))]])
    rhs = np.r_[np.einsum("ij,i->j", mosaic, target), 0, 1, 0]
    f = np.linalg.solve(matrix, rhs)[:25]
    if angle == 0 or angle == np.pi / 2:
        f = (f + f.reshape(5, 5)[:, ::-1].flatten()) / 2
    fixed = np.rint(f * 8192).astype(int)
    for c in range(3):
        ix = np.where(sites == c)[0]
        nearest = ix[np.argmin((x * x + y * y)[ix])]
        fixed[nearest] += 8192 * (c == 1) - fixed[ix].sum()
    return fixed


if __name__ == "__main__":
    for i in range(7):
        print(".{ " + ", ".join(map(str, taps(i * np.pi / 12))) + " },")
