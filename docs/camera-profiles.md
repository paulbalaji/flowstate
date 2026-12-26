# Camera calibration without external profiles

**Keep the app defaults unchanged.** Only Q3 B Monochrome passed, on a shoot used for tuning. Neither profile passed any of the five held-back frames. Mean and p95 ΔE00 fell and linear Y SSIM rose on all nine frames for each profile compared with `49b6830`.

Each shoot has equal weight. We averaged the individual frame statistics within each shoot first, including the frame percentiles.

| Split | Profile | Mean ΔE00 before | Mean ΔE00 after | p95 ΔE00 before | p95 ΔE00 after | Tone before | Tone after | Passed after |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Held back | Colour | 6.007 | 3.452 | 9.940 | 5.353 | 4.705 | 1.889 | 0/5 |
| Held back | Monochrome | 5.451 | 3.757 | 10.653 | 7.091 | 5.451 | 3.757 | 0/5 |
| Tuning | Colour | 5.542 | 3.518 | 10.543 | 6.888 | 4.610 | 2.380 | 0/4 |
| Tuning | Monochrome | 4.595 | 2.006 | 9.736 | 4.459 | 4.595 | 2.006 | 1/4 |

Colour’s largest mean component is still lightness on the 5D IV and α7 IV. Hue now dominates on all three phone modules. The weighted hue term rose on every Colour frame. It remains smaller than Apple RAW on eight of nine, with the telephoto the exception. The camera matrices did not change. Changing tone on the channel extrema can also change the resulting Lab hue and chroma.

For the next comparison, meter a grey chart on the 5D IV and α7 IV to separate camera exposure from a creative curve. Check white balance per phone module before changing hue. The R6 III and ZR need first calibrations.

This offline prototype leaves the app’s defaults unchanged. Lightroom is a rendering target. Agreement with its profiles does not establish physical accuracy.

## What the cameras recorded

These observations apply to the public files below. ExifTool 13.68 with duplicate, unknown and grouped tags enabled and the existing Zig readers were used to check the originals. No inspected file exposed DNG ForwardMatrix1/2, a profile hue/saturation map or a profile colour table. Unknown maker data was left uninterpreted. A menu setting alone does not supply a numerical transform.

| Body and file | Colour and white balance | Tone | Lens data |
|---|---|---|---|
| Leica Q3, full DNG | A and D65 ColorMatrix pair, AsShotNeutral, 0 EV | No profile curve | Three-plane WarpRectilinear. The earlier opcode repairs bad pixels. |
| Ricoh GR III, DNG | A and D65 pair, unity AnalogBalance, AsShotNeutral, about −0.506 EV. Additional Pentax A2/B2 matrices unused. | No profile curve | Peripheral illumination flag on, distortion and chromatic aberration flags off. No DNG lens opcodes. |
| iPhone 18 Pro, 48 MP linear DNG, three rear modules | Module-specific A and D65 pair, unity AsShotNeutral and non-unit AnalogBalance. Baselines +4.108, +0.635 and +0.512 EV for main, ultra wide and telephoto. | 257-point profile curve, spatial gain map and separate 10-bit linearisation table | No lens opcodes. The profile gain map adjusts local tone. |
| EOS 5D Mark IV, regular CR2 | Colour data v13, as-shot RGGB gains. No identified XYZ calibration. | Standard selector | LensCorrectionData2 and flags, corrections off on this frame |
| EOS R6 Mark III, full CR3 | Colour data v66, as-shot RGGB gains. No identified XYZ calibration. | Standard selector | CTMD lens data includes radial and peripheral illumination curves. Chromatic aberration correction on. |
| Nikon ZR, lossless NEF | Red and blue gains, colour balance v0803. No identified XYZ calibration. | Maker contrast curve, picture controls | Required radial distortion and vignette coefficients |
| Sony α7 IV, compressed ARW | RGGB gains and private SR2 matrix 0x7800. Its target space and illuminant are unverified. | Four SonyToneCurve values, no DNG profile curve | Vignetting 0x7032, lateral aberration 0x7035 and distortion 0x7037. Only lateral correction used here. |

The Sony shading values are a candidate for a separate flat-field check. Their radial convention and gain scale need verification before replacing the optional external lens profile. No external lens profile is used in this experiment.

