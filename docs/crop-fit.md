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
