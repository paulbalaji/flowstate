# Crop detail at Fit

At `30e3064a` the preview started from a 2048 px copy of the whole photo. A centred crop retaining 10% of each side therefore had only 205 px on its long edge, regardless of the size of the original.

## Measurement

Four public ISO 100 inputs, a RAW and JPEG from each of the Ricoh GR III and Leica Q3. These are separate tests against each photo’s own export. No comparison between cameras or with Lightroom. No tuning. The rectangles retain the stated fraction of each side, with and without snapping to sensor pixels. The snapped cases reproduce the stored level rectangles from `cad92d23`. The named rows use all the fixed choices on the original frame. Original is the uncropped control.

1. Leave import defaults alone. Apply just the crop. Render the Metal canvas at Fit, waiting for any refinement.
2. Export a native 16-bit ProPhoto RGB TIFF with the same edits. Decode and reduce it through the geometry stage alone to a maximum long edge of 2048 px.
3. Draw both with the canvas sampler into separate sRGB8 targets at a long edge of 2048 px. When a crop has fewer original pixels, both sides still fill the same window.
4. Measure sharpness as RMS of horizontal and vertical first differences in green, divided by the same measure on the reference. 100% means equal edge strength. Mean and p99 count absolute differences across RGB channels in codes out of 255. Over 8 counts pixels with at least one channel more than eight codes apart.

Native and Fit sizes give long edges before drawing. The reference includes a separate resize after geometry. A single combined crop and resize can give different sampling even at the same dimensions.

## Baseline

The largest loss in edge strength at 10% was on the Q3 JPEG. It retained 12.5%. On the Q3 RAW, 78.6% of the window differed by more than eight codes. The problem also affects the fixed square ratio. All four square previews were smaller than the window even though the native crops exceeded 2048 px.

