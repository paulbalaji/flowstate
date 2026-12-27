# Colour for an unmeasured camera

Use validated DNG matrices automatically. No universal fallback passed. The Sony average passed 20/20 with the +⅓ EV adjustment and 0/20 without it. Pooled JPEGs missed every chart. Alignment cannot separate saturation from sensor response.

We withheld each calibration after decoding. [Colour](camera-profiles.md#reproduce-the-profiles) already uses the DNG matrices. The Leica donor duplicates both Q3 matrices. R6 III and ZR references use provisional R6 II and Z f measurements.

All 71 public development frames supplied white balance (WB). WB alone passed 0/48 non-DNG frames. We read metadata independently. Nikon NEFInfo 0x12 gave nine fractions with D65 row sums, adapted here to D50. Canon v13 yielded no identifiable XYZ matrix. We tested v66’s near-identity matrix as linear sRGB. Sony SR2 0x7800 remains unscored pending verified primaries and illuminant.

We fitted grey-preserving matrices to 8,000 registered areas per JPEG, estimating tone slope per frame and saturation from other cameras. Brackets count training scenes or same-maker donors. A/D65 averages exclude the target and its donor. Pools include training scenes, never charts. Each phone module had one frame.

Entries average per-frame ΔE00 statistics against Colour at 300 px with exposure and tint fixed. Pass requires mean below 1, p95 below 3 and linear Y SSIM above 0.99. Dots mark missing regions. Only two scenes supplied skin.

| Camera | Source | Frames | Mean | p95 | Grey | Skin | Sky | Foliage | 24 patches | Pass | Pass without offsets |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Q3 | File | 9 | 0.00 | 0.00 | 0.00 | · | · | 0.00 | · | 9 | 9 |
| Q3 | One JPEG | 9 | 0.96 | 2.68 | 0.54 | · | · | 2.17 | · | 7 | 7 |
| Q3 | Pooled (9) | 9 | 0.91 | 2.61 | 0.46 | · | · | 2.19 | · | 7 | 7 |
| Q3 | Maker (1) | 9 | 0.00 | 0.00 | 0.00 | · | · | 0.00 | · | 9 | 9 |
| GR III | File | 9 | 0.00 | 0.00 | 0.00 | · | 0.00 | · | · | 9 | 9 |
| GR III | One JPEG | 9 | 1.38 | 3.36 | 0.59 | · | 3.35 | · | · | 2 | 2 |
| GR III | Pooled (9) | 9 | 1.15 | 2.87 | 0.42 | · | 3.56 | · | · | 3 | 3 |
| iPhone 18 Pro | File | 3 | 0.00 | 0.00 | 0.00 | · | 0.00 | · | · | 3 | 2 |
| iPhone 18 Pro | One JPEG | 3 | 4.59 | 7.37 | 2.79 | · | 4.62 | · | · | 0 | 0 |
| ZR | File | 7 | 0.60 | 1.84 | 0.21 | · | 0.65 | 1.27 | · | 6 | 0 |
| ZR | One JPEG | 7 | 1.20 | 3.26 | 0.41 | · | 1.52 | 1.92 | · | 2 | 0 |
| ZR | Pooled (7) | 7 | 1.17 | 3.32 | 0.36 | · | 1.53 | 1.73 | · | 2 | 0 |
| ZR | Maker (1) | 7 | 0.49 | 1.18 | 0.22 | · | 0.56 | 0.62 | · | 7 | 0 |
| R6 III | v66 test | 12 | 3.93 | 7.16 | 1.66 | 7.73 | 3.72 | 3.72 | · | 0 | 0 |
| R6 III | One JPEG | 12 | 2.03 | 4.06 | 0.91 | 6.22 | 2.01 | 1.29 | · | 2 | 2 |
| R6 III | Pooled (10) | 12 | 1.78 | 3.57 | 0.77 | 4.98 | 1.66 | 1.52 | · | 3 | 3 |
| R6 III | Maker (5) | 12 | 0.74 | 1.40 | 0.28 | 3.44 | 0.37 | 0.43 | · | 9 | 9 |
| 5D IV | WB only | 9 | 4.23 | 7.92 | 1.95 | 6.03 | · | · | · | 0 | 0 |
| 5D IV | One JPEG | 9 | 1.45 | 3.05 | 0.75 | 1.80 | · | · | · | 0 | 0 |
| 5D IV | Pooled (9) | 9 | 1.18 | 2.71 | 0.49 | 1.76 | · | · | · | 2 | 0 |
| 5D IV | Maker (5) | 9 | 0.95 | 1.69 | 0.39 | 0.80 | · | · | · | 5 | 0 |
| α7 IV | WB only | 13 | 4.55 | 7.54 | 1.83 | · | · | 7.73 | · | 0 | 0 |
| α7 IV | One JPEG | 13 | 2.06 | 4.49 | 0.67 | · | · | 2.78 | · | 0 | 0 |
| α7 IV | Pooled (10) | 13 | 1.84 | 3.97 | 0.57 | · | · | 2.41 | · | 4 | 0 |
| α7 IV | Maker (3) | 13 | 0.20 | 0.47 | 0.08 | · | · | 0.17 | · | 13 | 0 |
| GR III chart | File | 2 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 | 0.00 | 2 | 2 |
| GR III chart | One JPEG | 2 | 1.45 | 4.58 | 0.81 | 2.72 | 2.57 | 3.18 | 2.78 | 0 | 0 |
| GR III chart | Pooled (9) | 2 | 1.05 | 4.14 | 0.36 | 2.57 | 2.06 | 2.26 | 2.53 | 0 | 0 |
| α7 IV chart | WB only | 7 | 2.47 | 9.09 | 0.84 | 6.17 | 5.92 | 7.55 | 6.45 | 0 | 0 |
| α7 IV chart | One JPEG | 7 | 1.23 | 4.50 | 0.48 | 2.67 | 4.05 | 3.17 | 3.14 | 0 | 0 |
| α7 IV chart | Pooled (10) | 7 | 1.04 | 4.05 | 0.27 | 2.67 | 2.96 | 3.18 | 2.84 | 0 | 0 |
| α7 IV chart | Maker (3) | 7 | 0.30 | 1.13 | 0.11 | 0.93 | 0.45 | 0.77 | 0.69 | 7 | 0 |

Validate matrix conditioning, white and layout. Reject unsupported files explicitly. Photographers need no calibration step.

Files usually give orientation, crop, mosaic and levels. Validate masked black, CR2 and NEF white, compression and gain transitions separately. Lens flags alone cannot supply correction coefficients. Estimate missing noise from flat areas.

The decoder rejected eight GR III level pairs, one asymmetric Q3 crop, R6 III ISO 8000 and 12800, and α7 IV ISO 25600.
