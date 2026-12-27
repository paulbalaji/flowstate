# Camera calibration without external profiles

**Historical prototype measurements.** The app now defaults to Colour. On 19 previously inspected charts, Neutral passes 18 after grey balance and Colour passes 18 on hue. The R6 Mark III misses the Neutral maximum in low light and the Colour mean in daylight. Only 13 clear both tests and the working chroma limits. The new floating-point ramps pass. Near-black hue steps persist if the input was already rounded.

The Q3 and three linear iPhone 18 Pro modules use their embedded A and D65 calibration. We verified rendering and slider response on those files, including a single correction for the phone’s capture gains. Neither body has a RAW chart here. No claim of colour accuracy follows from the embedded data.

## Wide colour and delivery

At `613c0e3`, call `sg_raw_profile_linear` for linear ProPhoto RGB from a native or reduced frame. Exposure and white balance precede the profile. Apply Develop once. With dimension-changing edits, use the profile alone and follow it with `sg_develop`, as for a decoded JPEG. Give the final dimensions and float count to `sg_deliver`. Keep the working buffer for subsequent edits. Delivery overwrites its input with linear destination RGB. The caller applies the transfer function and tags the image. The existing `sg_raw_profile` already delivers opaque ProPhoto RGBA16.

Colour no longer checks sRGB before editing or compresses Q3 and 5D IV separately. When the matrix puts a component below 4% of Y, approach zero at constant Y before the tone curve. Clipping that component had left the 5D IV magenta ramp flat in Y while its hue kept changing. After tone, ease the last 4% of chroma towards the physical boundary. The boundary is an inscribed polygon in ProPhoto, checked against the convex hull of the [5 nm CIE observer](#sources-and-reproduction-of-the-four-measured-pairs). It excludes imaginary blues and greens. It sets no exposure ceiling.

### Blue and violet lamps

The matrices give a narrow blue or violet lamp almost no Y, or less than none, on all seven cameras. Colour treated Y ≤ 0 as black, and RAW Colour noise reduction divided by the same Y. `light` in `Zig/gamut.zig` now settles this for both, and `lampLight` in `Zig/preview.metal` matches it: a colour never counts for less than 6% of its strongest channel. sRGB blue has 7.0%, the least of any display colour, so nothing changes from 6.99% up. A curve with unit slope joins the two. The missing light goes to all three channels alike, which keeps the hue.

We compared floors of 2, 4, 6 and 8% with a compression towards the gamut edge, using in-camera JPEGs of up to 27 affected photos per variant at a long edge of 700 pixels. These are medians over the pixels each variant changed by more than 8 of 255, before RAW Colour noise reduction.

| Variant | L* off the JPEG, before | After | Hue off the JPEG, before | After | Lab distance to the JPEG |
|---|---:|---:|---:|---:|---:|
| 2%, joined at 4% | −30 | −26 | 21° | 1° | 28% less |
| 4%, joined at 8% | −23 | −17 | 7° | 2° | 37% less |
| **6%, joined at 7%** | **−22** | **−14** | **6°** | **2°** | **48% less** |
| 8%, joined at 16% | −19 | −9 | 6° | 2° | 49% less |
| Compression to the edge | −19 | −9 | 7° | 2° | 53% less |

Compression came slightly closer, but over 0.1% of pixels changed by more than 8 of 255 on 16 of 148 photos that had Y ≤ 0 on under 0.1% of pixels. The 6% floor did so on 5. In a made-up fade from blue to violet, measured before tone, compression also left a dark band of 2 to 18 L*. The 2, 6 and 8% floors left none there.

Local lightness detail in nine of the worst affected photos went from a correlation of 0.37 with the JPEG to 0.88. Its contrast went from 24 to 57% of the JPEG’s. No variant did better than that. Two of the nine lost contrast. The larger loss, from 147 to 45% in a crowd photo, is real contrast and not noise. Shapes 17 to 97 pixels wide at 100%, such as clothes against the haze, went from 141 to 58% of the JPEG’s. Before, clipping had exaggerated them. Details 3 to 17 pixels wide have 89%. What went away as noise are the black speckles, 29% of the pixels at 100%.

We tried once to win that back by lifting each area as a whole and keeping the ratio between a pixel’s light and its surroundings. The crowd photo went from 49 to 75%, but the median of the nine fell from 60 to 53% at a long edge of 1400 pixels, and dark rings appeared around lamps. We dropped it.

With RAW Colour noise reduction at 25, 10 of 109 such photos changed over 0.1% of their pixels by more than 1 of 255 at a long edge of 1400 pixels, and 4 by more than 8. 35 stayed bit-identical. The rest changed less.

The floor also lifts single noisy pixels in near-black shadows. In dark crops of 20 photos at +3 EV with RAW Colour noise reduction off, two changed by more than 8 of 255 on 11 to 15% of pixels, and blue rose by 5 to 6. At the default 25 it was 1% or less. On the 5D Mark IV crop’s photo that brought blue in the darkest tenth from 57 to 80% of the area average, so it removes part of an old error.

Saved RAW previews get a new name, so they are drawn again once. An original that is offline or can’t be read keeps the picture it had. Only the RAW itself tells whether a photo has such light, and opening it costs as much as drawing the preview. So this covers every RAW photo, not only those with lamps.

Three limits remain. The lamps are still about 14 L* darker than the JPEG and bluer. The brightest lamp areas look flat, because blue reaches white before the other channels. Strong blue light also stays pure blue where the JPEG turns paler, so haze and clothes meet at almost the same blue. In five stage photos these areas span 4 to 13 L*, against 16 to 41 in the JPEG, and keep 40 to 58% of its local contrast. After tone, a made-up blue with next to no red (up to 5% of blue after white balance) dips by up to 15 L* in its fade to violet. No photo here had that colour.

### Colour noise at high ISO

From ISO 1600, [RAW Colour noise reduction](../Zig/raw_chroma.zig) measures the noise in each file and takes back what the cut at black added to a channel. Below ISO 1600 nothing changes.

We scored two versions against `d5812568` on clean photos with made noise of known strength, with three noise seeds. The score is the colour error relative to `d5812568`, so lower is better. Good light means a signal of at least five times the noise. The colour kept in freckles and blush is a median, in made-up skin with at least eight times the noise.

| Version | Score | Skin in good light | Skin in poor light | Freckle colour kept |
|---|---:|---:|---:|---:|
| `d5812568` | 1 | 1 | 1 | 0.50 |
| `546c7973`, noise per file and black taken back | 0.96 | 0.99 | 0.87 | 0.50 |
| **`ed91f9d4`, also gives back colour that stands out from the noise** | **0.90** | **0.92** | **0.84** | **0.61** |

**We chose `ed91f9d4`.** It keeps more real colour and still lowers the noise. It pools 8 px cells by the noise of each channel, then returns what a cell or its neighbours leave over by more than two standard errors. With one standard error, single noisy cells stayed behind as coloured spots in dark skin. Two still leave faint olive and purple patches in the darkest skin.

Two guards came later, in `a39c2509`. A single dead pixel below black no longer switches off the black correction, and a channel in which the fit finds no shot noise no longer pulls the others along under violet light. Neither changed the scores or any of 59 public RAW files from ISO 1600.

**It fails one of our 18 rules, and that rule is at fault.** The rule compares the average colour of 64 px tiles in a photo before and after the filter. Of the smoothest tiles, 95% may move by up to 2 ab. One photo reached 2.08, `546c7973` 1.99 and `d5812568` 1.92. The reference is the unfiltered photo, and its average is not the true colour:

- The cut at black lifts weak channels. In the photo’s dark tiles, blue was 0.279 of green in the raw samples, 0.281 in the unfiltered picture, 0.282 with `d5812568` and 0.280 with the new filter.
- The tone curve bends noisy dark pixels, so noise alone moves the average. Noise like this photo’s, added without changing the camera average of a tile, already moves it by 1.75.
- In four simulations, a perfect result with this photo’s noise would have scored 2.00 to 2.35 and failed too.

Against the raw samples, which still hold what lies below black, the median of five photos fell from 0.49 to 0.46 ab. On this photo it rose from 1.74 to 1.80. So the new filter is about level there, not better. A better rule compares with the raw samples.

**Deep blue.** The 6% floor for lamps also reaches real colours, because this filter works in camera space. Rec. 2020 blue counts for 5.4 to 7.4% of the strongest channel there. We compared builds with and without the floor on public RAW files from ISO 1600. The average of deep blue areas moved by at most 0.01 ΔE00, and 95% of their 16 px cells by at most 0.22. The floor does reach near-black noise: at ISO 25000 and above on the Q3, one cell in a thousand moved by 0.6 ΔE00 or more.

We also put twelve deep blues, from sRGB blue to a 430 nm lamp, on made-up sensors with a known truth. These are the average errors in ΔE00 after noise reduction:

| ISO | `04a9c516` | Lamp floor alone | Both changes | No noise reduction |
|---:|---:|---:|---:|---:|
| 1600 | 0.17 | 0.08 | 0.06 | 0.08 |
| 6400 | 0.99 | 0.36 | 0.12 | 0.21 |
| 25600 | 2.21 | 1.37 | 0.34 | 1.09 |

At ISO 25600, 5% of the tiles are still off by about 1 or more, all at the darkest of the three light levels. In a public night scene, even blue areas ended 0.2 to 0.3 from their raw samples at ISO 3200 and 6400. Counting the areas full of lit windows too, the average of all blue ended 0.4 to 0.9 further from the raw samples than with the lamp floor alone, from ISO 1600 to 6400. That comes from the wider pooling, not from the floor.

The reference matrices in `Zig/gamut.zig` cover sRGB, Display P3, Adobe RGB and ProPhoto. The app uses ICC colour management for displays and exports. For a matrix display, solve the screen profile’s D50 colourant columns against the ProPhoto columns and normalise each row to sum to one. The native caller must update this matrix when the screen changes. This stage does not read ICC files or implement LUT display profiles.

In D50 Lab, leave colours through 80% of the destination boundary unchanged. Compress the rest along a constant-hue line. For excess chroma measured in units of the remaining room, map t to t / (1 + t). This joins with unit slope. Keep L* fixed through 98 for positive Y. Near white, allow the neutral end of the line to drop by up to one L* at white. A fixed L* made two adjacent iPhone ultra wide highlights jump by 0.110 in linear ProPhoto blue when green reached white. The new step was 0.00025.

### Delivery checks

Use the two Q3 crops below, Aqua and Blue luminance +60 and Vibrance +40. For the GR III sign, add Saturation +60 and Vibrance +40. For BethGwynne’s [pink petals](https://commons.wikimedia.org/wiki/File:Pink_Dahlia_Closeup.jpg) and Estitxu Carton’s [red shirts](https://commons.wikimedia.org/wiki/File:Two_red_T-shirt_(3826211483).jpg), use the decoded sRGB JPEGs with Saturation +80 and Vibrance +40. All long edges measure 1080 pixels. Measure absolute circular hue change against each edited float buffer after conversion back from the destination primaries. The screen check uses the MacBook Pro’s own matrix. It does not test the window compositor.

The table gives p99 hue drift in degrees, including a simulated 16-bit encode and decode. Use the sRGB transfer for P3 and the screen simulation, and exponents 563/256 and 461/256 for Adobe RGB and ProPhoto. In linear floats the largest p99 was 0.000015°. All 25 comparisons passed the 1° limit.

| Sample | Pixels | sRGB ° | Display P3 ° | Adobe RGB ° | ProPhoto ° | Screen ° |
|---|---:|---:|---:|---:|---:|---:|
| Q3 `d92fc2be048e` | 81,375 | 0.00293 | 0.00334 | 0.00362 | 0.00432 | 0.00332 |
| Q3 `6d31f10384c5` | 81,311 | 0.00399 | 0.00454 | 0.00488 | 0.00564 | 0.00456 |
| GR III `9c007fd7b2e9` | 107,072 | 0.00282 | 0.00295 | 0.00326 | 0.00518 | 0.00295 |
| Petals | 701,489 | 0.00177 | 0.00161 | 0.00142 | 0.00170 | 0.00163 |
| Red clothing | 7,044 | 0.00188 | 0.00200 | 0.00189 | 0.00386 | 0.00211 |

Select unedited GR III samples above C* 25 and L* 5, and JPEG samples above C* 30 with red strongest. Require edited C* above 5 throughout, excluding 64 samples from the second sky. Include all 62 coloured samples above white. Maximum lightness change was 1.14 L*. No selected channel hit either endpoint. No channel stayed flat in float for four consecutive pixels whose input steps each exceeded 0.0001. Individual 16-bit codes can repeat. All 1,657,711 horizontal and vertical pairs differing by more than 0.05 L* retained distinct RGB16 triplets in each space. On both 1080-pixel Q3 views and the GR III view, separate Develop and delivery matched the integrated ProPhoto RGBA16 result exactly.

Three overlapping detail checks also passed all five destinations. Use the [5,510 original violet sites](#extreme-gains), the shirts in columns 720–848 and rows 431–514, and petals in columns 145–519 and rows 12–419. Exclude 3, 396 and 447 pixels respectively at edited C* ≤ 5. Worst p99 drift was 0.00147° on the sign, 0.01440° on the shirts and 0.00163° on the petals.

On all 15 unedited views below, compare each destination float against direct matrix conversion with channel clipping. Count any difference in any channel. The table includes every pixel, even the sign and the two skies. The largest change rate was on the Q3 woodland photograph `51db9e3f47d9`, at 20.90% for sRGB and 18.21% for P3.

| Destination | Pixels | Changed in float | Share | Changed in RGB8 | Share |
|---|---:|---:|---:|---:|---:|
| sRGB | 11,949,120 | 768,130 | 6.43% | 536,774 | 4.49% |
| Display P3 | 11,949,120 | 394,187 | 3.30% | 238,788 | 2.00% |

### Mixer and ramp checks

On the iPhone main blue ramp, the old mixer reversed brightness before delivery. With Aqua and Blue luminance at −40, red fell from 0.0296 to 0.0228 and green from 0.0102 to 0.0018 as blue rose from 0.4444 to 0.4710. For fixed hue and saturation, use a positive gain g at black and map Y to gY / (1 + (g − 1)Y) through white. Its derivative is positive. Centre the rotated chroma vector on Y. Positive Vibrance limits its pivot to 1.5 times Y so the blue peak cannot drive both weaker channels through black together.

Vary each of eight bands independently in Hue, Saturation and Luminance at every integer from −100 to +100. Over six 1024-level gradients for each of nine camera and module calibrations, all 260,496 cases stayed ordered within 0.0000002 in gamma-encoded Y. The shared sweep passed 632 mixer and Vibrance cases on grey and hue charts. These checks cover smoothness. They do not measure whole-preset agreement with Lightroom.

Repeat the earlier 1,188 exposure ramps and 540 edit ramps below. No reversals, banding, unexpected grey casts or edit seams remained, including the 11 failures at `8be8485`. Maximum adjacent hue change was 4.54° at 1024 levels and 1.29° at 65,536. Of the original violet sign sites, four isolated pixels still met the test at 0 EV and none at the other ten stops. These are floating-point camera inputs. The integer decoder precision limit below remains. Only the private edit checks included Highlights and Shadows from `3313502`.

### Chart and grey agreement at `613c0e3`

Repeat the same 19 previously inspected charts, two native 5D IV renders and 17 diagnostic crops. All pass counts held. Neutral passed 18, hue 18, chroma 15 and all three 13. The R6 III missed Neutral in low light and hue in daylight. The 5D IV Spyder, 5D IV low light, GR III low light and α7 IV low light missed chroma. Neither Q3 nor iPhone has a chart here.

Across the same five daylight bodies and 18 coloured patches, median hue spread rose from 5.97° to 6.07°. The worst stayed at 12.65°. Mean hue error on the 5D IV rose from 2.07° to 2.35° in daylight and 12.55° to 12.93° in low light. The daylight median chroma ratio moved from 0.99 to 1.11. On the Spyder chart the mean fell from 2.75° to 2.65° while the worst rose from 9.40° to 9.87°. Median grey error after balance stayed at 1.01 in the a*, b* plane. Only the low-light 5D IV exceeded 2, at 2.34.

## Earlier sRGB delivery at `8be8485`

These measurements describe the previous profile. The wide-colour check above supersedes its sRGB restriction and the eleven mixer reversals.

### Where the sky changes

Two previously inspected public Q3 DNGs show a cyan shift with a bright sky preset. At As Shot and 0 EV, Colour was bluer than the controlled Adobe Color reference on both. In the clear sky regions, 76,708 and 31,714 reference pixels had L* above 40 and b* below −10. None of the corresponding samples clipped at white balance or at the camera matrix. Median D50 Lab hue after the matrix was 261.95° and 261.16°. After tone it was 262.30° and 261.65°. The saturation limit left both medians unchanged. Moving Aqua and Blue luminance to −40 alone did not reproduce the shift.

To isolate display clipping, start with the same Colour output from `7eac6a7` at a long edge of 1080 pixels. Apply Aqua and Blue luminance +60 and Vibrance +40. Compare columns 510 to 974 of the first 175 rows, 81,375 pixels per frame. Measure hue before and after conversion to sRGB. The last column measures the new mapping after a ProPhoto 16-bit round trip and display conversion.

| SHA-256 prefix | Blue above display white | Edited hue ° | Clipped hue ° | Mapped hue ° |
|---|---:|---:|---:|---:|
| `d92fc2be048e` | 100% | 262.78 | 257.43 | 262.78 |
| `6d31f10384c5` | 98.6% | 261.37 | 257.70 | 261.37 |

The earlier build reduced chroma before Develop and again at delivery along a line of constant Lab lightness and hue until every display channel fits. Set the black endpoint before measuring lightness and keep positive headroom. The 99th percentile of absolute hue drift was below 0.01° on both crops. This maps **all** Colour output into sRGB, even though the carrier is ProPhoto. It sacrifices colours a wider display could show. No Q3 white or matrix change was needed. These scenes do not establish the cause of any cyan cast on an unedited frame.

### Precision and saturated lights

Keep fractional area averages on the reduced frame. Apply white balance, the forward matrix and exposure before bounding the input to the global curve. The matrix profiles evaluate that curve directly at both sizes. At high saturation use the hue of the same linear colour scaled to midtones, with less excess red for blue emitters. Fade a cast towards neutral when two camera channels saturate and the third is also bright after white balance. Preserve luminance through that fade. Once the whole pixel reaches white, carry the excess shared by all three channels into Develop. Restoring a single scene channel when it reached the curve endpoint caused abrupt colour steps under the mixer.

Repeat the [earlier ramp check](#exposure-and-temperature) on six colours, nine camera and module calibrations, two resolutions and every integer stop from −5 to +5 EV. On 1,188 floating-point ramps there were no reversals, banding flags, grey casts or adjacent hue steps above 5° where both samples had L* and C* above 10. Maximum steps were 2.34° at 1024 levels and 1.29° at 65,536. For the [GR III sign](#extreme-gains), four isolated pixels of the original 5,510 still met the violet test at 0 EV. None of those 5,510 did at the other ten stops. The violet rim was no longer visible.

This starts at the camera samples. The native decoders still return integer codes. With input deliberately rounded to 16 bits before the profile, no 1024-level ramp had a step above 5° at +5 EV, but the 65,536-level iPhone main control still had 38, peaking at 34.09°. A floating-point edit buffer cannot recover discarded precision.

### Chart agreement

Rerun the [19 chart comparisons](#how-to-judge-colour) at As Shot, with the same two native renders and 17 diagnostic crops. The pass counts are unchanged. For the daylight Classic charts, take the range of hue errors across the five bodies for each of 18 coloured patches. Use the first ZR repeat to avoid weighting one body ten times. The median range fell from 6.42° to 5.97°, against 5.59° for Adobe Color. The worst stayed at 12.65°. Different lighting and exposures contribute to this spread.

| Body | Previous mean hue error ° | Current mean hue error ° | Adobe Color mean hue error ° | Median C* ratio |
|---|---:|---:|---:|---:|
| 5D Mark IV | 2.15 | 2.07 | 3.69 | 0.99 |
| GR III | 2.67 | 2.52 | 4.47 | 0.89 |
| R6 Mark III | 2.19 | 1.76 | 1.64 | 1.08 |
| α7 IV | 2.55 | 2.50 | 4.44 | 1.04 |
| ZR | 3.16 | 3.24 | 3.59 | 1.05 |

The ZR means rose from 2.94–3.16° to 3.02–3.24°. In low light the α7 IV mean rose from 9.57° to 9.85°, against 11.97° for Adobe Color. Both still pass. The R6 Mark III low-light Neutral maximum is 11.02 ΔE00 against 7.93 for Adobe Standard. Chroma misses remain on the 5D IV Spyder and low-light charts and the GR III and α7 IV low-light charts. After grey balance the median per-chart mean grey error in the a*, b* plane stayed at 1.01. Only the low-light 5D IV exceeded 2, at 2.34.

### Editing checks and limits

Inspect 15 public photographs at a 1080-pixel long edge, including six Q3 scenes, the GR III sign and all three rear iPhone modules. For each, use As Shot and nine variations. Apply Highlights −100 with Shadows +60, Vibrance +40, Aqua and Blue luminance −40, global grading at 39° and saturation 20, a point curve through (0.25, 0.12) and (0.75, 0.88), and each direction of a 1000 K white balance change. Also combine the −40 mixer setting with +40 saturation in both bands and Vibrance +40, and try the bright preset above. Highlights and Shadows used the local adjustment stage from `3313502` in a diagnostic build. That stage is absent from this checkout.

No obvious banding, accidental cast or blotchy skin was visible in the requested individual edits. The extra dark saturated preset still gave the Q3 a turquoise sky and made noise more visible around clouds. These checks cover reduced views. They do not establish full-size export parity.

Run the same settings on six 1024-level gradients per module with `Scripts/develop_sweep.py` checks. Ignore intentional tint in white balance and grading and check for unwanted casts on grey only. Of 540 gradients, none triggered a seam, cast or banding warning. Eleven blue gradients had brightness reversals. These were the −40 mixer and both combined presets on all three phone modules, plus the darker combined preset on Q3 and ZR. On iPhone main, the mixer alone dropped encoded luminance by 0.032 between samples 23 and 24 counting from zero. The red and green channels fall in the mixer before display mapping.

All three public 48 MP iPhone 18 Pro linear DNGs passed preparation and edits. The tested layout is 10-bit lossless JPEG with orientation 6. SHA-256 prefixes are `5d8aa7136cc0` (main), `987720cbb329` (ultra wide) and `6630342b2c44` (telephoto). No other public phone layout was verified here. The named Apple profile and gain map are required only for the Apple treatment. Colour still requires valid calibration and a supported sensor layout.

## One Colour profile

The comparison starts at `9f75ae1`. Use the [same chart tests](#how-to-judge-colour) and [whole photographs](#whole-photographs), plus two ZR scenes from the same daylight shoot (SHA-256 prefixes `897320acd080` and `db8543821cf9`). All had been inspected. The 19 Neutral pairs are unchanged. Two charts ran natively and 17 used the existing diagnostic crops. There is still no measured R6 Mark III sensitivity curve in the available sources. The R6 II donor stays provisional. Neutral, hue and chroma retain the same passes. The R6 III daylight mean hue error is now 2.19° against 1.64° for Adobe Color. On ten ZR repeats the mean errors range from 2.94° to 3.16° and the worst from 6.36° to 6.88°. Each still beats the corresponding import on both measures.

### Blue sky

Use a 400 × 300 grid and select the same pixels throughout each comparison by controlled Adobe Color L* above 35, C* above 20 and D50 Lab hue between 240° and 292°. The two phone skies already lean towards violet relative to Adobe Color after the embedded matrix. The files have unity As Shot neutral. The reciprocal AnalogBalance sets the illuminant once. A balanced grey stays grey. On the main camera the saturation limit reduced median C* from 34.49 to 31.59 while hue stayed at 269.47°. On the ultra wide C* fell from 35.48 to 30.66 and hue moved by 0.08°.

Use a narrow correction in linear ProPhoto after limiting saturation. Move green up and red and blue down at constant Y where blue dominates and red and green are close. Fade to zero for weak tints and saturated lights. On a synthetic sweep at four brightnesses the largest change was 2.02° or less and neighbouring hues stayed in order.

The published Classic sky patch is 260.38°. The daylight 5D IV, GR III, R6 III, α7 IV and first ZR patch measured 255.0°, 250.1°, 260.8°, 253.6° and 259.9° before this change. A uniform rotation towards cyan would push four of them further from the target. The new correction moved each by less than 0.1°. The table gives medians on the two phone skies.

| iPhone 18 Pro | Pixels | Hue before ° | Hue after ° | Adobe Color ° | C* before | C* after | L* before | L* after |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Main | 54,693 | 269.47 | 268.06 | 262.12 | 31.59 | 31.39 | 53.42 | 53.42 |
| Ultra wide | 34,923 | 267.84 | 266.67 | 262.74 | 30.66 | 30.50 | 48.37 | 48.37 |

### Exposure and grey

Keep the same global power and knee. Apply +⅙ EV to the ZR and −1/12 EV to the linear telephoto with the existing gain that converges to unity at white. For weak warm casts on the telephoto, bring blue partway towards luminance and compensate red and green to hold Y. This fades out before the existing white taper. These are provisional calibrations from the three ZR photographs and one phone shoot. The other phone exposures and white balance are unchanged.

For the telephoto, select reference greys with C* below 3 and L* between 35 and 80. On 5,804 grid samples the median b* difference fell from +5.69 to +4.24 and the L* difference from +2.28 to +0.71. The p90 minus p10 contrast fell from 61.82 to 61.50 L* against 61.27. The white endpoint and shoulder remain. Of the 26,492 bright detail pixels in the earlier comparison, 4,683 were unchanged. The largest channel change was four sRGB8 codes. Two phone samples miss the half-reference black floor. Below L* 2 the telephoto has 0.056% against 0.18%, the ultra wide 0.011% against 0.067%. The main camera has none in either render or the reference.

Matching the façade across the three lenses gives a separate check. On a 108 × 144 grid of the telephoto view the median b* offset against main fell from +2.62 to +2.47, and against ultra wide from +0.75 to +0.60. Framing and exposure differ. The telephoto was already darker on that building by 25.69 and 15.76 L* respectively. Those gaps widened by about 1.4 L*. These photographs cannot establish agreement at equal exposure.

For ZR shadows, take the median on pixels with reference L* from 2 to below 15. Midtone difference uses reference L* from 30 to below 70. All three retained over half the reference near-black share. Contrast stayed within 1 L* and the slope between the 35–45 and 55–65 bins stayed above the reference. Shadow C* rose by 0.35–0.39. Scaling the result back to the previous Y per pixel removed that rise. Pure white counts on the grid did not change.

| ZR | Below L* 2 before % | After % | Adobe Color % | Shadow L* before | After | Adobe Color | Midtone difference before | After |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Control | 0.31 | 0.19 | 0.34 | 9.48 | 11.20 | 9.40 | −2.78 | +0.45 |
| Waterwheel | 11.63 | 9.41 | 6.23 | 3.89 | 4.75 | 4.68 | −3.15 | +0.05 |
| Bridge | 3.51 | 3.00 | 2.56 | 4.91 | 5.99 | 5.44 | −3.08 | +0.16 |

### Extreme gains

A separate probe used the floating-point endpoint extension from `a4bc26b` before the edit stack. It retained signed light and above-white values but did not remove the six casts or the Q3 blue reversal in the bounded view. A rounded camera grey can differ from its white-scaled peak by one code. Suppress that chroma at the rendered Y and taper out over the next code. Correcting the camera triplet directly made near-black reversals worse. Limit the neutral anchor for gamut compression to four times Y. On the 1024-level Q3 blue ramp at +5 EV the smallest encoded luminance step went from −0.00154 to +0.00006.

On the [exposure and temperature checks](#exposure-and-temperature) all 20,916 settings and 540 ramps cleared the original tests. The separate hue test still found 16 jumps above 5° among neighbours with both L* and C* above 10.

On the 65,536-level iPhone main ramps at +5 EV, 39 visible hue steps exceeded 5°. The worst was 34.09° between camera triplets (7, 5, 3) and (8, 5, 4). Keeping the synthetic input unrounded in a separate matrix and tone calculation reduced that count to one. Extending the output cannot undo input rounding.

In a 320 × 320 crop centred 36% across and 31.5% down the GR III sign photograph (`9c007fd7b2e9`), select sRGB8 pixels with blue above 160, green below 100, red over ten codes above green and reference green at least five above reference red. All 5,510 already had red above green in linear ProPhoto after the matrix. Only 28 had a clipped camera channel. Extending endpoints left the violet edge visible. No correction was fitted to the sign.

### Full-frame comparison

Controlled Adobe Color at 0 EV, As Shot. All 117 registration tiles aligned. Mean and p95 ΔE00 fell on every frame. Linear Y SSIM improved or stayed level to five decimal places. No frame passed all three thresholds.

| Frame | Mean before | Mean after | p95 before | p95 after | Y SSIM before | Y SSIM after |
|---|---:|---:|---:|---:|---:|---:|
| GR III dunes | 2.4312 | 2.4103 | 4.1952 | 4.1941 | 0.99000 | 0.99000 |
| Q3 B | 2.4889 | 2.4860 | 5.1136 | 5.1129 | 0.98188 | 0.98188 |
| GR III wall | 2.0258 | 2.0194 | 3.4827 | 3.4725 | 0.99113 | 0.99113 |
| Q3 C | 3.2351 | 3.2268 | 5.7450 | 5.7440 | 0.98117 | 0.98117 |
| iPhone main | 5.1782 | 4.9742 | 6.6136 | 6.2581 | 0.99807 | 0.99807 |
| iPhone ultra wide | 3.9206 | 3.6609 | 5.4020 | 5.2141 | 0.99875 | 0.99875 |
| iPhone telephoto | 4.3197 | 4.0299 | 5.5677 | 5.0936 | 0.99357 | 0.99796 |
| ZR | 2.3067 | 1.4526 | 3.7063 | 3.0067 | 0.99181 | 0.99729 |
| 5D IV | 1.5013 | 1.4542 | 3.1389 | 3.0015 | 0.99696 | 0.99699 |
| α7 IV | 2.2021 | 2.2019 | 3.9127 | 3.9125 | 0.99198 | 0.99198 |
| R6 III | 2.2939 | 2.2930 | 3.7372 | 3.7362 | 0.98149 | 0.98149 |
| ZR waterwheel | 2.1440 | 1.4185 | 4.2804 | 3.2257 | 0.98901 | 0.99798 |
| ZR bridge | 2.4743 | 1.6150 | 4.4100 | 3.5444 | 0.99183 | 0.99802 |

## How to judge Colour

For Neutral, compare mean and maximum ΔE00 with Adobe Standard **after balancing both on the same printed grey**. Keep the earlier exposure normalisation. In each render adapt that patch's normalised XYZ to its published chromaticity by Bradford, using Classic patch 21 or SpyderCHECKR E3. This corrects a global cast in the exported pixels. It cannot recover channels clipped during development. The As Shot columns retain the original cast.

For Colour, keep both curves and compare absolute circular D50 Lab hue errors against the published patches. Use As Shot and no exposure rescaling. Match or beat both the mean and the worst Adobe Color error per frame. Hue is unstable near grey. Count patches with published C* above 5 (18 of 24 Classic and 31 of 48 SpyderCHECKR) and check the rest for casts separately. As a working screen for washed out or exaggerated colours, require a median ratio of rendered to reference C* between 0.70 and 1.30 and each coloured patch between 0.50 and 1.50. Check balanced grey ramps through both curves and inspect native crops for visible faults. A cast in the scene's As Shot white can still affect Colour.

The [earlier measurements](#paired-chart-measurements) describe the files, exclusions, registration and exposure normalisation. For Colour the reference is a separate untouched import using Adobe Color, As Shot and default detail. These imports are distinct from the controlled Adobe Color comparisons of whole photographs. All charts had been inspected before this run. Neither the DPReview nor the c’t files supplied coefficients.

### Where the hue changes

The following measurements through [Whole photographs](#whole-photographs) describe `9f75ae1`, before the sky and exposure changes above.

The previous curve mapped the lowest and highest channels and interpolated the middle one. It could increase saturation even though it preserved the ordering and relative spacing of RGB channels. Sample 50,000 positions per frame as below. Select Adobe Color pixels with L* above 30, C* above 20 and hue between 240° and 292°. Median Lab hue moved by at most 0.2° through the old curve on the GR III dunes, iPhone main and 5D IV. The 5D IV gamut treatment changed it by about 0.2°. The difference from Adobe Color was already there before tone.

On the published daylight sky patch, the earlier 5D IV Colour error was −5.6° and Adobe Color was −12.4°. On the GR III they were −11.0° and −11.4°. A shift towards cyan to match Adobe would move those patches further from their targets. This cannot establish the true hue of a photographed sky. No extra warmth or fixed hue rotation was added.

The curve now blends half way towards a common RGB gain where the original channel range grows faster than luminance. Both endpoints of the blend have the same linear Y. It retains the original shoulder where the range is already contracting. Applying only the common gain there too would risk clipping. We rejected a trial with full luminance scaling in the shadows and gamut compression on every camera. It lost chroma and increased the ZR cyan error. This measurement predates removal of the Q3 and 5D IV gamut treatment. The white taper depends on a positive file baseline and stays fixed when the exposure slider crosses zero.

### Results by camera and light

Numbers 9591–9600 are the Nikon ZR sequence under one light. D and L indicate daylight and low light in the studio. The 19 Adobe Standard pairs repeat exactly. Of 19 Adobe Color imports, 17 repeat exactly across the whole frame. Both R6 III frames differ outside the patch comparison. All 48 of their RGB patch medians repeat exactly. Use those two for patch evidence only. Seventeen of the 19 flowstate charts still need the [diagnostic crop](#paired-chart-measurements).

Neutral errors in ΔE00. The first four measures include the grey correction.

| Frame | Neutral mean | Max | Standard mean | Max | Neutral As Shot mean | Max | Standard As Shot mean | Max |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 9591 | 2.06 | 5.34 | 3.63 | 7.15 | 3.19 | 5.60 | 4.18 | 7.57 |
| 9592 | 2.02 | 5.22 | 3.61 | 7.10 | 3.13 | 5.58 | 4.14 | 7.53 |
| 9593 | 2.11 | 5.41 | 3.63 | 7.16 | 3.21 | 5.58 | 4.18 | 7.59 |
| 9594 | 2.03 | 5.20 | 3.61 | 7.12 | 3.15 | 5.56 | 4.15 | 7.55 |
| 9595 | 2.01 | 5.22 | 3.62 | 7.12 | 3.11 | 5.56 | 4.13 | 7.55 |
| 9596 | 2.01 | 5.22 | 3.59 | 7.10 | 3.11 | 5.54 | 4.10 | 7.54 |
| 9597 | 1.98 | 5.06 | 3.58 | 7.14 | 3.06 | 5.49 | 4.09 | 7.56 |
| 9598 | 1.99 | 5.16 | 3.59 | 7.12 | 3.08 | 5.41 | 4.11 | 7.53 |
| 9599 | 2.00 | 5.20 | 3.59 | 7.15 | 3.09 | 5.50 | 4.12 | 7.54 |
| 9600 | 2.06 | 5.34 | 3.64 | 7.18 | 3.15 | 5.56 | 4.17 | 7.59 |
| 5D IV Spyder | 2.64 | 4.89 | 4.07 | 8.24 | 2.61 | 4.94 | 4.08 | 8.38 |
| 5D IV D | 1.48 | 3.02 | 3.14 | 7.05 | 1.63 | 3.19 | 3.13 | 7.27 |
| 5D IV L | 4.44 | 11.03 | 5.24 | 12.41 | 10.03 | 16.51 | 10.53 | 18.22 |
| GR III D | 3.19 | 6.21 | 4.48 | 8.78 | 3.21 | 6.13 | 4.46 | 8.80 |
| GR III L | 4.14 | 8.85 | 5.00 | 10.49 | 9.21 | 15.61 | 10.84 | 18.10 |
| R6 III D | 1.37 | 3.33 | 2.69 | 5.47 | 1.39 | 3.69 | 2.73 | 5.46 |
| R6 III L | 3.74 | 11.02 | 4.82 | 7.93 | 8.13 | 15.39 | 8.96 | 14.02 |
| α7 IV D | 1.64 | 3.16 | 3.68 | 6.09 | 1.66 | 3.19 | 3.70 | 6.04 |
| α7 IV L | 4.16 | 9.35 | 5.12 | 11.31 | 7.98 | 14.10 | 9.25 | 16.40 |

Colour hue in degrees and the ratio of Colour to published chroma. All ratios are dimensionless.

| Frame | Colour mean ° | Max ° | Adobe Color mean ° | Max ° | Min C ratio | Median | Max |
|---|---:|---:|---:|---:|---:|---:|---:|
| 9591 | 3.17 | 6.19 | 3.59 | 7.02 | 0.77 | 1.09 | 1.27 |
| 9592 | 3.06 | 6.37 | 3.50 | 7.09 | 0.77 | 1.10 | 1.27 |
| 9593 | 3.08 | 6.22 | 3.53 | 7.03 | 0.77 | 1.09 | 1.27 |
| 9594 | 3.05 | 6.15 | 3.53 | 7.14 | 0.77 | 1.10 | 1.26 |
| 9595 | 3.04 | 6.33 | 3.48 | 7.18 | 0.77 | 1.10 | 1.27 |
| 9596 | 2.97 | 6.31 | 3.47 | 7.35 | 0.77 | 1.10 | 1.26 |
| 9597 | 2.97 | 6.36 | 3.45 | 7.19 | 0.77 | 1.10 | 1.27 |
| 9598 | 3.04 | 6.17 | 3.52 | 7.06 | 0.77 | 1.10 | 1.27 |
| 9599 | 2.95 | 6.67 | 3.46 | 7.49 | 0.77 | 1.10 | 1.26 |
| 9600 | 3.04 | 6.45 | 3.52 | 7.15 | 0.77 | 1.09 | 1.27 |
| 5D IV Spyder | 2.98 | 9.40 | 3.85 | 14.60 | 0.43 | 1.00 | 1.20 |
| 5D IV D | 2.15 | 5.61 | 3.69 | 12.38 | 0.69 | 0.99 | 1.13 |
| 5D IV L | 13.28 | 43.98 | 13.53 | 45.61 | 0.27 | 0.72 | 1.49 |
| GR III D | 2.67 | 10.25 | 4.47 | 11.41 | 0.69 | 0.89 | 1.03 |
| GR III L | 13.63 | 40.64 | 14.50 | 42.98 | 0.24 | 0.84 | 1.29 |
| R6 III D | 2.20 | 5.59 | 1.64 | 5.93 | 1.00 | 1.10 | 1.23 |
| R6 III L | 10.98 | 36.07 | 11.52 | 38.34 | 0.56 | 1.01 | 1.38 |
| α7 IV D | 2.55 | 7.04 | 4.44 | 9.13 | 0.88 | 1.04 | 1.15 |
| α7 IV L | 9.57 | 27.34 | 11.97 | 35.04 | 0.40 | 0.96 | 1.31 |

The earlier Colour cleared both hue limits on 16 frames. The additional passes are the GR III and R6 III in low light. Low light remains warm on all four studio bodies. Mean As Shot C* on the nominal grey patches ranges from 10.82 to 15.31. The minimum chroma ratio falls below half on the 5D IV SpyderCHECKR and on the low-light 5D IV, GR III and α7 IV. The R6 III low-light maximum Neutral error fell from 14.27 to 11.02. An initial trial adapting back through the inverse camera matrix still clipped blue in patch 12. Direct [spectral forward matrices](#sources-and-reproduction-of-the-four-measured-pairs) removed that clip. The remaining maximum is patch 15. The R6 II is still a donor.

### Exposure and temperature

Use the neighbouring-step and ramp checks from `Scripts/develop_sweep.py` at `10682ca` on the prepared profile output. Take a 64 × 24 regular grid of camera samples per file. Run 201 steps from −5 to +5 EV at As Shot and 961 steps from 2000 to 50000 K at zero tint and 0 EV. On nine files covering the seven bodies and all three linear phone modules, neither profile tripped the slider jump check in 10,458 settings each. This checks one control at a time.

Separately scale grey, foliage, blue light, sunset, skin and neon camera triplets by the capture white. Quantise to 16 bits at 1024 levels and render at −5, −2, 0, +2 and +5 EV. Monochrome cleared 270 ramps. Colour flagged six slight grey casts and one Q3 blue reversal, all at +5 EV. Peak grey C* there was 0.77 across the nine files. No banding flag fired. Among neighbours with both L* and C* above 10, 16 Colour hue changes exceeded 5°. Increasing to 65,536 levels removed both iPhone main jumps at 0 EV. At +5 EV its largest change was 34° near black, between steps 7 and 8 counting from zero. A smooth slider response does not guarantee a smooth gradient at this gain.

At native size the two GR III people scenes show skin and green lighting without obvious bands. The saturated blue sign clips and looks violet at the edge. The sunset check is synthetic. No new steps were obvious in the sampled skies. The two iPhone telephoto details retained all 26,492 bright pixels from the earlier sRGB8 crops exactly, selecting pixels with all three channels at least 200. Sony green median C* fell from 35.3 to 30.2 against 27.9 in Adobe Color, selecting reference hues from 95° to 155° with C* above 15. The corresponding R6 III green hue is 128.5° against 129.0°.

### Whole photographs

Controlled Adobe Color, 0 EV, As Shot. All 99 registration tiles aligned. Mean and p95 are ΔE00. Seven means improved from `9071ea8`. All three phone means and the R6 III mean worsened. Before and after, 0/11 passed mean below 1, p95 below 3 and linear Y SSIM above 0.99 together. This trial changes no app default.

| Frame | Mean before | Mean after | p95 before | p95 after | Y SSIM before | Y SSIM after |
|---|---:|---:|---:|---:|---:|---:|
| GR III dunes | 2.6906 | 2.4312 | 4.8236 | 4.1952 | 0.99000 | 0.99000 |
| Q3 B | 2.9288 | 2.4889 | 5.7677 | 5.1136 | 0.98286 | 0.98188 |
| GR III wall | 2.3674 | 2.0258 | 3.9900 | 3.4827 | 0.99113 | 0.99113 |
| Q3 C | 3.6213 | 3.2351 | 6.3633 | 5.7450 | 0.98208 | 0.98117 |
| iPhone main | 4.6259 | 5.1782 | 6.4302 | 6.6136 | 0.99807 | 0.99807 |
| iPhone ultra wide | 2.7414 | 3.9206 | 5.1327 | 5.4020 | 0.99875 | 0.99875 |
| iPhone telephoto | 4.2068 | 4.3197 | 5.8673 | 5.5677 | 0.99357 | 0.99357 |
| ZR | 2.4420 | 2.3067 | 4.1656 | 3.7063 | 0.99181 | 0.99181 |
| 5D IV | 1.5810 | 1.5013 | 3.0118 | 3.1389 | 0.99729 | 0.99696 |
| α7 IV | 3.0339 | 2.2021 | 5.2259 | 3.9127 | 0.99294 | 0.99198 |
| R6 III | 2.2460 | 2.2939 | 4.0276 | 3.7372 | 0.98043 | 0.98149 |

## Previous test against the printed chart

Before the revised test, 18 of 19 frames met the two Neutral error limits at As Shot. Only five also passed on greys and inspection. All 19 failed after applying the previous Colour curve. These measurements retain the earlier method for comparison.

A pass requires both mean and maximum patch ΔE00 at most those of Lightroom Classic's Adobe Standard on the same exposure, neutral greys and no visible defect at native size. We used a working limit of 2 Lab units for the mean Euclidean distance from the reference greys in the a\*, b\* plane. The target is the printed grey's nominal colour, which may itself have a slight tint. The matrix also has to preserve a perfectly balanced grey ramp. The neutral test uses the camera transform before the Colour curve. A pass applies only to the tested file mode and lighting.

| Camera | Evidence | Decision |
|---|---|---|
| Leica Q3 | Only JPEG chart examples in the sample index | Unverified |
| Ricoh GR III | Daylight passes. Low light has a warm cast. | Fail |
| iPhone 18 Pro | Three linear DNG modules, no chart | Unverified |
| Canon EOS 5D Mark IV | Both the SpyderCHECKR and daylight studio pass. Low light fails on greys. | Fail |
| Canon EOS R6 Mark III | Daylight passes. Low light misses mean, maximum and greys. | Fail |
| Sony α7 IV | Daylight passes. Low light misses on greys. | Fail |
| Nikon ZR | All ten beat both patch errors. All ten show a greater grey cast than Adobe Standard. | Fail |

### Paired chart measurements

Use Lightroom Classic 16.1 build 202612111216, process 15.4. Select Adobe Standard, As Shot, 0 EV, all adjustments and detail at zero, optional lens corrections off. Verify the settings after import and after returning from +1 EV. All 19 neutral pairs repeated exactly in ProPhoto RGB16. The [DPReview studio](https://www.dpreview.com/image-comparison) GR III copies had saved process 11 edits. The first run stopped there. For a fresh import remove only the Camera Raw properties from the copies' TIFF XMP packet. Verify identical decoded mosaics and As Shot gains. The Sony files identify themselves as MODEL-NAME. Use the source index for the body. The Nikon [photographer's sequence](https://github.com/storytold/lightcraft/issues/2108) uses one 5600 K setup. We had inspected every chart before this test.

Apple RAW uses its own camera colour with the supported adjustments zeroed. Reuse the 18 earlier Apple patch sets and render the SpyderCHECKR anew. flowstate uses the shared profile stage for all 19. Two 5D IV files rendered end to end, the SpyderCHECKR and daylight studio scene. For the other 17, a private measurement supplied the visible RGGB crop via LibRaw and interpolated it with the Zig Bayer kernels, without the native lens warp. This tests the colour stage. It gives no decoder or geometry pass. A parser check at `9ee08f3` covered all eight studio files and TSA_9591. The low-light 5D IV passed parsing but failed reconstruction. Preparation rejected the GR III DNGs, Sony directories, R6 III lenses and ZR metadata. Ten non-target studio RAWs, two Z9s, JPEGs and the separate c’t series are outside this comparison.

Take median RGB inside each patch. For studio and Nikon, project the 24 centres onto each crop, sampling squares of radius 6 pixels at a reference width of 1100, scaled to native resolution. For [raw.pixls.us 983](https://raw.pixls.us/) use the 48 central 100 × 100 squares [described below](#independent-rendering-checks). Convert to linear XYZ. For each render take the median of the three ratios of reference Y to rendered Y on patches 20–22 or E2–E4 for the SpyderCHECKR. Multiply every XYZ triplet in that render by this single factor. Include these patches in the reported errors. Do not clip after scaling. Compare in D50 Lab with the [post-2014 Classic](https://www.xrite.com/service-support/new_color_specifications_for_colorchecker_sg_and_classic_charts) and the first [SpyderCHECKR 48 dataset](https://github.com/darktable-org/darktable/blob/master/src/common/colorchecker.h#L191). Treat the latter as D50. The studio chart edition and actual lamp spectra are unverified.

The published colours and ProPhoto comparison share a D50 reference white. Invert the interpolated camera matrix and adapt the scene white to D50 by Bradford. Retain the camera's As Shot error. A separate check adapts the median rendered grey chromaticity and the target grey chromaticity to a common white by Bradford. For the low-light R6 III that reduces mean error from 9.467 to 5.302, still above Adobe Standard’s 4.818 after the same correction. White balance alone does not account for the whole error.

Mean and Max are ΔE00. Grey is the mean neutral residual in Lab units across patches 19–24 or D1–E6. Max is the worst individual patch. D and L denote studio daylight and low light. Colour includes the default tone treatment. No patches were dropped.

| Frame | Adobe Standard mean | Max | Grey | Apple RAW mean | Max | Grey | Neutral mean | Max | Grey | Colour mean | Max | Grey |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| TSA_9591 | 4.184 | 7.575 | 2.418 | 6.240 | 10.078 | 3.467 | 3.188 | 5.599 | 3.246 | 7.444 | 11.858 | 3.712 |
| TSA_9592 | 4.141 | 7.529 | 2.403 | 6.204 | 10.023 | 3.437 | 3.133 | 5.580 | 3.196 | 7.423 | 11.784 | 3.627 |
| TSA_9593 | 4.176 | 7.588 | 2.464 | 6.239 | 10.018 | 3.538 | 3.214 | 5.583 | 3.267 | 7.428 | 11.831 | 3.749 |
| TSA_9594 | 4.154 | 7.554 | 2.432 | 6.225 | 10.019 | 3.447 | 3.154 | 5.561 | 3.216 | 7.408 | 11.750 | 3.693 |
| TSA_9595 | 4.133 | 7.548 | 2.400 | 6.213 | 10.045 | 3.428 | 3.112 | 5.561 | 3.180 | 7.414 | 11.804 | 3.633 |
| TSA_9596 | 4.098 | 7.538 | 2.420 | 6.191 | 10.017 | 3.462 | 3.115 | 5.536 | 3.194 | 7.385 | 11.754 | 3.677 |
| TSA_9597 | 4.093 | 7.556 | 2.366 | 6.166 | 9.937 | 3.373 | 3.063 | 5.489 | 3.123 | 7.381 | 11.748 | 3.556 |
| TSA_9598 | 4.109 | 7.532 | 2.376 | 6.182 | 9.963 | 3.367 | 3.084 | 5.406 | 3.130 | 7.386 | 11.733 | 3.585 |
| TSA_9599 | 4.115 | 7.542 | 2.354 | 6.193 | 10.059 | 3.365 | 3.088 | 5.498 | 3.098 | 7.381 | 11.808 | 3.546 |
| TSA_9600 | 4.174 | 7.590 | 2.412 | 6.215 | 10.040 | 3.420 | 3.150 | 5.559 | 3.167 | 7.433 | 11.872 | 3.621 |
| 5D IV Spyder | 4.082 | 8.380 | 1.223 | 5.157 | 10.067 | 1.216 | 2.611 | 4.942 | 0.818 | 4.877 | 11.918 | 1.240 |
| 5D IV D | 3.131 | 7.272 | 0.928 | 3.907 | 6.866 | 1.198 | 1.626 | 3.194 | 0.986 | 3.484 | 7.089 | 1.229 |
| 5D IV L | 10.528 | 18.220 | 16.391 | 12.482 | 22.256 | 20.410 | 10.027 | 16.508 | 16.953 | 11.381 | 18.142 | 21.403 |
| GR III D | 4.465 | 8.803 | 0.730 | 4.994 | 8.507 | 0.896 | 3.207 | 6.134 | 0.613 | 5.575 | 10.966 | 0.872 |
| GR III L | 10.845 | 18.105 | 17.813 | 13.218 | 21.351 | 22.160 | 9.210 | 15.613 | 15.497 | 12.884 | 18.250 | 20.948 |
| R6 III D | 2.728 | 5.464 | 0.795 | 4.420 | 8.457 | 0.899 | 1.660 | 3.655 | 0.859 | 5.863 | 9.522 | 0.921 |
| R6 III L | 8.960 | 14.022 | 12.002 | 11.741 | 20.842 | 15.307 | 9.467 | 16.114 | 13.807 | 12.828 | 17.515 | 17.759 |
| α7 IV D | 3.700 | 6.042 | 0.720 | 4.108 | 6.813 | 0.761 | 1.764 | 3.913 | 0.654 | 4.508 | 7.906 | 0.819 |
| α7 IV L | 9.248 | 16.401 | 13.314 | 11.830 | 22.996 | 17.066 | 8.356 | 14.997 | 13.207 | 11.387 | 16.491 | 17.020 |

### What the previous fits predict

The [ZR daylight fit](#nikon-zr-daylight-chart) used twelve colours from TSA_9591. On all 24 patches with the common exposure rule its mean was 2.631 to 2.793 and worst 5.351 to 5.531. These beat Adobe Standard on every frame. **Fail** on greys at 3.073 to 3.215 against 2.354 to 2.464. The earlier results near 1 also corrected illumination across the wall, balanced on the chart and scored only six colours.

The [R6 III studio estimate](#shared-studio-scene) used separate fits per light. **Pass** for daylight patch errors at 1.449 mean and 3.649 maximum, with grey residual 0.857. **Fail** in low light at 8.715 mean, 16.356 maximum and grey residual 13.190. The daylight result cannot qualify the other light. Neither private fit supplies coefficients to the app.

We tried dual-illuminant spectral donors, then a private hue and saturation correction on the failing charts. Fit a complex multiplier on `a* + i b*` with Gaussian weights in `a*, b*` (width 20, ridge penalty 25 towards identity). Leave L* and exact neutral unchanged. Fit twelve colours and exposure greys 20–22. Reserve colours 1, 4, 7, 10, 13 and 16 and greys 19, 23 and 24. Fit TSA_9591 once and each low-light studio file separately. No Lightroom pixels entered either fit.

The ZR trial reached means 1.627 to 1.788, maxima 3.224 to 3.341 and grey residuals 1.742 to 1.818. The six reserved colours averaged 1.943 to 2.122. This passes the patch checks on one setup only. The trial has no native-size rendering sign-off. The R6 III low-light mean fell to 3.807 and maximum to 9.608, but nearby colours reversed order. At L* 55, sample the `a*, b*` plane from −80 to 80 by one. Of 13,608 points inside sRGB before and after correction, 210 had negative local Jacobian determinant. The same check found reversals on the three other studio fits. Reject the correction. The [photographer](https://github.com/storytold/lightcraft/issues/2108) permits project development. Rights to distribute fitted coefficients are unclear for this sequence and the DPReview studio files. None of these fits or photographs is distributed.

### Current Colour response

Use the embedded A/D65 pair for Q3, GR III and each linear iPhone module. Read the coefficients from the photograph. The measured 5D IV and α7 IV pairs and provisional [R6 II](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Canon_EOS_R6m2_380_780_5.json) and [Z f](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Nikon_Z_f_380_780_5.json) donors use the [same source and licences](#sources-and-reproduction-of-the-four-measured-pairs). Neither donor establishes sensor identity. All four pairs reproduce from the spectra alone.

Use the file baseline where present. For Colour, apply the camera exposure offset before the common power and knee curve. With gain g = 2 raised to the offset in stops, use g x / (1 + (g − 1) x). This retains white and approaches gain g near black. The 5D IV and α7 IV have +⅓ EV for their full-range codes. Other offsets are zero. An indiscriminate lift also brightened the R6 III and ZR and worsened both controls. A straight multiplier clipped additional sky on the α7 IV. For a positive file baseline, taper weak highlight casts towards the toned luminance once the weakest linear ProPhoto channel exceeds half scale. Preserve saturated colours with a channel spread of a third or more. This earlier measurement used Q3 and 5D IV gamut compression, since removed.

The following historical results predate the [saturation change](#where-the-hue-changes) and the two forward pairs. The eleven [public frames](#public-frame-comparisons) check the original tone change against Adobe Color. All 99 registration tiles aligned. No frame cleared mean ΔE00 < 1, p95 < 3 and linear Y SSIM > 0.99 together. These are full-frame comparisons and separate from the chart decision. We tuned exposure on the 5D IV and α7 IV and the white treatment on all three phone modules. The R6 III and ZR helped reject the wider exposure change. All frames were previously inspected.

| Frame | Mean ΔE00 before | Mean ΔE00 after | p95 ΔE00 before | p95 ΔE00 after | Y SSIM before | Y SSIM after |
|---|---:|---:|---:|---:|---:|---:|
| 5D IV Spyder | 3.9861 | 1.5810 | 6.7954 | 3.0118 | 0.96186 | 0.99729 |
| α7 IV | 4.1269 | 3.0339 | 6.2575 | 5.2259 | 0.96932 | 0.99294 |
| iPhone main | 4.6277 | 4.6259 | 6.4302 | 6.4302 | 0.99807 | 0.99807 |
| iPhone ultra wide | 2.7417 | 2.7414 | 5.1327 | 5.1327 | 0.99875 | 0.99875 |
| iPhone telephoto | 4.2122 | 4.2068 | 5.8673 | 5.8673 | 0.99357 | 0.99357 |

Q3 B/C and both GR III scores stayed unchanged. With the provisional pairs the R6 III and ZR average 2.246 and 2.442 respectively, unchanged by the tone adjustment. The [earlier private fits](#public-frame-rerun-with-experimental-matrices) scored better at 2.131 and 2.293. Neither previously had an independent camera profile in this stage.

Sample 50,000 pixels per frame without replacement (NumPy default generator, seed 161). Use the neutral render to select shadows with 0.005 < linear Y < 0.04 and whites with all linear ProPhoto channels between 0.5 and 0.995 and spread below 15% of their mean. Measure mean lightness in the shadows and mean chroma in the whites on the two Colour renders.

| Frame | Quantity | Pixels | Before | After |
|---|---|---:|---:|---:|
| 5D IV Spyder | Shadow L* | 18467 | 14.226 | 18.070 |
| α7 IV | Shadow L* | 12834 | 16.849 | 21.198 |
| iPhone main | White C* | 1352 | 0.996 | 0.826 |
| iPhone ultra wide | White C* | 234 | 1.144 | 0.934 |
| iPhone telephoto | White C* | 302 | 1.907 | 1.629 |

Count pixels turning pure white in all three 16-bit channels compared with the earlier Colour. The straight gain added 193,380 on the α7 IV. With the white endpoint fixed this fell to 370 of 32,741,376. On the 5D IV it fell from 137 to zero of 30,105,600. The remaining sky is still blown out around the Sony leaves. Phone white chroma fell on all three modules. Mean ΔE00 improved slightly and p95 was unchanged. The largest fall in phone SSIM was below 0.000000003.

At 100% the 5D IV sky is smooth. Sony foliage is still strongly yellow-green. The R6 III railings and ZR wall retain texture. The phone telephoto still looks warm and the white treatment cannot restore lost reflection detail. We saw the warm cast in the low-light chart crops and no new discontinuities in the five passing neutral crops. These spot checks do not establish accurate skin colour.

The exposure change improved both studio scenes on each affected body but increased the SpyderCHECKR Colour mean from 4.716 to 4.877 and maximum from 10.688 to 11.918. The neutral transform was unchanged.

## Earlier curve and gamut measurements

These measurements predate the current exposure and white treatment. Only Q3 B Monochrome passed the earlier Lightroom comparison, on a shoot used for tuning. Colour passed 0/9. The [gamut adjustment](#what-changes-when-tone-moves) improved all three affected frames. The [independent rendering checks](#independent-rendering-checks) found lower chart error and less hue drift than Lightroom on one 5D IV photograph, with noisier shadow colour.

The original curve comparison below runs from `49b6830` to `591f6c3`, before the gamut adjustment. Each shoot has equal weight. We averaged the individual frame statistics within each shoot first, including the frame percentiles.

| Split | Profile | Mean ΔE00 before | Mean ΔE00 after | p95 ΔE00 before | p95 ΔE00 after | Tone before | Tone after | Passed after |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Held back | Colour | 6.007 | 3.452 | 9.940 | 5.353 | 4.705 | 1.889 | 0/5 |
| Held back | Monochrome | 5.451 | 3.757 | 10.653 | 7.091 | 5.451 | 3.757 | 0/5 |
| Tuning | Colour | 5.542 | 3.518 | 10.543 | 6.888 | 4.610 | 2.380 | 0/4 |
| Tuning | Monochrome | 4.595 | 2.006 | 9.736 | 4.459 | 4.595 | 2.006 | 1/4 |

Colour’s largest mean component is still lightness on the 5D IV and α7 IV. Hue now dominates on all three phone modules. Changing the curve alone raised the weighted hue term on every Colour frame. It remains smaller than Apple RAW on eight of nine, with the telephoto the exception. The camera matrices did not change. Changing tone on the channel extrema can also change the resulting Lab hue and chroma.

The [independent camera checks](#camera-calibration-from-public-measurements) use public targets and measured spectra. The R6 Mark III and ZR still lack a verified calibration.

These measurements predate the switch to Colour. Lightroom is a rendering target. Agreement with its profiles does not establish physical accuracy.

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

Call `sg_raw_prepare`, optionally `sg_raw_reduce`, then [`sg_raw_profile_linear`](#wide-colour-and-delivery) for editable floats or `sg_raw_profile` for opaque ProPhoto RGBA16. Release each handle with `sg_raw_release`. Pass a final pointer to zero-initialised `sg_raw_settings` for As Shot at 0 EV. Both selections share camera samples, exposure from −5 to +5 EV and optional custom white balance from 2000 to 50000 K with tint from −150 to +150. The selection determines Monochrome. Initialise the sliders with `sg_raw_as_shot` and a null profile of length zero. The iPhone uses the DNG matrices even if the Apple profile name or gain map is unavailable. For TIFF, pass the output dimensions from `sg_develop_size` to `sg_raw_profile`. The linear entry point requires dimension-preserving edits. Call `sg_raw_pick_white` with an upright pixel before crop and turns. It measures the unbalanced camera samples even when showing Monochrome. Only DNGs supply a file baseline. A missing baseline counts as zero. A missing camera calibration returns an error.

- `SG_COLOUR` uses the [exposure and highlight treatment](#current-colour-response) and a curve with power 1.75 and knee 0.074. All seven use the [same destination mapping](#wide-colour-and-delivery) after edits.
- `SG_MONOCHROME` uses Colour's linear ProPhoto luminance and the original hues for B&W Mix. Grading and grain follow. No local contrast pass runs at either size.

Both profiles start with Colour's camera step. Raise exposed input x to the power p to obtain y. Return `(1 + knee) × y / (knee + y)`. This fixes black and white. The shared stage maps the darkest and lightest channels and keeps the middle channel’s relative position. Colour then limits the saturation increase [as described above](#where-the-hue-changes).

For decoded JPEG, HEIC, PNG and TIFF, use `sg_develop_defaults` and set `black_and_white` for Monochrome. Linear ProPhoto input already supplies the base. Colour is unchanged. The same settings select the Metal preview on both RAW and finished pictures. For RAW export pass the selection to `sg_raw_profile` explicitly.

`sg_map_profile` resolves a saved name, XMP name and group, camera profile, greyscale flag and monochrome table indication. Monochrome takes precedence. Everything else maps to Colour, including Soft, Standard, Vivid and unknown names. `sg_preset_read` uses the same decision and keeps the original name for a replacement notice. These are engine entry points. Catalogue migration and the app menu are separate work.

The DNG solve interpolates in reciprocal temperature, inverts the camera matrix and adapts the scene white to D50 with Bradford. For the already balanced iPhone pixels, infer the illuminant from reciprocal AnalogBalance and omit the second white division. The common profile deliberately leaves the Apple spatial gain and curve out. The separate embedded Apple default remains available.

### Sources and reproduction of the four measured pairs

`Scripts/camera_matrices.py` reads [rawtoaces-data at e9b8503](https://github.com/AcademySoftwareFoundation/rawtoaces-data/tree/e9b8503cf8a0641f40e5345d9757bde60c15f423/data). Weta Digital measured the [5D Mark IV](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Canon_EOS_5D_Mark_IV_380_780_5.json) and [ILCE-7M4](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Sony_ILCE-7M4_380_780_5.json) responses and both [donors](#current-colour-response). The measurements and scitech’s [190 reflectances](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/training/training_spectral.json) carry [Apache 2.0](rawtoaces-LICENSE.txt). The observer is the International Commission on Illumination (CIE), Vienna, 2019, [CIE 1931 colour-matching functions](https://doi.org/10.25039/CIE.DS.xvudnb9b), as supplied in that revision’s cmf_1931.json under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

Sample 380 to 780 nm every 5 nm. Integrate each patch against the sensor and observer under two Planck radiators, 2856 K and 6504 K. These approximate the temperature endpoints. The latter lacks daylight’s spectral structure. Fit camera RGB to XYZ by least squares subject to mapping the perfect diffuser exactly, then invert. These matrices still determine white balance for all four. Two frames failed the revised Neutral test with this method, the low-light α7 IV and R6 III. For these two bodies, fit a separate pair of forward matrices from the same measurements. Integrate the camera response under standard A and D65, normalise each channel to the diffuser, and regress directly to D50 XYZ for the same 190 reflectances. Read A, D65 and D50 from [Colour 0.4.4](https://colour.readthedocs.io/en/v0.4.4/generated/colour.SDS_ILLUMINANTS.html) at 5 nm. Normalise each matrix to the D50 white and interpolate in reciprocal temperature. Only the resulting 3 × 3 coefficients are stored. Keep the source notices with any distribution. No Lightroom images enter this computation.

```sh
python3 -m pip install "colour-science==0.4.4"
python3 Scripts/camera_matrices.py /path/to/rawtoaces-data/data
python3 -m unittest Scripts.test_camera_matrices
Scripts/zig.sh test -j3
```

## Camera calibration from public measurements

**No new camera matrix qualified.** The R6 Mark III and ZR files checked had white balance gains but no proven mapping to XYZ. The [shared studio scene](#shared-studio-scene) and [ZR chart](#nikon-zr-daylight-chart) now allow estimates for both. Neither has verified exact sensitivity measurements. Related bodies serve only as cross-checks or measured donors. Different seasons and illumination rule out treating the recurring [dkamera street views](https://www.dkamera.de/testbericht/nikon-zr/beispielaufnahmen.html) as a studio. A JPEG includes white balance and creative rendering. Use it only to flag gross colour disagreements.

For the R6 Mark III and ZR ISO 100 control frames below, sample every eighth pixel in each direction. Treat embedded JPEGs as sRGB for this weak check because they lack an ICC profile. Compare rounded mean RGB codes with the two available renders. The ZR JPEG (141, 148, 150), Lightroom (146, 148, 149) and Apple (142, 146, 148) all lean blue. On the R6 III, the JPEG (92, 103, 84) is brighter than Lightroom (70, 77, 63) and Apple (75, 84, 68). All three lean green. Neither JPEG supplies training data.

### Ranking without Lightroom

Compare camera RGB with observer XYZ, adapted to D50 by Bradford. Divide channels by their respective white responses. Fit a 3 × 3 linear map by least squares on red minus green and blue minus green with the green column constrained to give exact white. No offsets, tone curves or hue corrections. Evaluate ΔE00 on held-out surfaces. The mean < 1 and p95 < 3 limits are screening criteria here. Patches cannot establish image SSIM.

First simulate a known light using the measured sensors above, the [CIE D65 spectrum](https://colour.readthedocs.io/en/v0.4.7/generated/colour.SDS_ILLUMINANTS.html) and the [N. Ohta ColorChecker reflectances](https://colour.readthedocs.io/en/v0.4.7/generated/colour.SDS_COLOURCHECKERS.html). Integrate at 5 nm. Fit physics on the separate 190 surfaces. Fit chart and bridge on 16 of the 24 patches. The bridge predicts XYZ through the other sensor's physics fit. Hold out patches 1, 4, 7, 10, 13, 16, 19 and 22. Rank by mean error on the same eight patches per body.

| Method | 5D IV mean | 5D IV p95 | α7 IV mean | α7 IV p95 |
| --- | ---: | ---: | ---: | ---: |
| Exact sensor measurements | 0.760 | 1.858 | 0.561 | 1.472 |
| Direct chart | 0.879 | 2.400 | 0.711 | 1.966 |
| Camera bridge | 0.898 | 2.449 | 0.756 | 2.142 |

A fourth route, a documented maker matrix, is a control where available. It cannot be ranked on these two sensors. Using the GR III DNG's D65 matrix to **simulate** a third sensor, the chart recovers its response exactly and the 5D IV bridge misses by 0.212 mean. This checks the algebra only. Changing light matters. With the α7 IV D65 physics matrix frozen and only white balance updated, mean error on all 24 patches reaches 2.565 under A and 1.971 under FL11.

### Can we recover a real GR III?

Use the [GR III](https://foto-download.heise.de/df1904/html/kameras.htm) and [α7 IV](https://foto-download.heise.de/df2201/html/kameras.htm) c’t studio RAWs at ISO 100. LibRaw 0.22.1 supplied mosaics, black levels, crop and CFA layout only. Take medians of red, first green and blue sites in central 80 × 80 squares. Divide by the median channel response per unit reference Y on patches 20–22. Use [X-Rite D50 Lab values after November 2014](https://colour.readthedocs.io/en/v0.4.7/generated/colour.CCS_COLOURCHECKERS.html). The edition and lamp are uncertain. The grey row gives estimates of 4344 K and 4818 K through the respective profiles, so identical illumination is unproven.

Fit on 12 coloured patches, holding out numbers 1, 4, 7, 10, 13 and 16. Keep the GR III camera profile out of both fits. Compare each prediction with the reference patches and separately with the DNG's adapted A/D65 solution at the same white. The bridge uses the α7 IV spectral calibration on the corresponding patches. The palette uses 11 additional paint blobs sampled in 40 × 40 squares.

| GR III prediction | Patch mean | Patch p95 | Against DNG mean | Against DNG p95 | Palette against DNG mean |
| --- | ---: | ---: | ---: | ---: | ---: |
| Embedded matrix | 3.268 | 5.334 | — | — | — |
| Chart | 5.784 | 10.021 | 6.107 | 10.722 | 5.852 |
| Bridge | 6.067 | 9.634 | 6.294 | 10.320 | 6.259 |

The α7 IV physics control scored 1.445 mean and 2.554 p95 on its six patches. Neither GR III fit recovered the camera at ISO 400, 1600 or 6400 either. Both missed by over 6 mean at each ISO. Substituting the earlier chart edition also left both above 6 mean against the DNG. On separate scenes, sample one Bayer cell every 40 pixels, balance per file, discard non-positive or clipped triplets and compare the **fixed studio transforms** on the resulting colours. This tests extrapolation independently of illuminant estimation.

| GR III scene | Cells used | Cells omitted | Chart mean | Chart p95 | Bridge mean | Bridge p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Dunes, 3115 | 15,251 | 0 | 3.200 | 6.530 | 3.099 | 6.301 |
| Mural, 39 | 15,248 | 3 | 2.295 | 4.762 | 2.201 | 4.870 |

A second physical chart, the 5D IV SpyderCHECKR below, also failed transfer. Normalise on E1–E3, fit F–H and hold out A–D. The fitted matrix missed those 24 patches by 3.113 mean and 4.451 p95. The measured sensor integrated under an approximate D50 light missed by 2.828 and 3.791. Neither a passing simulation nor the presence of a chart proves a real camera calibration. Prioritise exact sensitivity data or documented maker matrices before revisiting the two missing cameras.

### Shared studio scene

**The bridge recovered three of six camera and lighting combinations.** It recovered the α7 IV under both lights and the 5D IV under the warmer light. The GR III missed under both lights. Each combination needs mean ΔE00 below 1 and p95 below 3 on each reserved region. This checks agreement with an existing camera transform. It cannot establish image SSIM or the accuracy of the transform itself.

Use the two [DPReview studio scenes](https://www.dpreview.com/image-comparison) labelled Daylight and Lowlight. The α7 IV pair has a placeholder model name, so identification relies on the source index. Use these files for private evaluation only. LibRaw 0.22.1 supplied visible mosaics and Bayer layouts. Subtract each site's black level and average complete 4 × 4 blocks by channel. For the R6 III, use the four levels of 512 and specular white of 13,995 from Canon Colour Data v66. LibRaw's reported black levels disagreed with both the maker data and the masked rows.

Register local corners to the daylight 5D IV. Fit a local similarity transform at each sample to allow for lens distortion. Estimate the white response on chart patches 20–22. Fit a white-preserving 3 × 3 mapping between balanced camera triplets, minimising the difference in red/green and blue/green ratios with a soft L1 loss of scale 0.006. This cancels local brightness changes, including vignetting. It cannot remove coloured flare or changes in the lamp spectrum. Use the corresponding grey row column to correct brightness on the six reserved chart patches. Retain the target's own brightness on the wheel and portraits.

Fit on 12 coloured patches and 24 samples from the upper wheel. Reserve patches 1, 4, 7, 10, 13 and 16, 24 samples from the lower wheel and eight points across four printed portraits. Convert each donor's result to D50 XYZ with its measured spectral calibration at the chart white. Average the resulting matrices equally. The five additional measured donors are R5 II, R6 II, D850, Z f and α7 III. The full pool adds the 5D IV and α7 IV, always excluding the target.

Compare with the GR III's embedded A/D65 solution or the target's own measured spectral solution at the same white. Each cell gives mean / p95 ΔE00. The final column compares with nominal post-2014 ColorChecker values instead. The chart edition and lamp spectra are uncertain.

| Target | Light | Donors | Six patches | Lower wheel | Portraits | Six vs nominal |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| GR III | Daylight | Full pool | 3.290 / 4.772 | 2.575 / 3.664 | 2.435 / 2.703 | 1.714 / 2.387 |
| α7 IV | Daylight | Full pool | 0.829 / 1.505 | 0.591 / 0.956 | 0.360 / 0.453 | 1.181 / 1.895 |
| α7 IV | Daylight | 5D IV | 1.658 / 2.897 | 1.028 / 1.849 | 1.054 / 1.263 | 1.782 / 2.495 |
| α7 IV | Daylight | Five additional | 0.741 / 1.434 | 0.539 / 0.915 | 0.249 / 0.312 | 1.157 / 1.939 |
| 5D IV | Daylight | Full pool | 1.178 / 2.030 | 0.842 / 1.504 | 1.048 / 1.224 | 1.960 / 3.011 |
| 5D IV | Daylight | α7 IV | 1.424 / 2.264 | 1.040 / 1.686 | 1.006 / 1.209 | 2.022 / 3.038 |
| 5D IV | Daylight | Five additional | 1.146 / 2.025 | 0.818 / 1.481 | 1.059 / 1.231 | 1.967 / 3.030 |
| GR III | Lowlight | Full pool | 4.392 / 6.193 | 3.638 / 5.980 | 4.369 / 5.429 | 2.354 / 3.809 |
| α7 IV | Lowlight | Full pool | 0.398 / 0.882 | 0.336 / 0.789 | 0.595 / 0.851 | 2.252 / 4.199 |
| α7 IV | Lowlight | 5D IV | 0.533 / 1.017 | 0.325 / 0.680 | 0.178 / 0.304 | 2.191 / 3.983 |
| α7 IV | Lowlight | Five additional | 0.492 / 1.105 | 0.378 / 0.868 | 0.700 / 0.981 | 2.314 / 4.261 |
| 5D IV | Lowlight | Full pool | 0.850 / 1.584 | 0.413 / 0.833 | 0.518 / 0.735 | 2.783 / 4.355 |
| 5D IV | Lowlight | α7 IV | 0.562 / 1.033 | 0.374 / 0.741 | 0.189 / 0.279 | 2.787 / 4.484 |
| 5D IV | Lowlight | Five additional | 0.921 / 1.745 | 0.445 / 0.906 | 0.611 / 0.854 | 2.791 / 4.344 |

The GR III's embedded transform itself missed the nominal patches by 4.229 / 5.872 in daylight and 4.043 / 5.148 in low light. A lower nominal error therefore does not imply recovery of the DNG matrix. The R6 III pool estimates gave 1.365 / 1.866 and 2.154 / 3.652 against nominal values. Neither qualified for use. There is no independent R6 III transform to check against.

### Nikon ZR daylight chart

The [Lightcraft](https://github.com/storytold/lightcraft/issues/2108) sequence shows one 2019 ColorChecker Passport under a reported 5600 K light. Use the 24 classic patches on the right leaf. Register each chart by homography. Estimate illumination from the surrounding white wall using a robust quadratic fit to log green. Estimated variation across the ZR chart was 13–17% of the mean. The wall and chart can reflect light differently. Normalise each exposure on patches 20–22 and use the post-2014 D50 reference.

Fit a white-preserving camera RGB to XYZ matrix on the 12 training colours in the first ZR frame. Keep the same six coloured patches out of every fit. Reserve the other nine ZR frames. These are repeats of one setup, with no second illuminant. Ignore the two companion JPEGs and the picture controls.

| Matrix on nine reserved ZR frames | Range of six-patch mean ΔE00 | Range of six-patch p95 ΔE00 |
| --- | ---: | ---: |
| ZR chart | 1.007–1.064 | 1.904–2.001 |
| Z9 chart | 1.366–1.432 | 2.384–2.512 |
| Z f spectral, D55 white | 1.701–1.779 | 2.801–2.895 |

The ZR fit missed the mean limit on all nine frames. Across all 24 patches per reserved frame, including colours used for fitting, means ranged from 1.210 to 1.393 and p95 from 2.519 to 3.411. The Z9 fit used its first frame only. On its second, the Z9 matrix gave 1.139 / 1.782 on the six colours and the ZR matrix gave 1.284 / 1.876. The Z f check substitutes its measured response at a similar white. Neither related body verifies the ZR.

A second fit minimised squared ΔE00 on the same 12 training colours with white still constrained. Training mean fell from 1.581 to 1.541 but the nine reserved means rose to 1.250–1.354. Stop here. Neither fit qualifies. A second light and measured reflectances for this physical chart would help separate sensor response from the particular target and lamp.

### Chart output at As Shot

The [5D IV SpyderCHECKR](#independent-rendering-checks) was the only chart with a matching controlled Lightroom export at `e791dcd`. See the [new chart comparison](#paired-chart-measurements) for the later captures. Its 48-patch means were 4.928 for Colour, 5.959 for Lightroom and 7.443 for Apple RAW. No matching exports were found for the 33 further chart RAWs. The shared reference catalogue was left unchanged.

Apple RAW rendered all 33. Full flowstate preparation succeeded only on the daylight 5D IV, giving 4.419 mean and 7.656 p95 on the 24 patches. The low-light 5D IV failed during camera reconstruction. Preparation did not accept the other 31 files, including the two α7 IV files with placeholder model names, the ten ZR and two R6 III files in the diagnostic below, two GR III studio files and all 15 c’t RAWs. JPEG-only charts and the donor bodies are outside the RAW output comparison.

To isolate the Colour stage, pass each patch's black-subtracted, scaled median camera triplet through the shared profile with As Shot gains, the DNG baseline where present and zero baseline elsewhere. This omits demosaicing and lens corrections. On the one complete 5D IV render the two sets of patch values differed by 0.045 mean and 0.132 p95. Agreement elsewhere is unknown. The trial matrices below are used for R6 III and ZR only. These are **stage estimates**, excluded from full-render scores.

Compare with nominal D50 values without remetering or balancing on the chart. These errors include the scene lighting, exposure and tone response. Ranges give the minimum and maximum individual frame means.

| Scene | RAWs | Colour stage mean ΔE00 | Apple RAW mean ΔE00 |
| --- | ---: | ---: | ---: |
| 5D IV daylight | 1 | 4.421 | 5.365 |
| 5D IV low light | 1 | 18.425 | 13.763 |
| R6 III daylight | 1 | 6.055 | 4.460 |
| R6 III low light | 1 | 15.784 | 14.103 |
| GR III daylight | 1 | 7.333 | 6.720 |
| GR III low light | 1 | 18.676 | 17.766 |
| α7 IV daylight | 1 | 8.560 | 6.105 |
| α7 IV low light | 1 | 18.985 | 16.855 |
| ZR daylight | 10 | 9.259–9.499 | 7.674–7.829 |
| GR III c’t, ISO 100–51,200 | 10 | 6.365–13.699 | 11.372–13.133 |
| α7 IV c’t, ISO 100–25,600 | 5 | 7.889–14.608 | 5.684–11.408 |

### Public frame rerun with experimental matrices

On `b8dc7a1`, all nine existing pairs reproduced the [public frame scores](#public-frame-comparisons) exactly. Only Q3 B Monochrome passed. The four tuning frames were Q3 B and C, GR III 3115 and 5D IV. The other five were held back from curve fitting. All had been inspected previously.

At `e791dcd` the prepared profile entry point rejected R6 III and ZR. For a private diagnostic, feed the existing CR3 and NEF camera preparations into the same `sg_raw_profile` stage with the R6 III daylight pool estimate or the first ZR chart fit, As Shot gains and zero baseline. These two previously inspected public frames did not contribute to either fit. Both reference treatments repeated exactly on all 11 frames. All 198 registration tiles aligned. No trial passed.

| Trial | Profile | Mean ΔE00 | p95 ΔE00 | Linear Y SSIM |
| --- | --- | ---: | ---: | ---: |
| R6 III | Colour | 2.131 | 3.802 | 0.98129 |
| R6 III | Monochrome | 2.870 | 6.345 | 0.93705 |
| ZR | Colour | 2.293 | 3.877 | 0.99187 |
| ZR | Monochrome | 1.831 | 4.035 | 0.98096 |

At 100% in sRGB I would start an edit from both daylight trials. The R6 III keeps detail in the flower and white railings, though the reds lean towards magenta. The ZR separates shaded roof tiles and retains wall texture, with a stronger cyan steeple. These are judgements on these photographs only. Keep both estimates out of the app.

## How the curves were chosen

The previous response (`49b6830`) lifted dark shadows too far while leaving upper midtones dark. We tested whether moving exposure alone could correct it. The diagnostic used 50,000 pixels per frame sampled without replacement from the neutral output. We reconstructed the original profile response and compared lightness with each controlled Lightroom export.

We grouped the nine paired frames into six shoots by source and capture date. The Q3 frames are 42 seconds apart. The three phone frames span ten seconds. The GR III frames come from separate sources and dates.

| Split | Shoot 1 | Shoot 2 | Shoot 3 |
| --- | --- | --- | --- |
| Curve selection | Q3 B and C | GR III 3115 | 5D IV |
| Held back | GR III 39 | α7 IV | All three iPhone modules |

All frames had been inspected before this exercise. The α7 IV exposure diagnostic preceded curve selection. No held-back frame contributed to curve optimisation. We compared only brightness for tuning. We minimised the power mean (exponent 1.5) of absolute weighted lightness error, with 8,000 samples per shoot split equally between its frames. For Monochrome, the three non-negative mix coefficients sum to one. Adding a linear term before compression and a second power afterwards reduced the training loss in units of weighted lightness by less than 0.005 for either profile. We kept two parameters per curve and rounded the results.

### Exposure, curve shape and highlights

An exposure change can explain part of the 5D IV and α7 IV Colour misses. A hypothetical shift removed 44% and 48% of the previous absolute lightness error. Bright or clipped regions accounted for only 7% and 2%. The rest included a large change of sign across the tonal range. For example, the α7 IV averaged 1.68 weighted units too light below reference L* 20 and 11.77 too dark at L* 75–90.

The table separates three contributions to the old mean absolute weighted lightness error. First set aside highlights, defined as reference L* ≥ 90 or any neutral output channel at white. Sweep one diagnostic exposure per body and profile from −1 to +1.5 EV in 0.01 EV steps on all other samples, retaining the lowest mean absolute error. Pool the three phone modules for this check. No diagnostic shift enters either profile.

- **Saved** is the error removable by that exposure shift.
- **Remaining** includes curve shape, colour conversion and local differences. With real photographs these cannot be identified separately.
- **Bright** counts all error in the reserved highlights, an upper bound on the effect of highlight handling there.

All contributions use the full sample count as denominator. The last two columns show the response at `591f6c3` without diagnostic shifts on those same two regions. Comparing old and new Colour isolates the curve change. Monochrome also changes the mix.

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

## What changes when tone moves?

Use the 50,000 sampled neutral pixels per frame from curve selection. As a diagnostic, apply the unchanged Colour curve to linear Y, scaling all channels equally and reducing chroma towards that new Y only to fit ProPhoto. This preserves RGB ratios until the upper bound intervenes. It reduced mean weighted hue error against Adobe Color on **9/9** frames. Overall mean ΔE00 rose on **6/9**. On the ultra wide it rose from 2.740 to 5.591. On Q3 C the fraction of pixels outside sRGB rose from 7.2% to 21.6%. We rejected that change.

Before tone, 0.45% of the moss crop already had negative sRGB blue. No sky pixels had negative red. The original Colour curve drove many more weak channels through zero. The resulting hard boundary amplified visible noise in blue sky and exaggerated yellow greens. For the Q3 and 5D IV only, compress after tone in linear ProPhoto. Let m be the average of the three channels and l the minimum after conversion to linear sRGB. If l is below m/2, move all channels towards m by the fraction `((m/2 − l) / (m − l))²`. That preserves the channel sum and relative differences. It can change Y and Lab hue. It does not recover sensor highlights or remove sensor noise.

We compared thresholds 1/4, 3/8 and 1/2 with Y, ProPhoto mean, sRGB mean and ProPhoto maximum as the neutral anchor on Q3 B/C, GR III 3115 and 5D IV. The ProPhoto mean reduced the excessive chroma while lifting the dark blue sky. The trial increased sampled mean error on GR III 39, α7 IV and all three phone modules, so those bodies keep the previous response. These five frames were used for that decision. They remain held back only for the earlier **curve** fit. The three changed frames cover two tuning shoots. There is no independent test of the adjustment on another shoot here.

All three changed full frames improved against controlled Adobe Color relative to `591f6c3`. The 27 registration tiles agreed at zero displacement and the Lightroom pairs repeated exactly. No exclusions. The other six Colour outputs and all Monochrome results below retain their earlier scores. The 5D IV mean weighted hue term rose by 0.00026 even as its p95 fell.

| Frame | Mean ΔE00 before | Mean after | p95 before | p95 after | Linear Y SSIM before | SSIM after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Q3 B | 3.202 | 2.929 | 6.880 | 5.768 | 0.98074 | 0.98286 |
| Q3 C | 3.941 | 3.621 | 7.431 | 6.363 | 0.98007 | 0.98208 |
| 5D IV | 4.293 | 3.986 | 8.686 | 6.795 | 0.95363 | 0.96186 |

We inspected the three full views and the two problem crops again at native size (304 × 304). In the moss on Q3 C (centre 27.1% across, 81.4% down), negative linear sRGB blue fell from 14.22% to zero. Lab chroma p95 fell from 80.2 to 49.1. The moss no longer glows, though the bark is still warm. In the 5D IV sky (23%, 10.5%), negative red fell from 9.20% to zero. After subtracting a quadratic surface, red noise fell from 9.85 to 1.41 sRGB8 codes RMS. Sky L* rose from 39.6 to 42.3, still below Lightroom’s 48.7. Q3 B keeps fine branches and less intense foliage.

## Independent rendering checks

**One tuned 5D IV scene favours Colour for chart error and hue stability.** Lightroom keeps cleaner shadow colour and slightly better highlight ordering. Apple RAW has the smoothest shadow lightness. These are small-sample diagnostics. No overall winner or blind preference is established.

Use [raw.pixls.us 983](https://raw.pixls.us/) at 6720 × 4480. Compare controlled Adobe Color, Apple RAW and Colour in full-size ProPhoto RGB16 with As Shot white balance. Keep edits separate. At +1 EV, Lightroom uses a repeated Develop export, Apple uses its exposure control and the offline Colour probe doubles linear gain before tone. The two Lightroom 0 EV captures used here were identical, as were the +1 EV repeats. No Lightroom pixels supply target values.

Take median RGB in the central 100 × 100 pixels of all 48 [SpyderCHECKR patches](https://github.com/darktable-org/darktable/blob/master/src/common/colorchecker.h#L191). Compare D50 Lab directly with published values, with no exposure or white correction. The light and this particular chart's reflectances are unknown. Grey error is the mean length of the a*, b* residual on D and E. Hue drift is the mean absolute shortest Lab angle change on the 18 colours F–H.

| Metric | Lightroom | Apple RAW | Colour |
| --- | ---: | ---: | ---: |
| Mean ΔE00 at 0 EV | 5.959 | 7.443 | 4.928 |
| p95 ΔE00 at 0 EV | 11.481 | 12.118 | 8.141 |
| Grey error at 0 EV | 1.081 | 1.166 | 1.101 |
| Grey error at +1 EV | 1.482 | 1.488 | 1.432 |
| Hue drift, degrees | 2.370 | 3.397 | 0.560 |
| D6 mean L* | 21.14 | 24.66 | 16.87 |
| D6 noise, L* RMS | 0.631 | 0.503 | 0.589 |
| D6 noise, a* RMS | 0.863 | 1.486 | 1.507 |
| D6 noise, b* RMS | 0.894 | 1.145 | 1.251 |
| E5 edge width, pixels | 6.21 | 4.70 | 4.65 |
| Snow rank correlation at 0 EV | 0.99806 | 0.99720 | 0.99765 |
| Snow rank correlation at +1 EV | 0.99799 | 0.35057 | 0.99758 |
| Snow linear Y standard deviation at +1 EV | 0.0141 | 0.0052 | 0.0239 |

Measure noise after removing a quadratic surface from D6. Pair this with the 10–90% L* width of the E5 right edge averaged over 120 rows. Different shadow brightness, print texture and sharpening confound this single edge. In the mountain snow, use x 3360–4511 and y 0–1259 from the top left. Average 4 × 4 blocks and keep the 6,484 whose black-subtracted green exceeds 30% of sensor range. Compare linear Y with native green by Spearman rank and report contrast too. Ordering alone can survive a nearly flat highlight.

For a stronger comparison, repeat by body, light and shoot with independent charts. Match exposure on a separate grey and retain an untouched series. Blind the names, randomise left and right for each pair and show both the whole photograph and identical native crops on a calibrated display. Ask which image the viewer would start editing, allow ties and collect reasons. Report wins, ties and losses per shoot with confidence intervals resampled by shoot. Keep preference separate from physical accuracy.

## Would I start an edit from these?

I compared each candidate with the corresponding Lightroom export as a whole image and at 100% in selected regions. These are subjective judgements from clipped sRGB previews. I looked for usable shadow and highlight separation, believable colour and intact fine detail. A yes can still miss the numerical target.

| Frame | Colour | Monochrome |
| --- | --- | --- |
| Q3 B | Yes. Bright plants look more restrained and blue reflections are strong. Fine branches and the shaded sculpture still read clearly. | Yes. The sculpture retains texture and the reflections separate from the bank. |
| Q3 C | Yes. Moss looks more natural and retains its texture. I would cool the bark. | Yes. Good bark detail and continuous shade across the rocks. |
| GR III 3115 | Yes. Slightly violet sky and greener grass, but fine blades and cloud texture survive. | Yes. The dune path and grasses separate well, though the dark foreground is a little heavy. |
| 5D IV | Yes with reservations. The speckles have gone. I would lift the sky and trees. The red swatch still leans towards crimson. | Yes for a contrasty edit. The sky smooths out and the chart edges hold, but I would lift the dark trees. |
| GR III 39 | Yes. The yellow jacket and blue strokes are vivid. Paper texture and eyes stay distinct. | Yes. The lettering stays legible. The jacket is a little duller than in Lightroom. |
| α7 IV | Yes with reservations. Greens are strong and the gate is dark. Leaf veins and sign edges remain distinct. | Yes. More subdued foliage and heavy shadows, but enough separation to lift the trees. |
| Phone main | Yes with reservations. The sky shifts towards violet and the quay looks warm. Reflection detail washes out in both. | Yes. Clean window edges away from the white reflection, less separation across the brightest panes. |
| Phone ultra wide | Yes. Warm water and a less cyan sky. Green and violet fringes on small reflections appear in both versions. | Yes. Strong cloud separation. Soft water highlights persist at 100%. |
| Phone telephoto | Yes with reservations. Glass looks greener and the frames creamy. I would correct the white balance before matching the other modules. | Yes. Clear bands and window divisions. Soft edges are similar in the reference. |

## Public frame comparisons

Lightroom Classic 16.1 build 202612111216, process 15.4. Controlled Adobe Color and Adobe Monochrome exports used As Shot at 0 EV with detail and optional corrections off. Untouched imports and Develop edits are outside this comparison. The nine paired frames represent five bodies across six shoots. The R6 III and ZR add one control shoot each. Both lack an independently verified camera calibration here. We excluded them from profile selection. Their [separate diagnostic scores](#public-frame-rerun-with-experimental-matrices) use experimental matrices. No other modes, including iPhone mosaic, were sampled.

Apple RAW used the former comparison TIFF export with zero controls and native monochrome conversion for the grey comparison. It cannot apply the requested Adobe profiles. Engine + Adobe uses the separate existing RenderPairs SDR comparison for the same RAW with the appropriate Adobe Standard camera profile (v2 for Q3) and Adobe Color or Adobe Monochrome. We used the comparators for scoring alone. Our two profiles require no Adobe installation.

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
| Q3 B | Colour | 2.929 / 5.768 | 1.578 / 3.523 | 1.707 / 3.884 | 1.339 / 3.746 | 0.98286 |
|  | Apple RAW | 5.083 / 11.691 | 1.526 / 4.508 | 2.819 / 7.090 | 3.102 / 10.058 | 0.97675 |
|  | Engine + Adobe | 0.681 / 1.829 | 0.105 / 0.315 | 0.410 / 1.242 | 0.435 / 1.369 | 0.99974 |
| Q3 C | Colour | 3.621 / 6.363 | 1.715 / 3.903 | 1.839 / 3.923 | 2.210 / 4.569 | 0.98208 |
|  | Apple RAW | 6.258 / 12.339 | 2.384 / 8.386 | 3.295 / 7.408 | 3.952 / 10.654 | 0.95818 |
|  | Engine + Adobe | 0.630 / 1.585 | 0.145 / 0.355 | 0.337 / 1.025 | 0.421 / 1.258 | 0.99964 |
| GR III 3115 | Colour | 2.691 / 4.824 | 1.361 / 2.706 | 1.225 / 2.754 | 1.707 / 3.641 | 0.99000 |
|  | Apple RAW | 3.995 / 8.222 | 2.248 / 4.590 | 1.817 / 4.277 | 2.332 / 6.356 | 0.96349 |
|  | Engine + Adobe | 0.761 / 2.340 | 0.209 / 0.569 | 0.395 / 1.381 | 0.503 / 1.823 | 0.99890 |
| 5D IV | Colour | 3.986 / 6.795 | 3.665 / 6.321 | 0.828 / 2.054 | 0.852 / 2.801 | 0.96186 |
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
