# Camera calibration without external profiles

**No tested camera meets the Lightroom gate.** Colour reduced the mean absolute hue term against Apple RAW on all nine paired frames. Mean ΔE00 improved on both Q3 frames and the iPhone main camera only. The 5D IV and α7 IV had small hue errors (0.805 and 0.848) but large lightness errors (6.513 and 6.658). Verify exposure and the shared tone curve before adding hue corrections. The R6 III and ZR need chart shots first.

This is an offline prototype. The app’s defaults are unchanged. The experiment asks whether sensor calibration and one common tone curve suffice to reproduce the colour of a controlled Lightroom export. A difference from Adobe Color measures agreement with that treatment. A physical chart is needed to measure accuracy.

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

Call `sg_raw_prepare`, optionally `sg_raw_reduce`, then `sg_raw_profile` with the returned dimensions and an opaque ProPhoto RGBA16 destination. Release each handle with `sg_raw_release`. The three selections use the same camera samples, As Shot at 0 EV, the recorded baseline (zero when absent), the existing matrix, gain, tone and encoding stages, and no fitted response, shoulder, grey mixer or local contrast. The existing decoder, demosaic and geometry choices remain in force. A missing calibration returns an error.

- `SG_NEUTRAL` uses an identity response. This diagnostic isolates the camera transform and baseline.
- `SG_COLOUR` is **Colour**. For linear input x in [0, 1], use 2x/(1+x) times 65x/(64x+1). The first factor lifts midtones with a shoulder towards white. The second softens the lift near black. Both fix white. The existing tone stage maps the channel extrema and interpolates the middle channel.
- `SG_MONOCHROME` is **Monochrome**. Use the same curve and project the result onto linear ProPhoto Y before encoding. No colour-specific weights are fitted.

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

## Public frame comparisons

The target is Lightroom Classic 16.1 build 202612111216, process 15.4, controlled Adobe Color, As Shot at 0 EV with detail and optional corrections off. No untouched imports or Develop edits enter the results. All eleven originals were previously inspected. No frame was used to fit the profiles. Each column uses the same source and crop. The only change between Neutral and Colour is the curve. Monochrome additionally removes colour.

Apple RAW is the current app’s RenderPairs TIFF export with the same zero-control request used in the [reference procedure](reference-rendering.md). It cannot apply Adobe Color. All eleven reported CameraProfile, ProcessVersion and AutoLateralCA unsupported, plus LensProfileEnable except on the α7 IV and R6 III. Only the comparison output colour space comes from the reference TIFF. The two cameras without a verified calibration get an Apple comparison only. No conclusions about other modes, iPhone mosaic files or independent shoots follow from this sample.

The full-resolution measurements use every pixel, D50 Lab from ProPhoto RGB16 and population SSIM on linear Y in disjoint 8 × 8 windows. The gate requires mean ΔE00 below 1, p95 below 3 and SSIM above 0.99 on the same frame. L, C and H denote the mean absolute weighted lightness, chroma and hue terms of CIEDE2000. The total includes the rotation interaction. The terms do not add. Cast is the length of the mean signed a*, b* difference on near-neutral reference pixels with C* ≤ 5 and L* from 20 to 80. This white balance proxy can include a profile tint. A grey target would distinguish the two.

All 11 Adobe Color and nine Adobe Monochrome reference pairs repeated exactly. All 423 registration tiles across 47 comparisons gave reliable zero displacement. No attempted comparison was dropped. None passed, including the 11 Apple controls. No alternate compression modes or unlisted frames were sampled. The R6 III and ZR lacked both an identified in-file XYZ transform and independently licensed measurements in the checked dataset. Substituting a related camera would invalidate the test.

Lightness is the largest mean component of Colour on eight of nine frames. Chroma leads on the ultra wide. The three phone modules have grey offsets of 2.36–4.49 Lab units, compared with 0.09–0.38 on the other six frames. Check the phone modules separately before sharing a white balance policy. All these comparisons include demosaicing, tone and detail differences. They do not isolate the matrix alone.