| Photo | Crop | Native px | Fit px | Sharpness % | Mean | p99 | Over 8 % |
|---|---|---:|---:|---:|---:|---:|---:|
| GR III JPEG | 10% | 600 | 205 | 30.4 | 5.95 | 66 | 18.09 |
| GR III JPEG | 25% | 1500 | 512 | 39.2 | 5.39 | 36 | 22.74 |
| GR III JPEG | 50% | 3000 | 1024 | 43.0 | 5.99 | 41 | 25.72 |
| GR III JPEG | 75% | 4500 | 1536 | 51.8 | 4.39 | 33 | 18.77 |
| GR III JPEG | Original | 6000 | 2048 | 92.7 | 1.53 | 15 | 3.85 |
| GR III JPEG | 1:1 | 4000 | 1365 | 50.3 | 5.47 | 47 | 20.39 |
| GR III JPEG | 3:2 | 6000 | 2047 | 78.1 | 3.59 | 37 | 13.39 |
| GR III JPEG | 2:3 | 4000 | 1365 | 49.0 | 4.86 | 36 | 19.74 |
| GR III JPEG | 4:5 | 4000 | 1365 | 49.1 | 4.52 | 35 | 18.10 |
| GR III JPEG | 5:4 | 5000 | 1706 | 64.4 | 2.88 | 26 | 10.89 |
| GR III JPEG | 16:9 | 6000 | 2048 | 92.4 | 2.76 | 30 | 9.46 |
| GR III JPEG | 9:16 | 4000 | 1365 | 49.8 | 6.64 | 52 | 25.13 |
| GR III JPEG | 10% snapped | 600 | 205 | 37.0 | 6.41 | 71 | 18.14 |
| GR III JPEG | 25% snapped | 1500 | 512 | 39.2 | 5.39 | 36 | 22.74 |
| GR III JPEG | 50% snapped | 3000 | 1024 | 43.0 | 5.99 | 41 | 25.72 |
| GR III JPEG | 75% snapped | 4500 | 1536 | 60.7 | 5.25 | 42 | 21.91 |
| Q3 JPEG | 10% | 952 | 205 | 12.5 | 10.18 | 114 | 27.05 |
| Q3 JPEG | 25% | 2380 | 512 | 21.9 | 9.17 | 65 | 35.77 |
| Q3 JPEG | 50% | 4760 | 1024 | 28.1 | 8.99 | 65 | 34.27 |
| Q3 JPEG | 75% | 7140 | 1536 | 41.3 | 6.57 | 52 | 26.05 |
| Q3 JPEG | Original | 9520 | 2048 | 85.9 | 2.58 | 28 | 8.99 |
| Q3 JPEG | 1:1 | 6336 | 1363 | 44.8 | 6.64 | 60 | 23.10 |
| Q3 JPEG | 3:2 | 9504 | 2044 | 63.8 | 3.42 | 36 | 12.47 |
| Q3 JPEG | 2:3 | 6336 | 1363 | 44.4 | 6.33 | 53 | 23.22 |
| Q3 JPEG | 4:5 | 6336 | 1363 | 44.5 | 5.81 | 49 | 21.53 |
| Q3 JPEG | 5:4 | 7920 | 1703 | 53.6 | 5.99 | 56 | 21.39 |
| Q3 JPEG | 16:9 | 9520 | 2048 | 85.4 | 4.23 | 43 | 15.87 |
| Q3 JPEG | 9:16 | 6336 | 1363 | 44.4 | 6.62 | 54 | 24.43 |
| Q3 JPEG | 10% snapped | 952 | 205 | 19.0 | 10.99 | 119 | 28.37 |
| Q3 JPEG | 25% snapped | 2380 | 512 | 21.9 | 9.17 | 65 | 35.77 |
| Q3 JPEG | 50% snapped | 4760 | 1024 | 33.4 | 9.49 | 69 | 35.10 |
| Q3 JPEG | 75% snapped | 7140 | 1536 | 48.6 | 7.29 | 60 | 27.36 |
| GR III RAW | 10% | 600 | 205 | 33.1 | 5.36 | 71 | 16.56 |
| GR III RAW | 25% | 1500 | 512 | 45.3 | 4.19 | 32 | 18.81 |
| GR III RAW | 50% | 3000 | 1024 | 50.6 | 4.61 | 35 | 22.44 |
| GR III RAW | 75% | 4500 | 1536 | 59.5 | 3.51 | 29 | 16.47 |
| GR III RAW | Original | 6000 | 2048 | 99.3 | 0.39 | 4 | 0.41 |
| GR III RAW | 1:1 | 4000 | 1365 | 58.7 | 4.60 | 41 | 19.68 |
| GR III RAW | 3:2 | 6000 | 2047 | 83.8 | 2.94 | 32 | 12.18 |
| GR III RAW | 2:3 | 4000 | 1365 | 57.3 | 3.79 | 31 | 17.27 |
| GR III RAW | 4:5 | 4000 | 1365 | 57.4 | 3.57 | 30 | 15.83 |
| GR III RAW | 5:4 | 5000 | 1706 | 71.5 | 2.29 | 21 | 8.92 |
| GR III RAW | 16:9 | 6000 | 2048 | 99.2 | 2.20 | 24 | 8.04 |
| GR III RAW | 9:16 | 4000 | 1365 | 58.2 | 5.55 | 48 | 24.47 |
| GR III RAW | 10% snapped | 600 | 205 | 40.7 | 5.87 | 76 | 16.74 |
| GR III RAW | 25% snapped | 1500 | 512 | 45.3 | 4.19 | 32 | 18.81 |
| GR III RAW | 50% snapped | 3000 | 1024 | 50.6 | 4.61 | 35 | 22.44 |
| GR III RAW | 75% snapped | 4500 | 1536 | 68.2 | 4.33 | 37 | 19.88 |
| Q3 RAW | 10% | 952 | 205 | 25.2 | 19.33 | 80 | 78.59 |
| Q3 RAW | 25% | 2380 | 512 | 39.5 | 15.00 | 70 | 67.80 |
| Q3 RAW | 50% | 4760 | 1024 | 41.6 | 11.37 | 62 | 53.69 |
| Q3 RAW | 75% | 7140 | 1536 | 54.1 | 7.22 | 47 | 37.65 |
| Q3 RAW | Original | 9520 | 2048 | 101.4 | 0.72 | 8 | 1.63 |
| Q3 RAW | 1:1 | 6336 | 1363 | 61.7 | 8.15 | 60 | 36.72 |
| Q3 RAW | 3:2 | 9504 | 2044 | 78.7 | 3.80 | 26 | 20.39 |
| Q3 RAW | 2:3 | 6336 | 1363 | 61.2 | 5.87 | 45 | 28.79 |
| Q3 RAW | 4:5 | 6336 | 1363 | 61.2 | 5.29 | 41 | 26.59 |
| Q3 RAW | 5:4 | 7920 | 1703 | 68.9 | 7.93 | 59 | 35.97 |
| Q3 RAW | 16:9 | 9520 | 2048 | 101.5 | 6.06 | 41 | 32.30 |
| Q3 RAW | 9:16 | 6336 | 1363 | 61.2 | 6.01 | 45 | 29.29 |
| Q3 RAW | 10% snapped | 952 | 205 | 38.5 | 21.36 | 100 | 77.57 |
| Q3 RAW | 25% snapped | 2380 | 512 | 39.5 | 15.00 | 70 | 67.80 |
| Q3 RAW | 50% snapped | 4760 | 1024 | 50.5 | 12.97 | 75 | 55.66 |
| Q3 RAW | 75% snapped | 7140 | 1536 | 64.0 | 9.01 | 58 | 44.38 |