## Reproduce the profiles

Call `sg_raw_prepare`, optionally `sg_raw_reduce`, then `sg_raw_profile` with the returned dimensions and an opaque ProPhoto RGBA16 destination. Release each handle with `sg_raw_release`. All three selections share camera samples, As Shot white balance, 0 EV and the file’s baseline exposure. The 5D IV and α7 IV files have no identified baseline and receive zero correction. A missing camera calibration returns an error.

- `SG_NEUTRAL` uses an identity response to isolate camera colour and exposure.
- `SG_COLOUR` applies the Colour curve with power 1.75 and knee 0.074.
- `SG_MONOCHROME` uses power 1.815 and knee 0.0646, then mixes linear ProPhoto red, green and blue in proportions 46%, 44% and 10%.

For either curve, raise linear input x to the power p to obtain y. Return `(1 + knee) × y / (knee + y)`. This fixes black and white. The shared stage maps the darkest and lightest channels and keeps the middle channel’s relative position. The response and grey mix are global. The profiles add no local adjustment, colour table, fitted exposure, ISO correction or highlight recovery.

The DNG solve interpolates in reciprocal temperature, inverts the camera matrix and adapts the scene white to D50 with Bradford. For the already balanced iPhone pixels, infer the illuminant from reciprocal AnalogBalance and omit the second white division. The common profile deliberately leaves the Apple spatial gain and curve out. The separate embedded Apple default remains available.

### Sources and reproduction of the two measured pairs

