# Panorama preview experiment

This command stitches a row or grid of overlapping, upright RGB proofs. It runs separately from the app and never edits the inputs. Each proof must be at most 1024 pixels on its long edge. Supply 2 to 32 photos and a new PNG path.

On Apple silicon with the macOS SDK, use the project's Zig 0.17.1 toolchain and a Python environment with opencv-python-headless 5.1.0.95 and NumPy. From the checkout root run

```sh
bash Experiments/Panorama/build.sh
python3 Experiments/Panorama/stitch.py result.png proofs/*.jpg
```

OpenCV estimates camera rotations and focal lengths from SIFT correspondences, then fits a spherical canvas. The script rejects disconnected selections and measures brightness differences in overlaps. Zig bounds the preview and streams 128 rows at a time. Metal projects the input pixels directly into those rows and favours the frame furthest from its edge. Transparent pixels are outside the coverage.

Use still subjects photographed from one position. Inspect lines and motion in the overlaps. The feather can double a moving subject. There is no parallax correction, automatic crop, RAW processing or full-size merge here.
