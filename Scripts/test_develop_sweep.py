"""Check the sweep against corrupt pixels and an independent area integral."""
import unittest

import numpy as np

if __package__:
    from . import develop_sweep as sweep
else:
    import develop_sweep as sweep


class DevelopSweepTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.stages = sweep.Stages()

    def test_fractional_reduction_keeps_last_row_and_column(self):
        stages = self.stages
        data = np.zeros((3, 5, 3), np.float32)
        data[-1, -1] = (1.5, -.1, .3)
        data[1, 2] = (.4, .5, .6)
        expected = np.tile(data[1, 2] / 15, (2, 2, 1))
        expected[-1, -1] += data[-1, -1] * (4 / 15)
        np.testing.assert_allclose(stages.reduce(data, (2, 2)), expected, atol=1e-7)

    def test_corrupted_exports(self):
        ramp = sweep.picture("ramp", 512)
        for fault in ("cast", "reversal", "banding", "seam", "invalid", "preview"):
            with self.subTest(fault=fault):
                pixels = ramp.copy()
                if fault == "cast":
                    pixels[..., 2] += .05
                elif fault == "reversal":
                    pixels[:, 250:300] = pixels[:, 250:300][:, ::-1]
                elif fault == "banding":
                    pixels[:] = np.floor(pixels * 16) / 16
                elif fault == "seam":
                    pixels[4:] += .12
                elif fault == "invalid":
                    pixels[0, 0] = np.nan
                else:
                    pixels *= .5
                record = {"faults": []}
                sweep.inspect_pair(self.stages, ramp, pixels, {}, "ramp", record, None, None)
                self.assertIn(fault, record["faults"])