`Scripts/camera_matrices.py` reads [rawtoaces-data at e9b8503](https://github.com/AcademySoftwareFoundation/rawtoaces-data/tree/e9b8503cf8a0641f40e5345d9757bde60c15f423/data). Weta Digital measured the [5D Mark IV](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Canon_EOS_5D_Mark_IV_380_780_5.json) and [ILCE-7M4](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Sony_ILCE-7M4_380_780_5.json) responses. The measurements and scitech’s [190 reflectances](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/training/training_spectral.json) carry [Apache 2.0](rawtoaces-LICENSE.txt). The observer is the International Commission on Illumination (CIE), Vienna, 2019, [CIE 1931 colour-matching functions](https://doi.org/10.25039/CIE.DS.xvudnb9b), as supplied in that revision’s cmf_1931.json under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

Sample 380 to 780 nm every 5 nm. Integrate each patch against the sensor and observer under two Planck radiators, 2856 K and 6504 K. These approximate the temperature endpoints. The latter lacks daylight’s spectral structure. Fit camera RGB to XYZ by least squares subject to mapping the perfect diffuser exactly, then invert. Only the resulting 3 × 3 coefficients are stored. Keep the source notices with any distribution. No Lightroom images enter this computation.

```sh
python3 Scripts/camera_matrices.py /path/to/rawtoaces-data/data
python3 -m unittest Scripts.test_camera_matrices
Scripts/zig.sh test -j3
```

## Ten minutes per body

Use a clean, unfaded 24-patch ColorChecker Classic, a stand, a tripod and a genuine tungsten or halogen lamp. Have the two lighting positions ready. Use the chart’s own reference measurements if available. Record the chart edition, light, lens, ISO, shutter, aperture and file mode. Repeat for each phone module.

1. **Minutes 0–2.** Select full-resolution RAW, base ISO, manual exposure, fixed aperture around f/5.6 where available, no filters, bracketing automation or creative effects. Use ordinary single exposures. On the phone select 48 MP ProRAW and lock focus and exposure. Keep the module fixed and disable flash. Fill about half the frame width with the chart, centred, square to the camera, grey row at the bottom. Focus on the patch edges.
2. **Minutes 2–5.** Use steady daylight away from coloured walls, foliage and reflected sky patches. Light the chart from about 45° to the side. Ensure no glare, cast shadow or brightness gradient. Set daylight white balance if available. Meter on the middle grey and adjust shutter until the white patch sits just short of clipping in every RGB channel. Capture that exposure, then one stop darker, then repeat the first exposure. Use exposure compensation if necessary.
3. **Minutes 5–8.** Move indoors, exclude daylight and switch off other lights. Use one undimmed tungsten lamp near 2850 K, about 45° to the side and several chart widths away. Avoid warm-white LEDs. Set tungsten white balance if available, re-meter and repeat the three exposures without moving the camera between shots.
4. **Minutes 8–10.** Check sharp patch edges, even light, no specular reflections and no clipped white. Repeat a set if needed. Keep all six original RAWs, label the lighting sets and note any automatic processing or changes of module.

Use unclipped patch centres after black subtraction. Estimate white balance from the grey row, check exposure and tone separately, then solve a white-preserving matrix per illuminant against measured patch values. Reserve patches and a separate scene for verification. The R6 Mark III and ZR need first calibrations. The other five need independent checks of the existing estimates, particularly saturated patches and tungsten neutrals. These shots cannot identify local tone behaviour, spectral sensitivities, lens shading or Adobe’s creative intent.

## How the curves were chosen

The previous response (`49b6830`) lifted dark shadows too far while leaving upper midtones dark. We tested whether moving exposure alone could correct it. The diagnostic used 50,000 pixels per frame sampled without replacement from the neutral output. We reconstructed the original profile response and compared lightness with each controlled Lightroom export.

We grouped the nine paired frames into six shoots by source and capture date. The Q3 frames are 42 seconds apart. The three phone frames span ten seconds. The GR III frames come from separate sources and dates.

| Split | Shoot 1 | Shoot 2 | Shoot 3 |
| --- | --- | --- | --- |
| Curve selection | Q3 B and C | GR III 3115 | 5D IV |
| Held back | GR III 39 | α7 IV | All three iPhone modules |

All frames had been inspected before this exercise. The α7 IV exposure diagnostic preceded curve selection. No held-back frame contributed to parameter optimisation. We compared only brightness for tuning. We minimised the power mean (exponent 1.5) of absolute weighted lightness error, with 8,000 samples per shoot split equally between its frames. For Monochrome, the three non-negative mix coefficients sum to one. Adding a linear term before compression and a second power afterwards reduced the training loss in units of weighted lightness by less than 0.005 for either profile. We kept two parameters per curve and rounded the results.

### Exposure, curve shape and highlights

An exposure change can explain part of the 5D IV and α7 IV Colour misses. A hypothetical shift removed 44% and 48% of the previous absolute lightness error. Bright or clipped regions accounted for only 7% and 2%. The rest included a large change of sign across the tonal range. For example, the α7 IV averaged 1.68 weighted units too light below reference L* 20 and 11.77 too dark at L* 75–90.

The table separates three contributions to the old mean absolute weighted lightness error. First set aside highlights, defined as reference L* ≥ 90 or any neutral output channel at white. Sweep one diagnostic exposure per body and profile from −1 to +1.5 EV in 0.01 EV steps on all other samples, retaining the lowest mean absolute error. Pool the three phone modules for this check. No diagnostic shift enters either profile.

- **Saved** is the error removable by that exposure shift.
- **Remaining** includes curve shape, colour conversion and local differences. With real photographs these cannot be identified separately.
- **Bright** counts all error in the reserved highlights, an upper bound on the effect of highlight handling there.

All contributions use the full sample count as denominator. The last two columns show the measured new response without diagnostic shifts on those same two regions. Comparing old and new Colour isolates the curve change. Monochrome also changes the mix.

| Camera | Profile | Old | Shift (EV) | Saved | Remaining | Bright | New below highlights | New bright |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Q3 | Colour | 3.896 | 0.020 | 0.001 | 3.502 | 0.393 | 1.688 | 0.056 |
| Q3 | Monochrome | 4.332 | 0.070 | 0.023 | 4.043 | 0.267 | 0.910 | 0.141 |
| GR III | Colour | 3.538 | 0.160 | 0.265 | 3.267 | 0.006 | 1.434 | 0.000 |
| GR III | Monochrome | 3.974 | 0.090 | 0.068 | 3.903 | 0.004 | 2.142 | 0.001 |
| 5D IV | Colour | 6.555 | 0.670 | 2.861 | 3.259 | 0.435 | 3.974 | 0.094 |
| 5D IV | Monochrome | 5.959 | 0.550 | 1.809 | 3.821 | 0.329 | 2.968 | 0.038 |
| α7 IV | Colour | 6.641 | 0.550 | 3.159 | 3.343 | 0.140 | 3.269 | 0.016 |
| α7 IV | Monochrome | 7.685 | 0.650 | 3.078 | 4.461 | 0.146 | 5.823 | 0.024 |
| Phone | Colour | 3.825 | 0.240 | 0.867 | 2.745 | 0.213 | 0.835 | 0.025 |
| Phone | Monochrome | 4.238 | 0.040 | 0.017 | 4.045 | 0.177 | 3.049 | 0.054 |

## Would I start an edit from these?

I compared each candidate with the corresponding Lightroom export as a whole image and at 100% in two 304 × 304 regions. These are subjective judgements from clipped sRGB previews. I looked for usable shadow and highlight separation, believable colour and intact fine detail. A yes can still miss the numerical target.

| Frame | Colour | Monochrome |
| --- | --- | --- |
| Q3 B | Yes. Bright yellow-green plants and blue reflections are strong. Fine branches and the shaded sculpture still read clearly. | Yes. The sculpture retains texture and the reflections separate from the bank. |
| Q3 C | No. The moss turns fluorescent yellow-green and the bark looks too yellow. The fine texture is intact. | Yes. Good bark detail and continuous shade across the rocks. |
| GR III 3115 | Yes. Slightly violet sky and greener grass, but fine blades and cloud texture survive. | Yes. The dune path and grasses separate well, though the dark foreground is a little heavy. |
| 5D IV | No. Sky too dark and visibly speckled at 100%. The red swatch shifts towards crimson and the trees close up. | Yes for a contrasty edit. The sky smooths out and the chart edges hold, but I would lift the dark trees. |
| GR III 39 | Yes. The yellow jacket and blue strokes are vivid. Paper texture and eyes stay distinct. | Yes. The lettering stays legible. The jacket is a little duller than in Lightroom. |
| α7 IV | Yes with reservations. Greens are strong and the gate is dark. Leaf veins and sign edges remain distinct. | Yes. More subdued foliage and heavy shadows, but enough separation to lift the trees. |
| Phone main | Yes with reservations. The sky shifts towards violet and the quay looks warm. Reflection detail washes out in both. | Yes. Clean window edges away from the white reflection, less separation across the brightest panes. |
| Phone ultra wide | Yes. Warm water and a less cyan sky. Green and violet fringes on small reflections appear in both versions. | Yes. Strong cloud separation. Soft water highlights persist at 100%. |
| Phone telephoto | Yes with reservations. Glass looks greener and the frames creamy. I would correct the white balance before matching the other modules. | Yes. Clear bands and window divisions. Soft edges are similar in the reference. |

## Public frame comparisons

Lightroom Classic 16.1 build 202612111216, process 15.4. Controlled Adobe Color and Adobe Monochrome exports used As Shot at 0 EV with detail and optional corrections off. Untouched imports and Develop edits are outside this comparison. The nine paired frames represent five bodies across six shoots. The R6 III and ZR add one control shoot each. Both lack an independently verified camera calibration here. We excluded them from profile selection and scoring of our own profiles. No other modes, including iPhone mosaic, were sampled.

Apple RAW uses the app’s comparison TIFF export with zero controls, plus its native monochrome conversion for the grey comparison. It cannot apply the requested Adobe profiles. Engine + Adobe uses the separate existing RenderPairs SDR comparison for the same RAW with the appropriate Adobe Standard camera profile (v2 for Q3) and Adobe Color or Adobe Monochrome. We used the comparators for scoring alone. Our two profiles require no Adobe installation.

We scored every registered pixel in D50 Lab from ProPhoto RGB16. Each pair is **mean / p95**. Tone, chroma and hue are absolute weighted CIEDE2000 terms. The full ΔE00 includes their rotation interaction. The columns do not add and each percentile is independent. SSIM uses linear Y and disjoint 8 × 8 windows. A frame needs mean ΔE00 < 1, p95 < 3 and SSIM > 0.99 together.

All 22 Lightroom reference pairs repeated exactly. All 558 registration tiles across 62 comparisons showed reliable zero displacement. No attempted comparison was dropped. Apple RAW passed 0/11 in each treatment. The engine with Adobe profiles passed 11/11 in each. On the nine paired frames, Colour beat Apple RAW on mean ΔE00 for seven and Monochrome for six.

Public RAW SHA-256 prefixes identify the frames. Q3 B and C use ISO 250 and 500. GR III 3115 and 39 are the raw.pixls.us and Photography Blog controls at ISO 100. The 5D IV and α7 IV use raw.pixls.us 983 and 6932. The three rear modules come from one [Prophotos review](https://www.prophotos.ru/reviews/25128-test-iphone-18-pro-zachem-ayfonu-diafragma). The R6 III and ZR are ISO 100.

| Camera | First | Second | Third |
|---|---|---|---|
| Q3 | 9f9739b4c40f | bc1a83427235 | |
| GR III | 05513ee72f7c | c23de063ddc2 | |
| 5D IV | 02b23f9cc6dc | | |
| α7 IV | 73c79fd9fbd7 | | |
| iPhone 18 Pro | 5d8aa7136cc0 | 987720cbb329 | 6630342b2c44 |
| R6 III | e491e4bb9609 | | |
| ZR | 362448d8551a | | |

### Colour against Adobe Color

| Frame | Source | ΔE00 | Tone | Chroma | Hue | SSIM |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Q3 B | Colour | 3.202 / 6.880 | 1.664 / 3.891 | 2.032 / 4.890 | 1.386 / 3.941 | 0.98074 |
|  | Apple RAW | 5.083 / 11.691 | 1.526 / 4.508 | 2.819 / 7.090 | 3.102 / 10.058 | 0.97675 |
|  | Engine + Adobe | 0.681 / 1.829 | 0.105 / 0.315 | 0.410 / 1.242 | 0.435 / 1.369 | 0.99974 |
| Q3 C | Colour | 3.941 / 7.431 | 1.820 / 4.261 | 2.227 / 4.995 | 2.281 / 4.697 | 0.98007 |
|  | Apple RAW | 6.258 / 12.339 | 2.384 / 8.386 | 3.295 / 7.408 | 3.952 / 10.654 | 0.95818 |
|  | Engine + Adobe | 0.630 / 1.585 | 0.145 / 0.355 | 0.337 / 1.025 | 0.421 / 1.258 | 0.99964 |
| GR III 3115 | Colour | 2.691 / 4.824 | 1.361 / 2.706 | 1.225 / 2.754 | 1.707 / 3.641 | 0.99000 |
|  | Apple RAW | 3.995 / 8.222 | 2.248 / 4.590 | 1.817 / 4.277 | 2.332 / 6.356 | 0.96349 |
|  | Engine + Adobe | 0.761 / 2.340 | 0.209 / 0.569 | 0.395 / 1.381 | 0.503 / 1.823 | 0.99890 |
| 5D IV | Colour | 4.293 / 8.686 | 4.038 / 8.477 | 1.162 / 2.928 | 0.852 / 2.808 | 0.95363 |
|  | Apple RAW | 2.932 / 5.036 | 1.961 / 4.185 | 1.258 / 3.023 | 1.450 / 3.931 | 0.97782 |
|  | Engine + Adobe | 0.541 / 1.386 | 0.275 / 0.623 | 0.293 / 0.843 | 0.244 / 0.952 | 0.99833 |
| GR III 39 | Colour | 2.367 / 3.990 | 1.508 / 2.561 | 1.126 / 2.934 | 0.899 / 2.706 | 0.99113 |
|  | Apple RAW | 3.308 / 6.552 | 1.928 / 3.507 | 1.391 / 3.881 | 1.742 / 5.057 | 0.97894 |
|  | Engine + Adobe | 0.759 / 2.024 | 0.267 / 0.698 | 0.411 / 1.260 | 0.442 / 1.570 | 0.99838 |
| α7 IV | Colour | 4.127 / 6.257 | 3.299 / 5.159 | 1.865 / 3.945 | 0.959 / 2.698 | 0.96932 |
|  | Apple RAW | 3.019 / 7.247 | 0.951 / 2.229 | 1.576 / 4.427 | 1.817 / 5.839 | 0.98887 |
|  | Engine + Adobe | 0.815 / 2.098 | 0.221 / 0.639 | 0.540 / 1.503 | 0.420 / 1.380 | 0.99864 |
| Phone main | Colour | 4.628 / 6.430 | 0.786 / 2.027 | 2.298 / 4.233 | 3.012 / 5.987 | 0.99807 |
|  | Apple RAW | 14.790 / 22.674 | 13.306 / 21.970 | 3.054 / 5.471 | 3.735 / 5.691 | 0.75631 |
|  | Engine + Adobe | 0.160 / 0.361 | 0.059 / 0.136 | 0.058 / 0.135 | 0.116 / 0.290 | 0.99997 |
| Phone ultra wide | Colour | 2.742 / 5.133 | 0.602 / 1.664 | 0.957 / 3.115 | 2.134 / 3.959 | 0.99875 |
|  | Apple RAW | 3.858 / 5.873 | 1.087 / 3.245 | 0.957 / 3.301 | 3.173 / 4.776 | 0.99402 |
|  | Engine + Adobe | 0.140 / 0.256 | 0.076 / 0.148 | 0.072 / 0.128 | 0.104 / 0.201 | 0.99997 |
| Phone telephoto | Colour | 4.212 / 5.867 | 1.196 / 2.003 | 1.512 / 3.807 | 3.473 / 5.107 | 0.99357 |
|  | Apple RAW | 5.264 / 9.492 | 2.766 / 7.160 | 1.914 / 6.955 | 3.265 / 5.441 | 0.96604 |
|  | Engine + Adobe | 0.135 / 0.324 | 0.034 / 0.085 | 0.068 / 0.154 | 0.096 / 0.318 | 0.99998 |
| R6 III | Apple RAW | 3.148 / 6.372 | 2.219 / 5.376 | 1.553 / 4.038 | 0.844 / 1.999 | 0.96660 |
|  | Engine + Adobe | 0.457 / 1.066 | 0.082 / 0.237 | 0.322 / 0.809 | 0.246 / 0.699 | 0.99978 |
| ZR | Apple RAW | 3.419 / 7.483 | 1.299 / 2.710 | 2.017 / 5.328 | 1.682 / 5.485 | 0.97891 |
|  | Engine + Adobe | 0.906 / 2.173 | 0.385 / 1.320 | 0.469 / 1.501 | 0.463 / 1.462 | 0.99701 |

### Monochrome against Adobe Monochrome

All three outputs are grey. Tone equals ΔE00. Chroma and hue are both 0.000 at the mean and p95 to three decimal places.

| Frame | Monochrome | Apple RAW | Engine + Adobe | Monochrome SSIM | Apple SSIM | Engine + Adobe SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Q3 B | 0.981 / 2.337 | 1.661 / 5.517 | 0.532 / 1.826 | 0.99389 | 0.96829 | 0.99635 |
| Q3 C | 1.123 / 2.532 | 2.476 / 7.380 | 0.423 / 1.333 | 0.99277 | 0.95595 | 0.99767 |
| GR III 3115 | 1.972 / 4.951 | 2.718 / 4.395 | 0.385 / 1.036 | 0.98599 | 0.95696 | 0.99687 |
| 5D IV | 2.995 / 5.992 | 2.945 / 5.539 | 0.356 / 0.801 | 0.96856 | 0.95758 | 0.99772 |
| GR III 39 | 2.308 / 3.636 | 2.686 / 4.735 | 0.325 / 0.877 | 0.98311 | 0.96086 | 0.99748 |
| α7 IV | 5.862 / 12.081 | 2.264 / 4.752 | 0.520 / 1.247 | 0.89057 | 0.96750 | 0.99646 |
| Phone main | 3.312 / 6.814 | 11.221 / 21.517 | 0.563 / 1.136 | 0.97644 | 0.78900 | 0.99845 |
| Phone ultra wide | 3.427 / 5.650 | 2.817 / 5.043 | 0.435 / 0.761 | 0.96317 | 0.96733 | 0.99896 |
| Phone telephoto | 2.567 / 4.207 | 4.702 / 9.295 | 0.441 / 0.854 | 0.97319 | 0.92549 | 0.99837 |
| R6 III | n/a | 2.184 / 5.101 | 0.355 / 1.176 | n/a | 0.96710 | 0.99820 |
| ZR | n/a | 1.916 / 3.622 | 0.379 / 1.049 | n/a | 0.96054 | 0.99736 |
