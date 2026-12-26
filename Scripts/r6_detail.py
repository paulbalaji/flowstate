"""Bind the native controlled R6 renderer to the validated lossless DNG probe."""
from contextlib import ExitStack
import ctypes as ct

import numpy as np

if __package__:
    from . import warp_probe
    from .raw_engine import Prepared, RawSettings, check, render as raw_render
else:
    import warp_probe
    from raw_engine import Prepared, RawSettings, check, render as raw_render


def geometry(source, *, required=True):
    info, planes = warp_probe._geometry(source)
    if (info["orientation"] != 1 or (info["width"], info["height"]) != (6960, 4640)
            or (info["cropX"], info["cropY"]) != (10, 10)
            or (info["cx"], info["cy"]) != (3480, 2320)
            or info["active"] != [162, 98, 6982, 4662] or info["rawSize"] != (7144, 4760)
            or not np.array_equal(planes[1], [1, 0, 0, 0])):
        if not required:
            return None
        raise ValueError("R6 detail requires the original RGGB grid and an unshifted green plane")
    return info, planes


def render(library, source, data, profile, perturbed, mono, info):
    with ExitStack() as stack:
        frame = Prepared(stack, source, library)
        if frame.shape != (4640, 6960):
            raise ValueError("Invalid R6 geometry")
        probe = library.sg_raw_r6_info
        probe.argtypes = [ct.c_void_p, ct.c_char_p, ct.c_size_t, ct.c_bool, ct.c_void_p]
        check(probe(frame.full, data, len(data), perturbed, info.ctypes.data), "R6 calibration")
        settings = RawSettings(exposure_ev=int(perturbed), monochrome=mono)
        return raw_render(library, (frame.full, frame.shape), data, profile, settings)
