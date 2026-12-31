# Measuring the Develop sliders against Lightroom

Two questions, always apart. Do the untouched photos look alike? And from each app's own untouched photo, does one slider change the picture by the same amount? A difference in the profile otherwise looks like a fault in every slider.

[Reference captures](reference-rendering.md) cover the first question and hold the rules for capturing. This page covers the second. Scores from sRGB JPEGs and from ProPhoto TIFFs don't compare. Older measurements and the per-photo tables are in the long versions of [this page](https://github.com/paulbalaji/flowstate/blob/8a7493f32a8a9f81c59e7716b7824fdcfc8728b8/docs/lightroom-rendering.md) and of [the notes on sources](https://github.com/paulbalaji/flowstate/blob/8a7493f32a8a9f81c59e7716b7824fdcfc8728b8/docs/processing-evidence.md).

## Compare with Lightroom locally

[compare.py](../Scripts/compare.py) renders RAWs through the app's export and scores them against JPEGs from Lightroom. Export uncropped sRGB JPEGs at full size with matching names, without output sharpening or watermark. It can't see edits that a JPEG without metadata hides.

```sh
python3 -m venv .build/metrics-env
.build/metrics-env/bin/python -m pip install 'numpy>=2,<3' 'Pillow>=11.1,<13' 'tifffile>=2024.1'
.build/metrics-env/bin/python Scripts/compare.py RAW Lightroom --preset Preset.xmp
.build/metrics-env/bin/python Scripts/compare.py RAW Lightroom --sidecars Settings
.build/metrics-env/bin/python Scripts/compare.py RAW StagedJPEGs --sidecars StagedXMP --stages
```

- `--preset` uses one XMP for every photo, `--sidecars` a folder of XMP files that mirrors the JPEGs. With neither, the settings come from the metadata in the JPEGs. `--neutral` measures photos without edits and `--project` the edits saved in a project.
- Errors per channel use every pixel. ΔE00 and SSIM use a copy at most 512 px across or down. The latest quarter of uncropped originals per camera, rounded up, is reserved for validation. `--validation holdout.txt` reserves a list of RAW names instead. Choose a different session and light, before you look at any result.
- The report contains camera models and names of settings. Keep it local.

To find the stage that causes an error, export the same photo six times and add one group of settings each time:

| Folder | Adds |
|---|---|
| `decode` | Nothing but fixed lens corrections |
| `profile` | Profile and treatment |
| `wb` | White balance |
| `tone` | Exposure, tone and curves |
| `colour` | Mixer, grading, calibration, saturation |
| `mapped` | Every other control we map |

All six means use the same originals. A missing or failed stage excludes that photo throughout.

## How to test a slider

1. Export the untouched photo before and after the batch. If the two differ in one pixel, throw the batch away. Lock the process version, profile, white balance, sharpening, noise reduction and lens corrections.
2. Subtract each app's own untouched photo. Measure on a lossless path, because saving 8 bits as a 16-bit TIFF brings nothing back.
3. Test tone on a grey wedge in steps of a third of a stop, then on colour ramps, then on photos. Count clipped pixels apart from the error.
4. To tell a local slider from a curve, move the same patches into other surroundings with the same histogram. Classic's Shadows +50 lifts a 5% patch from 0.072 to 0.375 on black and only to 0.226 on white, so no curve can match it.
5. Choose the photos for validation by scene, camera and light before you fit. Reject a change that helps only the fitted scene or hurts one camera a lot.

### Effect strength

Start both apps from identical ProPhoto RGB16 pixels with output sharpening off. Try 25, 50 and 100 in each available direction. Aim for a smooth increase within about 15% of Classic. For an option, set the main slider to 50 (−50 for vignettes) and leave the others at their defaults.

- Measure broad effects by RMS change in √Y. Sample after rendering at full size or Dehaze reads a different dark channel.
- For detail, take the central 96 × 96 pixels of each 160 × 160 tile on an 8 × 6 grid. For colour noise, measure √R − √G and √B − √G.
- Grain Size is the distance where correlation halves. For Roughness use the RMS difference between horizontal neighbours. Seeds differ.
- Measure Feather on flat grey by the area between 10% and 90% of peak change. Use the 99.95th percentile as peak.