## Settled Fit

Keep the 2048 px whole photo for drags. Sizing that input to the crop would need 8192 px for the 25% Q3 crop. The live preview accepts at most 4096. For the still frame, the original supplies the pixels and the export stage applies its 2048 px limit to the crop. This also keeps the native scale for sharpening and the delivered scale for grain. The fade uses the incoming resolution and the original photo coordinates throughout.

All 60 crops reached 2048 px or their native long edge. Sharpness was 99.995% to 100.001% of the reduced TIFF. All 30 JPEG crops and six RAW crops matched exactly. The largest RAW mean was under 0.0043 codes, the largest p99 was zero and the largest individual difference was 26. All four uncropped controls reproduced their baseline scores. At 99.99% opacity the final blend differed by at most one code from settled Fit. These were offscreen draws, without window presentation.

At 10%, Compare matched Develop exactly for the crop and the original. All four settled grid tiles matched the same TIFFs reduced to 640 px or native size, whichever was smaller. The saved previews had the correct dimensions. JPEG compression left mean differences of 0.85 to 2.93 and p99 up to 15. Grain at 45 and Sharpening at 100 each stayed within one code of a 2048 px TIFF export. For both effects, neighbour difference RMS divided by residual RMS in green agreed within 0.01% with the export. This measures the spacing of the effect after subtracting the version without it.

## Cost

One fresh viewer per photo and crop, after import. First ends when the moving canvas is ready. Sharp includes that first frame and the refinement. The window also waits 120 ms on opening or 40 ms after a drag and fades over 120 ms with motion enabled. Memory is physical footprint after ten exposure changes and the peak for the process including import. The costs below are absolute, measured in a quiet slot. No cold disk or end-to-end input latency claim.

| Photo | Crop | First ms | Sharp ms | Drag median ms | Slowest ms | Resident MiB | Peak MiB |
|---|---:|---:|---:|---:|---:|---:|---:|
| GR III JPEG | 10% | 120.1 | 270.1 | 1.22 | 1.42 | 625 | 899 |
| GR III JPEG | 25% | 119.2 | 278.8 | 1.28 | 1.57 | 632 | 915 |
| GR III JPEG | 50% | 121.1 | 293.6 | 1.66 | 1.78 | 685 | 949 |
| GR III JPEG | 75% | 120.9 | 302.1 | 2.04 | 2.29 | 701 | 951 |
| Q3 JPEG | 10% | 239.5 | 653.0 | 1.22 | 1.44 | 1156 | 1965 |
| Q3 JPEG | 25% | 242.9 | 655.2 | 1.26 | 1.46 | 1186 | 1989 |
| Q3 JPEG | 50% | 241.3 | 665.0 | 1.64 | 1.80 | 1202 | 1997 |
| Q3 JPEG | 75% | 244.1 | 668.0 | 2.18 | 2.31 | 1229 | 2018 |
| GR III RAW | 10% | 265.2 | 315.9 | 1.45 | 1.57 | 404 | 679 |
| GR III RAW | 25% | 249.2 | 305.2 | 1.55 | 1.71 | 416 | 700 |
| GR III RAW | 50% | 259.4 | 319.5 | 1.77 | 2.01 | 438 | 723 |
| GR III RAW | 75% | 252.2 | 322.8 | 2.68 | 2.86 | 464 | 736 |
| Q3 RAW | 10% | 1103.7 | 1219.9 | 1.47 | 1.59 | 776 | 1469 |
| Q3 RAW | 25% | 1085.4 | 1204.0 | 1.53 | 1.74 | 790 | 1500 |
| Q3 RAW | 50% | 1081.4 | 1209.4 | 1.85 | 2.62 | 807 | 1507 |
| Q3 RAW | 75% | 1076.7 | 1206.5 | 2.28 | 2.47 | 833 | 1521 |

The budget was a typical drag under 35 ms and no drag above 50 ms. Each group covers ten changes per crop per photo at the four requested fractions. Move and Resize change the stored rectangle. Sharpening and Grain vary the amount. Times include rendering the updated Metal texture.

| Change | Frames | Median ms | Slowest ms |
|---|---:|---:|---:|
| Exposure | 160 | 1.59 | 2.86 |
| Move | 160 | 0.75 | 1.8 |
| Resize | 160 | 0.74 | 1.58 |
| Sharpen | 160 | 1.52 | 3.81 |
| Grain | 160 | 1.76 | 5.19 |
