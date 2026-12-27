import unittest

import numpy as np

if __package__:
    from .camera_matrices import WAVELENGTHS, colour_matrix
else:
    from camera_matrices import WAVELENGTHS, colour_matrix


class CameraMatrices(unittest.TestCase):
    def test_recovers_known_camera_under_both_lights(self):
        # An exact linear observer with a common green and Y.
        rng = np.random.default_rng(104)
        xyz = rng.random((len(WAVELENGTHS), 3))
        matrix = np.array([[0.6, 0.1, 0], [0, 1, 0], [0, 0.2, 0.7]])
        camera = np.einsum("ij,wj->wi", matrix, xyz)
        samples = rng.random((len(WAVELENGTHS), 24))
        for kelvin in (2856, 6504):
            actual = colour_matrix(camera, xyz, samples, kelvin)
            np.testing.assert_allclose(actual, matrix, atol=1e-12)

    def test_refuses_degenerate_samples(self):
        xyz = np.random.default_rng(3).random((len(WAVELENGTHS), 3))
        samples = np.zeros((len(WAVELENGTHS), 4))
        with self.assertRaises(ValueError):
            colour_matrix(xyz, xyz, samples, 6504)