The [twelve-photo comparison](https://github.com/paulbalaji/flowstate/blob/8a7493f32a8a9f81c59e7716b7824fdcfc8728b8/docs/lightroom-rendering.md#effect-strength-on-twelve-reserved-photos) required 80% of settings within 25% and none beyond 50%. Clarity +100 reached only 44% of Classic on a ZR night scene. It tested sliders separately ([#26](https://github.com/paulbalaji/flowstate/issues/26)).

## Why some sliders work as they do

- **Exposure on finished pictures** maps the lightest and darkest channels through the same curve and keeps the middle channel’s relative position. Raising Exposure holds black and white in place. Lowering it darkens mid-tones more than a straight gain. Small changes leave white clouds bright. Larger changes darken them too. The same curve applies inside a mask.
- **Exposure on RAW** acts before the camera curve. With the earlier decoder, a gain after the curve was twice as far from Lightroom.
- **Whites on finished pictures** has its own response from a grey wedge. RAW keeps the older one. Combined with Highlights it still misses: 39 of 60 settings on six JPEGs passed.
- **Highlights and Shadows** use a pyramid of the square root of luminance, in [local_tone_pyramid.zig](../Zig/local_tone_pyramid.zig). Even a fixed lift gives more gain to the darker parts of a shadow. Positive Shadows offsets some of that difference using the distance from the local base. On RAW photos, a large dark area can lower the average enough to exclude the foreground from the lift. When the meter sees a long range below the middle, Shadows extends the lift towards middle grey. Some night scenes still lift less than in Classic ([#110](https://github.com/paulbalaji/flowstate/issues/110)).
- **Positive Clarity** weighs contrast by the difference between neighbouring patches. Without that it turned flat grey lighter.
- **Dehaze** reads the local dark channel, fades near white and holds back on the dark side of a bright edge. Pale mist still gains some fine contrast at +100.

Rejected:

- **Highlights before Exposure** on finished pictures: lost fine cloud detail at +2 EV.
- **Highlights driven by local brightness** on finished pictures: 12 of 24 instead of 14.
- **An estimate of the tonal spread for Highlights and Shadows**: nearly all of the gain was on the two Canons, while the Q3, α7 IV and ZR got worse.

## What others have published

None of these says what current Lightroom does. They are sources of tests.

- **Adobe's DNG SDK** has a [sample renderer](https://android.googlesource.com/platform/external/dng_sdk/%2B/de700ad461e35af50b28b861943a0b0753b10929/source/dng_render.cpp) that applies the HueSat map, exposure ramp, look table and tone curve in that order. Positive exposure lowers the white point of the ramp to `2^(−E)`. Negative exposure is a gain up to 0.25, then a quadratic that keeps white. The [tone operator](https://android.googlesource.com/platform/external/dng_sdk/+/e26fa7d/source/dng_reference.cpp#1728) keeps the middle channel's relative position. It doesn't predict Lightroom's highlights.
- **Enhanced profiles** can add an early HSV table and a later RGB table to a camera profile. Adobe's [Profiles SDK](https://download.adobe.com/pub/adobe/lightroom/profile-sdk/ACR_and_Lightroom_Profile_SDK.zip) describes the format.
- **[Local Laplacian filters](https://people.csail.mit.edu/sparis/publi/2011/siggraph/Paris_11_Local_Laplacian_Filters_lowres.pdf)** inspired Highlights, Shadows and Clarity in Lightroom 4, [according to an author](https://people.csail.mit.edu/sparis/). [darktable's notes](https://www.darktable.org/2017/11/local-laplacian-pyramids/) explain how they depend on scale.
- **Repeat exports can differ.** A [LightCraft contributor](https://github.com/storytold/lightcraft/issues/146#issuecomment-6083631037) found two stable states of Lightroom on one camera.
- **[RapidRAW #2061](https://github.com/CyberTimon/RapidRAW/issues/2061)** compares the change from the untouched photo on three cameras. **[RawDigger](https://www.rawdigger.com/node/354)** shows a controlled exposure test.

We import no code, profiles, models or pictures from these projects.
