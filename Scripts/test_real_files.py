import unittest

from real_files import compare, numbers

LOG = """PASS NIKON ZR profiles differ
As Shot NIKON ZR: 5009.0 K, tint 21.0
Export against preview NIKON ZR Colour at 0.3 EV, As Shot, every control: mean 2.97, shift -1.25 of 255
Auto NIKON ZR: exposure(-0.1018) in 0.0107 seconds
"""


class RealFiles(unittest.TestCase):
    def test_a_release_is_compared_by_what_it_measured(self):
        before = numbers(LOG)
        self.assertEqual(sorted(before.values()), [[-0.102], [2.97, -1.25], [5009, 21]])
        self.assertEqual(compare(before, numbers(LOG.replace("0.0107", "0.9"))), ([], []))
        self.assertEqual(compare(before, numbers(LOG.replace("2.97", "2.5"))), ([], []))
        for old, new, counts in (("2.97", "3.1", (1, 0)), ("-1.25", "1.4", (1, 0)), ("5009.0", "5200.0", (0, 1)),
                                 ("As Shot NIKON", "FAIL", (0, 1))):
            worse, other = compare(before, numbers(LOG.replace(old, new)))
            self.assertEqual((len(worse), len(other)), counts, new)


if __name__ == "__main__":
    unittest.main()
