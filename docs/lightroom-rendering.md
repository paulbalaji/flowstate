# Measuring Lightroom rendering

Start with two separate questions. Do reset RAWs have the same colour and brightness? Given each engine’s own reset render, does one slider change the picture by the same amount? A difference in the camera profile can otherwise look like a failure in every preset.

[The local comparison tool](#compare-with-lightroom-locally) measures decoded JPEGs and [lossless tone controls](#lossless-tone-controls). See [processing evidence](processing-evidence.md) for the papers, SDK code and independent experiments behind the tests. Keep all source files, external presets, photos, paths and measured camera parameters local.

See the [camera profile probe, lens checks and synthetic RAW measurements](raw-profiles.md).

Use the [baseline audit and capture protocol](reference-rendering.md) and [reference checklist](reference-rendering.md#references-for-every-rendering-loop) first. Keep ProPhoto D50 scores separate from the earlier sRGB diagnostics below.

## Compare with Lightroom locally

For a controlled run, use a single preset on reset RAWs and export uncropped full-size sRGB JPEGs with matching filename stems and an sRGB profile. Turn off output sharpening and watermarks. Keep the preset separate so JPEGs can omit Camera Raw metadata. Use unique stems across the RAW directory. The script cannot detect per-photo overrides in stripped JPEGs.

```sh
python3 -m venv .build/metrics-env
.build/metrics-env/bin/python -m pip install 'numpy>=2,<3' 'Pillow>=11.1,<13' 'tifffile>=2024.1'
.build/metrics-env/bin/python Scripts/compare.py RAW Lightroom --preset Preset.xmp
.build/metrics-env/bin/python Scripts/compare.py RAW Lightroom --sidecars Settings
.build/metrics-env/bin/python Scripts/compare.py RAW StagedJPEGs --sidecars StagedXMP --stages
```

For individual edits, mirror the JPEG folder tree in a separate XMP folder. Pair `Frame.jpg` with `Frame.xmp` and a unique RAW stem or an explicit `RawFileName`. For [six matched stages](#matched-stage-exports), supply both trees with `--stages`. The report distinguishes requested and applied profile fields from the built-in flowstate profile. Adobe camera and creative profiles remain unsupported.

Omit both `--preset` and `--sidecars` for existing Lightroom JPEGs containing the original RAW filename and Develop XMP. The script applies mapped settings to each RAW through the app’s export path at JPEG quality 92. A temporary catalogue, extracted packets and renders are deleted on normal exit. Keep the report local. It includes camera models and unmapped field names.

For the same embedded references, add `--neutral` to measure the default RAW rendering or `--project Projects/Shoot.flowstate` to render saved edits directly. The project run uses the reference metadata for pairing. It checks the stored RAW digest at delivery, disambiguates colour and monochrome versions when possible, and skips ambiguous versions. One version per original enters the colour score. The report counts cropped dimensions separately, including one-pixel discrepancies. This tests output size only.

Full-size RGB agreement and mean absolute error use decoded pixels. At a 512 px long edge the script also measures D65 CIEDE2000 and block luminance SSIM. Each frame has equal weight. Check exclusions and alignment before interpreting results. Matching dimensions alone cannot rule out different lens corrections, and JPEG encoding can affect every score.

By default the last quarter of distinct uncropped sources per camera by capture time (path order for ties) is reported separately. To reserve an independent session and lighting condition, pass `--validation holdout.txt` with one unique RAW filename including extension per line. Keep this file private. When model metadata is absent, the report groups by RAW extension. No global colour correction is fitted or applied. Run synthetic checks with `.build/metrics-env/bin/python Scripts/run_tests.py`.

The [camera renderers](raw-profiles.md), [reference capture](reference-rendering.md) and [app scoreboard](reference-rendering.md#score-what-the-app-exports) have their own commands.

### Lens correction in the app

When an imported preset disables lens correction, flowstate keeps correction on where supported for mandatory DNG warps and Nikon ZR NEFs that explicitly require distortion correction. You can still override this manually. The saved switch stays unchanged. On [tested 60 MP Leica Q3 DNG and lossless Nikon ZR NEF layouts](reference-rendering.md#embedded-lens-correction-in-the-app), the app now reads the file’s distortion and colour-channel corrections and applies them once to the uncorrected Apple decode. Other layouts keep the system correction. An older preview stays available offline and refreshes from the original on reconnection. Manual lens distortion and falloff use the original image centre before an imported crop.

## Matched stage exports

Export the same uncropped RAW once per row. Keep orientation, lens settings, dimensions and output space fixed. Save the recipe separately at each step. For example, use `StagedJPEGs/profile/Frame.jpg` and `StagedXMP/profile/Frame.xmp`. Both trees need all six folders. Use full-size, tagged sRGB images with no Develop metadata.

| Folder | Add to the previous stage |
| --- | --- |
| `decode` | Reset rendering with fixed lens correction |
| `profile` | Camera or creative profile and treatment |
| `wb` | White balance and tint |
| `tone` | Exposure, tonal controls and curves |
| `colour` | Mixer, grading, calibration and saturation |
| `mapped` | Remaining mapped controls |

Use one version per RAW per stage. The tool compares earlier controls as text, so keep numeric formatting consistent. It reports exclusions and scores only the sources that pass all six stages. The alignment screen detects gross shifts and cannot rule out local warping. Check profiles first. An unsupported profile can leave the rendering unchanged even if a separate monochrome hint takes effect.

The `profile_vs_decode` count compares flowstate’s JPEG bytes directly for profile requests that pass the first two stages, even if a later stage fails. A change can come from treatment alone. Check the applied fields before attributing it to a profile.

Read per-camera full-size channel error and preview ΔE00 together. A negative change means the mismatch shrank relative to the preceding stage. Comparing every step to the same finished photograph cannot isolate which operation caused an error. Do not fit a global colour correction to these results. Reserve a separate session and a new light for independent validation.

### Reserve a validation shoot

Before comparing renders, put all RAW filenames for the held-out session and lighting condition into one UTF-8 file. Include extensions, omit directories and keep all views of each scene together across cameras. Run `Scripts/compare.py` with `--validation holdout.txt`. Every entry must identify a unique file with a matching baseline pair. Unlisted sources are assigned to the training group. The report gives the number reserved and the number scored after exclusions. A run with no surviving validation frames fails.

For each group and camera, `native_mae_rgb_8bit` gives mean absolute error in red, green and blue codes. `native_exact_rgb_fraction` counts pixels matching in all three channels. `native_highlight_fraction` measures the share with at least one channel at 255 in each delivered JPEG. It cannot establish sensor clipping. Each frame has equal weight.

## Test in this order

1. **Establish a repeatable reference.** Start with a neutral ramp, a colour target and a textured edge. Freeze the RAW, Lightroom build, process version, profile, white balance, output space, dimensions, sharpening, noise settings and lens geometry. Export the reset control twice, at the beginning and end of the batch. If they differ, quarantine the run. Save the recipe separately from the clean image. The [Swift/Metal developer’s report on LightCraft](https://github.com/storytold/lightcraft/issues/146#issuecomment-6083631037) describes repeatable state differences and 16-bit sRGB TIFF measurements on one Sony A7CR. Treat its results as hypotheses for other cameras.
2. **Separate profile and white balance.** Compare as-shot and fixed white balance before fitting tone. Use two illuminants and a midpoint in reciprocal temperature. Measure the neutral axis and saturated patches separately. [Adobe’s DNG and Profiles resources](https://helpx.adobe.com/camera-raw/desktop/dng-and-file-formats/digital-negative.html) and the [reference SDK’s colour transform](https://android.googlesource.com/platform/external/dng_sdk/+/e26fa7d/source/dng_color_spec.cpp#232) show why two-illuminant camera matrices matter. [RawTherapee’s profile guide](https://rawpedia.pixls.us/color_management/) distinguishes matrix corrections, HueSatMap, LookTable, baseline exposure and tone curve. Record what the platform decoder has already applied before adding any of these stages.
3. **Isolate exposure and tone.** Use a third-stop wedge as in [RawDigger’s controlled experiment](https://www.rawdigger.com/node/354). Sweep exposure by −2, −1, 0, +1 and +2 EV. Compare gain before and after the base curve. For each unclipped step measure the residual in stops on linear luminance and report black and white clipping separately. Follow with hue wedges. In the [SDK reference renderer](https://android.googlesource.com/platform/external/dng_sdk/+/e26fa7d/source/dng_render.cpp#1070) profile corrections, the exposure ramp, look and tone are distinct operations. Its [RGB tone operator](https://android.googlesource.com/platform/external/dng_sdk/+/e26fa7d/source/dng_reference.cpp#1728) preserves the middle channel’s relative position between the two extremes. Compare this behaviour with three independent curves, excluding neutral pixels where that ratio is undefined. This reference code predates current Lightroom and cannot establish its processing order.
4. **Distinguish global, scene-dependent and local adjustments.** Place the same bright patch in two different surrounds. First rearrange the same pixels while keeping the histogram identical. Then vary the fraction of the image in shadow. A change in the first test suggests a spatial effect. A change only in the second suggests dependence on image statistics. Measure the difference from reset for Highlights and Shadows separately. Repeat at full and quarter resolution. Report halo width, edge overshoot and texture contrast. [Paris, Hasinoff and Kautz](https://people.csail.mit.edu/sparis/publi/2011/siggraph/) describe multiscale edge-aware processing. [MIT’s Halide slides](https://people.csail.mit.edu/fredo/tmp/Halide-5min.pdf#page=18) describe a Camera Raw and Lightroom prototype. [darktable’s implementation notes](https://www.darktable.org/2017/11/local-laplacian-pyramids/) explain scale dependence and aliasing. None identifies the exact algorithm in a current slider.
5. **Separate sensor recovery from display compression.** Reproduce [RapidRAW’s synthetic clipped-sun test](https://www.getrapidraw.com/docs/technical/raw-processing) with one, two and three clipped channels. Compare hue and luminance against the known unclipped scene. Keep AI Denoise off for these runs. [Adobe’s Denoise article](https://blog.adobe.com/en/publish/2023/04/18/denoise-demystified) describes a joint demosaicing and denoising model, which deserves its own test.

## Implementation references

- [LightCraft](https://github.com/storytold/lightcraft) describes a scene-referred Rust pipeline and separate treatment of RAW and rendered input. Test the same neutral correction on both input classes.
- [Redlamp](https://github.com/pdcgomes/redlamp) describes an Apple GPU pipeline with LibRaw for unpacking. Before changing flowstate’s decoder, compare matched inputs for colour, detail, cold decode time and peak memory.
- [Bastian Bechtold’s GPU editor diary](https://discuss.pixls.us/t/a-port-of-darktable-to-the-gpu-a-dev-diary/48074) describes texture precision and readback. Compare the sampler, preview and export at the same source coordinates after accounting for crop and the display transform.
- [Michael Ahlén’s FocusRAW build diary](https://www.michaelahlen.com/writing/i-sold-my-adobe-shares-now-i-m-building-my-own-lightroom) covers verified offload. His [denoise follow-up](https://www.michaelahlen.com/writing/i-may-actually-replace-lightroom-so-now-i-m-building-my-own-ai-denoise) separates preparing a correction from adjusting its strength. Benchmark first use, warm changes and cancellation independently.

Use public implementations to design comparisons. These notes import no third-party code, profiles, models or images.

## Decide whether a change transfers

Measure decoded pixels at full resolution with a lossless path on each side. Saving an 8-bit buffer as a 16-bit TIFF cannot recover precision. Keep the existing JPEG path for delivery checks. Report sample count, exclusions, channel errors, clipping, neutral and skin patch colour differences, and edge behaviour per camera. Freeze a split by scene, body and lighting before fitting. Compare a new candidate with the unchanged renderer on the same inputs. Reject changes that improve only the fitted scene or hide a large regression on one camera.

## Lossless tone controls

Use the [comparison environment](#compare-with-lightroom-locally) and a new directory. Generate these files with the same Python environment you will use to compare them. The runner checks their bytes and renders freshly generated copies.

```sh
mkdir -p .build/tone/refs
python=.build/metrics-env/bin/python
"$python" Scripts/synthetic_dng.py .build/tone/Chart.dng
"$python" Scripts/synthetic_dng.py .build/tone/Left.dng --surround left-dark
"$python" Scripts/synthetic_dng.py .build/tone/Right.dng --surround right-dark
```

Use a disposable Lightroom catalogue with automatic XMP writing off. Set process version 15.4, Embedded profile, no creative profile and As Shot WB. Reset the six tone controls to zero. Turn off sharpening, noise reduction, automatic chromatic aberration and lens correction. Keep the original framing and all other adjustments fixed. Record the settings read back from Lightroom separately. The comparison cannot verify slider positions from stripped TIFFs.

For each row, start from that reset and export all three images to the named folder under `refs`. Use the original stems, for example `refs/start/Chart.tif`. Export uncompressed, full-size 16-bit sRGB TIFFs with the ICC profile, copyright only, no Develop XMP, output sharpening, watermark or post-processing.

| Folder | Single change |
| --- | --- |
| start | Reset |
| plus | Exposure +1 EV |
| minus | Exposure −1 EV |
| highlights | Highlights −50 |
| shadows | Shadows +50 |
| contrast | Contrast +50 |
| whites | Whites −50 |
| blacks | Blacks +50 |
| end | Reset again |

```sh
"$python" Scripts/compare.py .build/tone .build/tone/refs --tone-sweep > .build/tone/report.json
```

The runner generates separate XMP controls and compares 24 pairs, reserving three more for exact reset checks. It checks dimensions, chart identity, orientation, depth, colour space and gross translation. It rejects the batch if either renderer changes any reset pixel. Review `unsupported` before interpreting differences. The app still uses the system profile and processing defaults. The diagnostic TIFF path renders directly to RGBA16 and bypasses JPEG compression.

`native` measures log₂ luminance differences. `change` subtracts the same difference at reset. Stop metrics exclude any channel at either rail and linear luminance below 0.001 in the relevant images. The report includes counts, D65 Lab residuals, patch centres and a horizontal edge profile. `gain` tests two simple exposure models against each renderer’s own ramp.

### Exposure and local tone findings

The `exposure_order` trial compares the production RAW decoder (`decoder`) to the previous post-decode exposure step (`late`) on the Chart reset, ±1 EV and final reset. It requires identical reset pixels and compares both methods on the same usable pixels of the 1,916,928-pixel chart. A macOS 27.3 run measured the following mean absolute errors in the change from reset.

| Exposure | Late gain (stops) | Decoder (stops) | Common pixels |
| --- | ---: | ---: | ---: |
| +1 EV | 0.300 | 0.075 | 286,733 |
| −1 EV | 0.422 | 0.100 | 650,989 |

Clipping still differed. At −1 EV both flowstate variants had zero channels at the white rail while Lightroom retained clipped whites. The real-camera checks below determined which path to use in the editor and exporter.

Left and Right have identical RAW histograms. At the 5% patch, both Lightroom reset renders had linear luminance 0.0722. Shadows +50 gave 0.3747 on black and 0.2256 on white. flowstate went from 0.0644 to 0.0926 in both cases. A global curve alone cannot reproduce this difference. See [processing evidence](processing-evidence.md) and [the validation issue](https://github.com/paulbalaji/flowstate/issues/40).

## Real-camera exposure

For each uniquely named RAW, export Lightroom references to `start`, `plus`, `minus`, `plus2`, `minus2` and `end` beneath a reference directory. Use the original stem with a lowercase `.tif`. The two resets bracket +1, −1, +2 and −2 EV. Use the lossless settings above except for Adobe Standard with Adobe Color, As Shot and lens profile correction enabled. Verify settings independently. The comparison lists unsupported fields, including camera and creative profiles. Keep separate camera or profile groups for incompatible controls.

```sh
.build/metrics-env/bin/python Scripts/exposure_sweep.py RAW Refs > .build/exposure.json
```

Each source uses a temporary catalogue and twelve full-resolution renders. The anonymous source index follows case-insensitive filename order. Check rejected rows before comparing scores. The script rejects changed resets, dimension differences and failed translation checks. It does not correct local lens distortion or prove exact registration. `change_mae_stops` uses the same unclipped pixels across both exposure paths and both resets. `all_change_mae_stops` also counts clipped and dark pixels, flooring linear Y at 0.001 before taking logarithms. Per-channel disagreement counts include both missing and additional clipped samples.

On macOS 27.3 four of eight public camera samples passed. The α7 IV and α7R V failed the Lightroom reset check twice. The α7 III at −2 EV and α7R VI at reset failed registration screening. The α7 V, α7R III, α7R IV and ZR lossless NEF passed, one scene each. All 16 accepted adjustments reduced both the common-mask error and the all-pixel error. These means give each image and exposure equal weight.

| Measure | Late gain | Decoder |
| --- | ---: | ---: |
| All-pixel change MAE (stops) | 0.5387 | 0.2755 |
| Common-mask change MAE (stops) | 0.677 | 0.320 |
| Mean absolute L* difference | 7.05 | 4.33 |
| Disagreeing black or white rail events per 100 RGB channel samples | 20.95 | 8.23 |

A separate colour check sampled every eighth pixel on both axes starting at (4, 4). Across 9,970,104 samples, mean ΔE00 fell from 6.72 to 4.55. On 1,957,536 reference neutrals (C* ≤ 5 and L* from 10 to 90), mean distance in the a*b* plane rose from 2.21 to 2.28. These means weight each sampled pixel equally. The change improves overall exposure response while leaving a measurable neutral colour error.

This tests exposure placement on individual scenes. Other cameras, lighting, mixed edits and full profile reproduction need separate checks. Re-export a sample before delivering a project developed with an earlier build. Exposure values in saved edits are unchanged.

## Local tone experiment

The first luminance prototype and its script are gone. Highlights and Shadows now use `Zig/local_tone_pyramid.zig`. These are the prototype’s results.

On the same ZR scene, Shadows +50 reduced native mean absolute linear Y error from 0.03954 to 0.03314. Highlights −50 improved the change from reset but increased native error from 0.02825 to 0.03312. [Edge behaviour and colour validation](https://github.com/paulbalaji/flowstate/issues/110) remain open.

The [spread experiment](reference-rendering.md#checking-the-transitions-on-14-more-photos) improved all 16 Canon Highlights and Shadows edits at ±50. Mean change error fell from 1.695 to 1.179 ΔE00 on the 5D Mark IV and from 1.560 to 1.035 on the R6 Mark III. These two cameras accounted for 93% of the net gain across seven cameras. The Q3, α7 IV and ZR lost ground. We dropped the spread estimate. Check exposure and camera profile placement on the Canons before changing the shared transitions again.

## Develop effect strength

Each pair below is **flowstate / Lightroom Classic 16.1**. The three columns follow the settings in order, increasing in magnitude on each side of zero. All 24 manual controls listed here are in the shared Develop settings and preset reader. This measures the processing, not availability in the app's panels. It excludes automatic lens profiles, AI Denoise and masking tools. Style 1 is Highlight Priority, 2 Colour Priority and 3 Paint Overlay. Lightroom's RAW defaults for sharpening and colour noise reduction differ from the zero settings used to isolate changes. No import defaults changed.

A strength pass counts each photo and setting separately. At least two thirds must fall within 15% of Classic and none may differ by more than 50%. The measured property must follow Classic’s direction between settings. These are tuning results on previously inspected inputs. They do not establish a pixel match or performance on independent photos.

The Dehaze figures below describe `08648c5`. On six other photos, eight of 16 positive settings differed from Classic by more than half. On the GR III façade and Q3 trees, the adjustment darkened the photo even where Classic found little haze. Positive Dehaze now uses the earlier response to the local dark channel and fades the correction near white. It also reduces the correction on the dark side of a bright surround when the gap to the dark channel exceeds the local spread. Negative settings discount the contribution of colour to that gap.

The table gives the number of settings within 15% on each photo. A dash means the option was not measured on that photo. The last two columns give the lowest and highest ratio of flowstate to Classic. The 5D IV and α7 IV night frames also supply the noise Detail and Smoothness references. The second α7 IV frame and GR III supply the sharpening options and luminance Contrast.

| Control | 5D IV | Q3 | ZR | α7 IV night | R6 III | GR III | α7 IV second | Total | Min | Max |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Clarity − | 3/3 | 3/3 | 3/3 | 2/3 | 1/3 | – | – | 12/15 | 0.825 | 1.304 |
| Clarity + | 3/3 | 3/3 | 0/3 | 1/3 | 3/3 | – | – | 10/15 | 0.698 | 1.141 |
| Dehaze − | 3/3 | 3/3 | 1/3 | 3/3 | 3/3 | – | – | 13/15 | 0.845 | 1.112 |
| Dehaze + | 3/3 | 3/3 | 0/3 | 2/3 | 3/3 | – | – | 11/15 | 0.541 | 1.195 |
| Sharpening Amount | 3/3 | 2/3 | 3/3 | 0/3 | 3/3 | – | – | 11/15 | 0.779 | 1.165 |
| Sharpening Radius | – | – | – | – | – | 3/3 | 2/3 | 5/6 | 0.920 | 1.177 |
| Sharpening Detail | – | – | – | – | – | 3/3 | 1/3 | 4/6 | 0.745 | 1.100 |
| Sharpening Masking | – | – | – | – | – | 2/3 | 3/3 | 5/6 | 0.895 | 1.199 |
| Luminance NR | 3/3 | 3/3 | 3/3 | 3/3 | 3/3 | – | – | 15/15 | 0.898 | 1.117 |
| Luminance NR Detail | 3/3 | – | – | 3/3 | – | – | – | 6/6 | 0.885 | 1.030 |
| Luminance NR Contrast | – | – | – | – | – | 3/3 | 3/3 | 6/6 | 1.031 | 1.068 |
| Colour NR | 3/3 | 3/3 | 0/3 | 3/3 | 3/3 | – | – | 12/15 | 0.971 | 1.213 |
| Colour NR Detail | 3/3 | – | – | 3/3 | – | – | – | 6/6 | 0.944 | 1.106 |
| Colour NR Smoothness | 1/3 | – | – | 3/3 | – | – | – | 4/6 | 0.832 | 1.027 |

Positive Clarity used to raise uniform linear grey from 0.5 to 0.661 at +100. The contrast term remained active with zero local detail at every radius. It now uses differences between neighbouring patches to weight contrast around the surrounding brightness. Uniform grey stays unchanged. Positive Clarity improved from 0/15 to 10/15. The ZR field fell short at all three positive Clarity and Dehaze settings in that comparison. Negative Clarity uses a bounded blend. Colour noise reduction follows luminance edges even on low-noise frames.

### Measurement scales

The pairs below give the mean measurements for context. Only the per-photo counts above decide the strength result for the revised effects. Texture, grain and vignette measurements come from the earlier comparison.

| Effect | Option | Classic range (default) | flowstate range (default) | Settings | Property | Low | Middle | High |
| --- | --- | --- | --- | --- | --- | ---: | ---: | ---: |
| Texture | Amount | −100…100 (0) | −100…100 (0) | −25, −50, −100 | RMS | 6.15 / 6.16 | 11.1 / 11.1 | 18.4 / 18.3 |
| Texture | Amount | −100…100 (0) | −100…100 (0) | 25, 50, 100 | RMS | 7.58 / 7.64 | 13.6 / 13.4 | 22.6 / 21.1 |
| Clarity | Amount | −100…100 (0) | −100…100 (0) | −25, −50, −100 | RMS | 10.8 / 10.8 | 18.8 / 20.1 | 30.0 / 34.2 |
| Clarity | Amount | −100…100 (0) | −100…100 (0) | 25, 50, 100 | RMS | 13.5 / 15.5 | 26.9 / 31.0 | 53.8 / 62.1 |
| Dehaze | Amount | −100…100 (0) | −100…100 (0) | −25, −50, −100 | RMS | 55.1 / 56.3 | 117.2 / 119.3 | 254.0 / 260.4 |
| Dehaze | Amount | −100…100 (0) | −100…100 (0) | 25, 50, 100 | RMS | 28.5 / 30.9 | 61.1 / 67.1 | 136.0 / 160.5 |
| Sharpening | Amount | 0…150 (40) | 0…150 (0) | 25, 50, 100 | RMS | 4.98 / 5.68 | 11.7 / 12.3 | 25.3 / 26.7 |
| Sharpening | Radius | 0.5…3 (1) | 0.5…3 (1) | 0.5, 1.5, 3 | band ratio | 0.466 / 0.477 | 0.957 / 0.827 | 1.584 / 1.469 |
| Sharpening | Detail | 0…100 (25) | 0…100 (25) | 0, 50, 100 | fine | 6.31 / 6.48 | 16.0 / 17.1 | 20.8 / 24.1 |
| Sharpening | Masking | 0…100 (0) | 0…100 (0) | 0, 50, 100 | RMS | 21.8 / 21.8 | 19.5 / 19.0 | 7.02 / 7.60 |
| Luminance NR | Luminance | 0…100 (0) | 0…100 (0) | 25, 50, 100 | RMS | 4.77 / 4.65 | 6.17 / 6.35 | 9.24 / 10.00 |
| Luminance NR | Detail | 0…100 (50) | 0…100 (50) | 0, 50, 100 | fine | 7.08 / 7.16 | 6.75 / 7.02 | 5.90 / 6.57 |
| Luminance NR | Contrast | 0…100 (0) | 0…100 (0) | 0, 50, 100 | mid | 2.39 / 2.27 | 2.33 / 2.23 | 2.27 / 2.19 |
| Colour NR | Colour | 0…100 (25) | 0…100 (0) | 25, 50, 100 | colour | 13.1 / 13.0 | 13.7 / 13.5 | 14.0 / 14.0 |
| Colour NR | Detail | 0…100 (50) | 0…100 (50) | 0, 50, 100 | fine colour | 14.9 / 15.5 | 14.7 / 15.4 | 10.3 / 9.60 |
| Colour NR | Smoothness | 0…100 (50) | 0…100 (50) | 0, 50, 100 | broad colour | 9.90 / 9.79 | 10.8 / 10.8 | 11.3 / 11.4 |
| Grain | Amount | 0…100 (0) | 0…100 (0) | 25, 50, 100 | SD | 30.4 / 31.0 | 64.2 / 61.9 | 138.4 / 123.4 |
| Grain | Size | 0…100 (25) | 0…100 (25) | 0, 50, 100 | lag (px) | 0.427 / 0.427 | 0.786 / 0.726 | 1.375 / 1.311 |
| Grain | Roughness | 0…100 (50) | 0…100 (50) | 0, 50, 100 | gradient | 169.0 / 156.2 | 88.2 / 86.1 | 78.3 / 71.7 |
| Post-crop | Amount | −100…100 (0) | −100…100 (0) | −25, −50, −100 | RMS | 73.1 / 73.4 | 135.6 / 139.1 | 201.3 / 208.7 |
| Post-crop | Amount | −100…100 (0) | −100…100 (0) | 25, 50, 100 | RMS | 64.7 / 68.3 | 181.5 / 184.6 | 323.2 / 325.8 |
| Post-crop | Midpoint | 0…100 (50) | 0…100 (50) | 0, 50, 100 | area (%) | 69.1 / 68.3 | 31.9 / 30.6 | 0.630 / 0.588 |
| Post-crop | Roundness | −100…100 (0) | −100…100 (0) | −100, 0, 100 | axis (%) | 1.332 / 1.289 | 12.5 / 12.1 | 17.5 / 16.9 |
| Post-crop | Feather | 0…100 (50) | 0…100 (50) | 0, 50, 100 | width (%) | 3.31 / 3.16 | 59.8 / 59.7 | 53.4 / 52.8 |
| Post-crop | Highlights | 0…100 (0) | 0…100 (0) | 0, 50, 100 | bright | 183.1 / 162.7 | 130.5 / 130.9 | 93.5 / 108.1 |
| Post-crop | Style | 1…3 (1) | 1…3 (1) | 1, 2, 3 | RMS | 143.8 / 142.7 | 143.7 / 142.5 | 169.6 / 169.6 |
| Lens vignette | Amount | −100…100 (0) | −100…100 (0) | −25, −50, −100 | RMS | 16.8 / 17.0 | 35.3 / 35.6 | 76.5 / 77.3 |
| Lens vignette | Amount | −100…100 (0) | −100…100 (0) | 25, 50, 100 | RMS | 17.9 / 18.8 | 40.4 / 42.6 | 99.8 / 104.1 |
| Lens vignette | Midpoint | 0…100 (50) | 0…100 (50) | 0, 50, 100 | area (%) | 42.3 / 42.5 | 5.99 / 6.04 | 2.41 / 2.44 |

Use a matched RGB16 ProPhoto reset, process 15.4, no output sharpening. Apply one adjustment to the reset in Zig and subtract that reset from each result, including Lightroom's. For an option, set its parent to 50 (−50 for vignettes) and leave the other options at their defaults. Sharpening at its maximum of 150 also measured 35.7 / 40.7. The signed vignettes refer to the manual lens correction before framing and the post-crop effect after framing.

* RMS is the root mean square change in square-root linear Y, in thousandths. Masking measures how much of the sharpening survives. The fine band subtracts a Gaussian blur of σ 0.8 px. The mid band subtracts the σ 3 blur from σ 1. Radius shifts energy from fine to mid, measured by the ratio of their RMS values. Noise reduction measures the signal removed. Colour uses the red and blue differences from green in square-root RGB, fine colour subtracts σ 1 and broad colour uses σ 2.
* Grain SD is the standard deviation of the change. Size is the interpolated lag at half correlation across both axes. Roughness uses the RMS difference between adjacent horizontal samples of the change. SD and gradient are in thousandths. Independent seeds rule out using grain placement as an accuracy test.
* On flat grey, area is the fraction of the frame beyond half peak change. Width is the fraction between 10% and 90%. Axis measures mean change through the central 8% horizontal strip relative to peak. Peak is the 99.95th percentile of absolute change. Bright measures mean absolute change above 0.7 in the reset. Style uses a grid of 16 greys.
* Clarity, Dehaze, sharpening Amount and both noise amounts use five public RAWs (5D IV snow, Q3 mist, ZR field, α7 IV night and R6 III leaf). For broad effects sample every `max(1, long_edge // 1152)` pixels on both axes and retain the native edge for filter scaling. Detail measurements use the central 96 × 96 pixels of each of 8 × 6 evenly spaced native 160 × 160 tiles. Noise Detail and Smoothness use snow and night. Texture, sharpening options, noise Contrast and post-crop Highlights use the GR III and α7 IV preset frames. Grain and the remaining vignette tests use synthetic GR III charts.

The five-scene visual check covered +30, +60 and +100 on a face, a backlit tree line, mist, a night street and a blue sky. No conspicuous rim or colour speckling was visible at +30. At +100 Dehaze, very pale mist still shows extra fine contrast. High-frequency RMS in one mist patch reached 1.54 times reset, compared with 5.10 before the adjustment. The plain sky patch stayed below reset. These checks do not establish halo-free output on arbitrary edges.


### Effect strength on twelve reserved photos

The split used file names before measuring, with 24 development photos and 12 reserved photos across the seven cameras. Some came from the same shoots. This was a single comparison against Classic 16.1 at 25, 50 and 100 in each supported direction, with all 36 pairs of reset exports identical. The same RMS and detail tiles apply here. For broad effects, render at native size **before** sampling the output grid. Sampling first dropped the estimated dark channel on the Q3 trees from 0.140 to 0.116. It missed part of the excess darkening.

The target for this comparison was at least 80% of settings within 25%, with none beyond 50%. Dehaze rose from 54/72 at `44a09d8` to 58/72, with three misses beyond half reduced to zero. Positive settings held at 30/36. Negative settings rose from 24/36 to 28/36. The ZR lost one setting, the Q3 gained two and the α7 IV gained three. On the development photo of Q3 trees, +100 dropped from 1.69 to 1.26 times Classic’s change.

Clarity reached 56/72, including a ZR night frame at 0.44 times Classic at +100. Texture reached 72/72, Luminance 35/36 and Colour noise reduction 32/36. All measured series increased in strength. This measures one adjustment at a time. It does not establish a match for combined presets.

### Raising Exposure on finished pictures

For JPEG, HEIC, PNG and TIFF, positive Exposure maps the darkest and brightest channels through the same curve. The middle channel keeps its relative position. Both ends stay fixed so later adjustments can still reach the bright sky. Auto inverts this curve for the metered light level. Match Total Exposures still transfers the difference in capture stops. RAW exposure and negative settings are unchanged.

Fit the response on a linear grey wedge. Check it on colour ramps and six public JPEGs with bright skies. Use the Lightroom Classic 16.1 reset twice, then raise Exposure by 0.33, 0.68, 1 and 2 stops, alone and with both Whites and Highlights at −30. Feed the same unedited ProPhoto RGB16 pixels to the finished picture path. A colour pass requires mean ΔE00 below 1, p95 below 3 and linear Y SSIM above 0.99. Also compare the share of pixels with **all** channels at least 250 in sRGB8, allowing 20% relative error. Count each setting separately.

| Photos and edits before the Whites change | Colour | Near white | Both |
|---|---:|---:|---:|
| Wedges and sky JPEGs, Exposure | 32/32 | 29/32 | 29/32 |
| Same, plus Whites and Highlights | 25/32 | 20/32 | 15/32 |
| Six further JPEGs, Exposure +0.5, +1 and +2 | 18/18 | 17/18 | 17/18 |

The 14 reset pairs matched exactly. On the six further JPEGs the one miss had 39 near-white pixels against 32 out of 425,600. The previous straight gain missed all 18 comparisons. Combined adjustments remain less reliable, especially on coloured highlights. These checks isolate the adjustment from file decoding and JPEG compression.

### Whites on finished pictures

The preview and export use the same table for Whites. The response for a finished picture comes from the grey wedge. RAW keeps its existing response even when the camera profile has no point curve.

Check the fit on both wedges and three of the sky JPEGs, then freeze it for six further JPEGs. Test Whites and Highlights separately at ±30, then raise Exposure by 0.68 and 2 stops with either or both sliders at −30. All 11 reset pairs matched. Counts below require both marks from the Exposure check.

| Six further JPEGs | Before | After |
|---|---:|---:|
| Whites, with and without Exposure | 4/24 | 17/24 |
| Highlights, with and without Exposure | 14/24 | 14/24 |
| Both sliders with Exposure | 2/12 | 8/12 |
| All settings | 20/60 | 39/60 |

Colour alone passed 59/60, up from 58/60. The miss was Whites +30 with mean ΔE00 of 1.044. On the original 32 combined settings above, colour improved from 25 to 29 passes but the count meeting both marks fell from 15 to 12. The near-white share rose from 7.39% to 9.24% across those pixels, against Classic’s 8.05%. At ±60 and ±100 on the two wedges, Whites passed 4/8 and Highlights 0/8.

Highlights stays unchanged. Moving it ahead of Exposure lost fine cloud detail at +2. Using the local brightness estimate to adjust bright tones reduced the Highlights score from 14/24 to 12/24.