Public RAW SHA-256 prefixes in table order identify the frames. Q3 B and C use ISO 250 and 500. GR III 3115 and 39 are the raw.pixls.us and Photography Blog controls at ISO 100. The 5D IV and α7 IV use raw.pixls.us 983 and 6932. The three rear modules come from one [Prophotos review](https://www.prophotos.ru/reviews/25128-test-iphone-18-pro-zachem-ayfonu-diafragma). The R6 III and ZR are ISO 100.

| Camera | First | Second | Third |
|---|---|---|---|
| Q3 | 9f9739b4c40f | bc1a83427235 | |
| GR III | 05513ee72f7c | c23de063ddc2 | |
| 5D IV | 02b23f9cc6dc | | |
| α7 IV | 73c79fd9fbd7 | | |
| iPhone 18 Pro | 5d8aa7136cc0 | 987720cbb329 | 6630342b2c44 |
| R6 III | e491e4bb9609 | | |
| ZR | 362448d8551a | | |

### Colour beside Apple RAW

| Frame | Apple mean | Colour mean | Apple p95 | Colour p95 | Apple SSIM | Colour SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Q3 B | 5.083 | 4.568 | 11.691 | 8.256 | 0.97675 | 0.91849 |
| Q3 C | 6.258 | 5.937 | 12.339 | 11.246 | 0.95818 | 0.91560 |
| GR III 3115 | 3.995 | 4.468 | 8.222 | 8.308 | 0.96349 | 0.94418 |
| GR III 39 | 3.308 | 4.090 | 6.552 | 7.479 | 0.97894 | 0.94374 |
| 5D IV | 2.932 | 6.905 | 5.036 | 13.570 | 0.97782 | 0.91756 |
| α7 IV | 3.019 | 7.042 | 7.247 | 12.656 | 0.98887 | 0.85549 |
| Phone main | 14.790 | 8.630 | 22.674 | 10.715 | 0.75631 | 0.93119 |
| Phone ultra wide | 3.858 | 6.263 | 5.873 | 9.580 | 0.99402 | 0.96864 |
| Phone telephoto | 5.264 | 5.780 | 9.492 | 8.761 | 0.96604 | 0.94218 |
| R6 III | 3.148 | n/a | 6.372 | n/a | 0.96660 | n/a |
| ZR | 3.419 | n/a | 7.483 | n/a | 0.97891 | n/a |

Mean absolute components and grey cast against Adobe Color. The columns follow the same order.

| Frame | Apple L | Colour L | Apple C | Colour C | Apple H | Colour H | Apple cast | Colour cast |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Q3 B | 1.526 | 3.276 | 2.819 | 1.888 | 3.102 | 1.329 | 0.460 | 0.379 |
| Q3 C | 2.384 | 4.487 | 3.295 | 2.424 | 3.952 | 2.150 | 0.154 | 0.313 |
| GR III 3115 | 2.248 | 3.437 | 1.817 | 1.607 | 2.332 | 1.600 | 0.796 | 0.347 |
| GR III 39 | 1.928 | 3.627 | 1.391 | 1.069 | 1.742 | 0.815 | 1.163 | 0.092 |
| 5D IV | 1.961 | 6.513 | 1.258 | 1.025 | 1.450 | 0.805 | 0.345 | 0.302 |
| α7 IV | 0.951 | 6.658 | 1.576 | 1.178 | 1.817 | 0.848 | 1.228 | 0.231 |
| Phone main | 13.306 | 5.374 | 3.054 | 4.448 | 3.735 | 2.822 | 4.741 | 4.250 |
| Phone ultra wide | 1.087 | 2.803 | 0.957 | 3.776 | 3.173 | 1.971 | 3.083 | 2.357 |
| Phone telephoto | 2.766 | 3.316 | 1.914 | 2.960 | 3.265 | 3.008 | 6.897 | 4.490 |
| R6 III | 2.219 | n/a | 1.553 | n/a | 0.844 | n/a | 0.453 | n/a |
| ZR | 1.299 | n/a | 2.017 | n/a | 1.682 | n/a | 0.228 | n/a |

### Neutral diagnostic against Adobe Color

| Frame | Mean | p95 | SSIM | L | C | H | Cast |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Q3 B | 7.240 | 17.023 | 0.82854 | 5.675 | 2.827 | 1.204 | 0.335 |
| Q3 C | 10.103 | 19.481 | 0.78924 | 8.678 | 3.612 | 1.973 | 0.478 |
| GR III 3115 | 8.551 | 17.863 | 0.82847 | 7.473 | 2.764 | 1.460 | 0.406 |
| GR III 39 | 9.587 | 17.226 | 0.78299 | 9.143 | 1.653 | 0.743 | 0.416 |
| 5D IV | 12.255 | 22.878 | 0.76955 | 11.698 | 2.035 | 0.746 | 0.238 |
| α7 IV | 13.529 | 23.034 | 0.63439 | 12.658 | 3.271 | 0.775 | 0.293 |
| Phone main | 15.407 | 19.994 | 0.73899 | 13.227 | 5.379 | 2.743 | 3.831 |
| Phone ultra wide | 11.313 | 18.684 | 0.84078 | 8.413 | 5.458 | 1.858 | 2.101 |
| Phone telephoto | 10.314 | 18.007 | 0.81469 | 7.986 | 4.499 | 2.690 | 3.939 |

### Monochrome against Adobe Color

Removing all chroma makes the hue term zero by definition. The grey residual measures colour left in the reference. It cannot diagnose white balance in the grey output.

| Frame | Mean | p95 | SSIM | L | C | H | Grey residual |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Q3 B | 8.906 | 18.557 | 0.91849 | 3.276 | 7.839 | 0.000 | 0.377 |
| Q3 C | 12.202 | 20.277 | 0.91560 | 4.487 | 10.953 | 0.000 | 0.957 |
| GR III 3115 | 10.943 | 18.942 | 0.94418 | 3.437 | 10.040 | 0.000 | 0.906 |
| GR III 39 | 8.224 | 21.038 | 0.94374 | 3.627 | 6.981 | 0.000 | 1.645 |
| 5D IV | 11.454 | 23.834 | 0.91756 | 6.513 | 8.017 | 0.000 | 0.042 |
| α7 IV | 15.841 | 25.714 | 0.85549 | 6.658 | 13.507 | 0.000 | 0.797 |
| Phone main | 15.605 | 22.213 | 0.93119 | 5.374 | 14.068 | 0.000 | 2.702 |
| Phone ultra wide | 15.694 | 21.161 | 0.96864 | 2.803 | 14.999 | 0.000 | 2.102 |
| Phone telephoto | 11.691 | 16.745 | 0.94218 | 3.316 | 10.648 | 0.000 | 1.262 |

### Monochrome against Adobe Monochrome

For this additional comparison both images are grey. Only lightness contributes to ΔE00.

| Frame | Mean | p95 | SSIM |
| --- | ---: | ---: | ---: |
| Q3 B | 3.706 | 8.900 | 0.89891 |
| Q3 C | 4.923 | 9.216 | 0.89646 |
| GR III 3115 | 3.549 | 7.162 | 0.92433 |
| GR III 39 | 4.403 | 8.026 | 0.91496 |
| 5D IV | 5.923 | 12.986 | 0.92430 |
| α7 IV | 7.708 | 15.338 | 0.80097 |
| Phone main | 4.555 | 9.358 | 0.92336 |
| Phone ultra wide | 3.865 | 8.321 | 0.94102 |
| Phone telephoto | 4.303 | 8.111 | 0.89810 |
