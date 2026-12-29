"""Bindings for native RAW preparation, reduction and rendering."""
import ctypes as ct
from pathlib import Path

import numpy as np

Size, Ptr, Bytes = ct.c_size_t, ct.c_void_p, ct.c_char_p


def scaled(shape, edge):
    return tuple(max(1, int(n * edge / max(shape) + .5)) for n in shape)


class RawSettings(ct.Structure):
    _fields_ = [("exposure_ev", ct.c_double), ("temperature", ct.c_double), ("tint", ct.c_double),
                ("monochrome", ct.c_bool), ("custom_white", ct.c_bool), ("earlier_colour", ct.c_bool), ("develop", Ptr), ("cancelled", Ptr)]


def check(code, operation):
    if code:
        raise ValueError(f"{operation} returned {code}")


class Prepared:
    """Use prepare once. Keep the source and reduced frame alive for all edits."""
    def __init__(self, stack, path, lib):
        self.lib = lib
        lib.sg_raw_prepare.argtypes = [Bytes, Size, Ptr, Ptr, Ptr, Ptr]
        lib.sg_raw_reference_reduce.argtypes = [Ptr, Size, Size, Ptr]
        lib.sg_raw_as_shot.argtypes = [Ptr, Bytes, Size, Ptr]
        buf = Path(path).read_bytes()
        self.full = Ptr()
        w, h = Size(), Size()
        check(lib.sg_raw_prepare(buf, len(buf), None, ct.byref(self.full), ct.byref(w), ct.byref(h)), "prepare")
        stack.callback(release, lib, self.full)
        self.shape = h.value, w.value

    def reduce(self, stack, edge):
        if edge >= max(self.shape):
            return self.full, self.shape
        small = Ptr()
        h, w = scaled(self.shape, edge)
        check(self.lib.sg_raw_reference_reduce(self.full, w, h, ct.byref(small)), "reduce")
        stack.callback(release, self.lib, small)
        return small, (h, w)


def release(lib, frame):
    lib.sg_raw_release.argtypes = [Ptr]
    lib.sg_raw_release.restype = None
    lib.sg_raw_release(frame)


def render(lib, source, dcp, profile, options, dimensions=None):
    lib.sg_raw_render.argtypes = [Ptr, Bytes, Size, Ptr, Size, Size, Size, Size,
                                   Bytes, Size, Bytes, Size, Ptr]
    frame, shape = source
    h, w = shape
    output = np.empty((*(dimensions or shape), 4), np.uint16)
    check(lib.sg_raw_render(frame, dcp, len(dcp), output.ctypes.data, w, h,
                            output.nbytes, output.strides[0], *profile, ct.byref(options)), "render")
    if output[..., 3].min() != 65535:
        raise ValueError("Nonopaque RAW output")
    return output[:, :, :3]
