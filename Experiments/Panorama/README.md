# Panorama experiment

Run from the checkout root on Apple silicon with the macOS SDK, the project's Zig 0.17.1 and ExifTool on PATH. The Python probe uses NumPy, opencv-python-headless 5.1.0.95 and rawpy 0.27.1. The checks also use tifffile. Use a new destination on a local volume that supports hard links.

```sh
bash Experiments/Panorama/build.sh
python3 Experiments/Panorama/checks.py
python3 Experiments/Panorama/merge.py result.dng originals/*.ARW
python3 Experiments/Panorama/stitch.py proof.png proofs/*.jpg
```

Supply 2 to 32 overlapping photographs taken from one position, in a row or a grid. The DNG command takes three-colour mosaic RAWs from the same camera, up to 50 MP each. It writes one rectangular crop at the source sampling scale, up to 320 MP. Allow six bytes per input pixel for scratch space plus six per output pixel and tile padding. Interrupt to cancel. The PNG command takes upright rendered proofs up to 1024 pixels on the long side and retains the uncropped outline. Rendered highlights cannot give the same exposure estimates as RAWs.

SIFT correspondences and bundle adjustment set a spherical projection. Long verticals help level it. Shutter, ISO and aperture seed a shared fit of exposure and radial shading in linear light. A graph cut routes seams, then nearby differences vote for one source. Each 256 × 256 tile uses the same camera fit and ownership map. Zig streams one frame at a time through Metal and writes the tiles into a temporary sibling. Only a completed result acquires the destination name.

The RAW command keeps demosaiced camera channels and the first capture's white balance. It reserves highlight headroom with BaselineExposure. The matrices are the project's measured Sony, Canon or general sensor averages. This is an estimate, with no camera-specific profile matching, HDR merging, lens distortion or parallax correction. Check joins at 100%, especially near objects, large movements and exposures with clipped channels. Merging runs outside the app. Reopening and exporting still need memory for the picture.
