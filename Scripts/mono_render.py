"""Render a full-size monochrome TIFF using the same profile as export."""
import argparse
from pathlib import Path
import subprocess

import tifffile

if __package__:
    from . import profile_render
else:
    import profile_render


def _mode(raw):
    if raw.suffix.lower() == ".cr3":
        # RenderPairs validates the body, lens and lossless sensor layout.
        with raw.open("rb") as source:
            if source.read(12)[4:] != b"ftypcrx ":
                raise ValueError("Expected an EOS R6 Mark III CR3")
        return "--r6-sdr"
    with tifffile.TiffFile(raw) as image:
        root = image.pages[0] if image.pages else None
        model = root.tags.valueof(272) if root is not None else None
        if model == profile_render.canon.MODEL and raw.suffix.lower() == ".dng" and 50706 in root.tags:
            return "--r6-sdr"
    mode = {
        "Canon EOS 5D Mark IV": "--5d4-sdr",
        "NIKON ZR": "--zr-sdr",
        "ILCE-7M4": "--a7iv-sdr",
        "LEICA Q3": "--q3-sdr",
        "RICOH GR III": "--gr3-sdr",
        "iPhone 18 Pro": "--iphone-sdr",
    }.get(model)
    if mode is None:
        raise ValueError("Expected a Q3, GR III, R6 Mark III or iPhone 18 Pro DNG, "
                         "EOS R6 Mark III CR3, EOS 5D Mark IV CR2, Sony α7 IV ARW or Nikon ZR NEF")
    return mode


def render(raw, dcp, profile, output, *, renderer, perturbed=False):
    if output.exists() or output.is_symlink():
        raise FileExistsError(output)
    if output.suffix.lower() not in (".tif", ".tiff"):
        raise ValueError("Expected a TIFF destination")
    if not raw.is_file():
        raise ValueError("Expected a regular DNG, CR2, CR3, ARW or NEF file")
    mode = _mode(raw)
    profile_render._look(profile, monochrome=True)
    flags = ["--perturbed"] if perturbed else []
    subprocess.run([renderer.resolve(), mode, raw, dcp, output, profile, *flags], check=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("raw", type=Path)
    parser.add_argument("dcp", type=Path)
    parser.add_argument("profile", type=Path, help="Local Adobe Monochrome XMP")
    parser.add_argument("output", type=Path, help="New ProPhoto RGB16 TIFF")
    parser.add_argument("--renderer", type=Path, required=True, help="Built RenderPairs executable")
    parser.add_argument("--perturbed", action="store_true", help="Render at +1 EV")
    try:
        render(**vars(parser.parse_args(argv)))
    except FileExistsError:
        parser.error("Destination already exists")
    except (OSError, subprocess.CalledProcessError):
        parser.error("Cannot read inputs, run the renderer or write the TIFF")
    except (KeyError, TypeError, ValueError):
        parser.error("Invalid RAW file, profile, or render")


if __name__ == "__main__":
    main()
