# Camera colour, Colour and Monochrome

flowstate has two profiles, Colour and Monochrome. Both start from camera data in the photo or from published sensor measurements. The cameras in the table below have their own calibrations. Neither needs Adobe software. The measurements behind them are in the [long version of this page](https://github.com/paulbalaji/flowstate/blob/8a7493f32a8a9f81c59e7716b7824fdcfc8728b8/docs/camera-profiles.md).

On linear ProRAW with the embedded Apple profile, the file’s map and curve replace the usual colour response. Read the map after white balance and baseline exposure, before Exposure and masks. Keep half the local variation to soften contrast. When adding light, ease each channel towards white separately so a blue sky can still brighten. A Bayer DNG has no such profile.

The X-Trans RAF estimate uses the recorded white balance when available and the general matrix. The measurement set has no Fujifilm sensor. For strong reds the estimate uses a quarter of the ARW correction, fading towards magenta and yellow. The full correction turns dark red paint brown.

A missing Bayer colour transform can use the general pair. In Develop, **Profile** says “Colour and exposure are estimated.” when the camera profile or a starting value is an estimate. This can be as little as a missing orientation. The longer notice names white balance when flowstate estimated it from a Canon, Fujifilm, Nikon or Sony photo. A general DNG can use the shorter notice for missing white balance too.

A separate warning says when an enabled lens correction couldn’t be applied. It stays with the preview so returning to a photo gives the same warning. A missing or disabled correction doesn’t trigger it. Check the corners and straight lines before exporting.

## Other Nikon stills

An NEF can open without a camera profile. Read packed samples directly, reconstruct lossless differences or apply the compressed file’s curve after prediction. Reduce medium and small images after lens correction. The mosaic directory supplies precision, Bayer order and sensor dimensions. Nikon’s records supply the active crop, black level and white balance. Where the crop is absent, use measured margins for that raster, then the whole sensor. Without a white level, use the full code range. Measure noise on the mosaic. Estimate colour with equal weights for the D850 and Z f sensor measurements at both illuminants. With a recorded nonzero black level, lift the starting curve by 1/6 EV. Otherwise keep the original exposure. With a measured nonzero black level, Normal and Auto Active D-Lighting add another quarter stop at black, fading to zero by quarter scale to preserve the sky. High and Extra High Active D-Lighting use a one-stop lift instead to recover shadows while retaining white. The Nikon ZR retains its calibrated exposure.

The Sony correction moves some Nikon blues further from the Lightroom reference, while the estimated Canon CR3 matrix needs less red. Keep the three corrections separate.

Both Nikon matrices leave too little green in bright blues. Before tone mapping, restore up to 3/16 of the blue excess. Use the as-shot blue level and its lead over green so that Exposure and presets cannot change the weight. The estimated matrix leaves pale blues alone until blue exceeds green by an eighth. The ZR’s adapted matrix needs a later transition to keep mid-blue skies from turning cyan.

| NEF data | Decision |
| --- | --- |
| Cannot locate one bounded Bayer or RAW Size S raster, distinguish packing or decode every sample | Refuse. A missing predictor or curve can change every pixel. |
| Missing or invalid crop, output size, orientation, black level, gains or optional corrections | Show an estimated start. Use the full image, no rotation, zero black, unit gains or no correction for the affected setting. |
| Padding at the end of a strip | Keep partial groups and declared extra prediction rows. Refuse surplus packed groups because they can change the stride of every row. |

Older direct curves have 567 entries for DX and 683 for D followed by 0x10. The 257-knot curves span the full index range for D-space and a quarter for D@. DX records with twice the horizontal resolution need twice as many output rows for square pixels.

Uncompressed strips must describe consecutive whole rows of big-endian 12-bit pairs or little-endian 14-bit samples in words. Reflect green-first rows and swap red and blue for blue-first rows as needed for RGGB reconstruction. Restore sensor coordinates before correcting the lens.

[RAW Size S](https://www.rawdigger.com/howtouse/nikon-small-raw-internals) (mode 8) stores two brightness samples with shared colour, despite the Bayer tag. Interpolate full-range BT.601 colour within each row. Invert the estimated square-law response at nominal white 2047 and remove capture gains before applying As Shot. The original mosaic and its highlight range are unavailable.

## Other Canon stills

When As Shot is unreadable, the CR2 and CR3 readers start interpolation with the profile’s daylight balance. The estimate uses red and blue relative to green across the whole photo, skipping dark, clipped and strongly coloured samples. With no usable samples it stays at daylight. Develop flags the estimate under Profile.

### CR2

The primary lossless JPEG can carry two or four interleaved components at 12 or 14 bits. Prediction follows the JPEG rows before the vertical slices are placed on the sensor. A JPEG row holds one or two sensor rows. Each slice starts on the same Bayer phase. SensorInfo gives the crop. The sensor pattern selects the first red row before interpolation. As Shot comes from recognised ColorData records. The covered columns supply black for the mosaic. Reduced 15-bit colour samples have their own chroma and gain reconstruction. Add checks the JPEG header even when a preview opens. Errors in the compressed samples can still surface in Develop. The 5D Mark IV keeps its calibration. Other files use the [all-sensors pair](../Zig/camera_profiles.zig) with zero exposure offset.

### CR3

The main sensor track must have a bounded, decodable 14-bit RGGB layout. The crop comes from IAD1, then SensorInfo, then the whole sensor. The track dimensions must match the sensor or the crop. Unknown extra boxes are skipped within their parent. As Shot and sensor levels are checked separately in ColorData. Equal white codes leave the full 14-bit range but preserve valid black offsets. The inner margin can contain picture detail, so missing black comes from covered columns 4 to 23 where available. The colour filter keeps signed shadow readings through lens correction. Highlight Tone Priority reserves one stop in both modes. Develop restores it before applying Exposure. Missing orientation leaves the image unrotated. Invalid optional lens corrections are omitted. For other CR3s, averaging six measured Canon sensors at A and D65 improves red saturation. The same estimate exaggerates colour under blue light in CR2s, so they keep the wider average. The R6 Mark III full-size calibration stays separate.

The estimated CR3 matrix can leave too much red in pale skies and too little blue in yellow subjects. Before tone mapping, use the captured green level to limit the sky correction to well-lit blues. Ease saturated yellow and bright blue separately so that violet lights keep their red component. Strong reds can turn pink when display green clips. Move a little blue into green only when red dominates at capture as well as after conversion. The capture check protects dark skin tones. The corrections scale with Exposure and leave neutral grey alone.

## Where each camera's colour comes from

| Camera | Matrices | Exposure offset |
|---|---|---|
| Leica Q3, Ricoh GR III | A and D65 pair in the DNG | None |
| iPhone 18 Pro | A and D65 pair per camera module in the DNG | DNG baseline. Earlier edits retain the telephoto correction. |
| Canon EOS 5D Mark IV | Measured sensor | +1/3 EV |
| Sony α7 | Sony α7 III as a provisional base, with the original α7’s own red correction | +1/6 EV, with one stop less light at ISO 50 |
| Sony α7 IV | Measured sensor, with separate forward matrices | +1/3 EV |
| Canon EOS R6 Mark III | **Donor**: measured EOS R6 Mark II, with separate forward matrices | The stops between the sensor's normal white and the white in the file |
| Nikon ZR | **Donor**: measured Z f | +1/6 EV |

The [donors](../Zig/camera_profiles.zig) are provisional. Sensor identity is unverified. Replace them with measured sensitivities or a maker matrix when available.

For the three cameras with embedded DNG matrices, use the DNG baseline. Interpolate in reciprocal temperature. Forward matrices take balanced samples straight to D50. Otherwise invert the interpolated colour matrix and adapt the white to D50 with Bradford. Linear ProRAW samples are already balanced. Infer the light from reciprocal `AnalogBalance` and undo the gain once.

The original α7 keeps black, white, capture gains and a colour matrix in [SR2SubIFD](https://exiftool.org/TagNames/Sony.html#SR2SubIFD). The file supplies the key. See the [directory layout](https://github.com/storytold/photocraft/blob/main/docs/sony-arw-metadata.md). The target primaries of 0x7800 are unknown. The original α7 uses the measured α7 III matrices because they came closest to a chart estimate under warm light. White balance still comes from the photo.

The original α7 turns warm reds pink. In linear ProPhoto, add part of red minus green to green and subtract a fraction from blue. Fade towards magenta and yellow. Halve the correction in daylight. Compare red, orange and foliage with the camera JPEG in Develop and export.

The [original α7 below ISO 100](https://helpguide.sony.net/gbmig/44840601/v1/eng/contents/TP0000226587.html) exposes longer without lowering sensor gain. Scale the light by ISO divided by 100 before applying the curve. Check the same scene at ISO 50 and 200. Files with no ISO keep their original level.

Other ARWs retain recorded white balance. Average four measured Sony sensors at A and D65, using XYZ-to-camera matrices for illumination and white-balanced forward matrices for D50 colour. At black level 512 lift shadows up to a quarter stop, fading by quarter scale.

At that black level increase red correction from half to full between 1/16 and 1/8 balanced red before Exposure. This protects dark reds while keeping bright oranges from turning pink. Other black levels retain their original response.

Both the measured α7 IV matrix and the estimate for Sony files with a black level of 512 can turn bright blues violet before the curve. Add 3/16 of the blue above both red and green to green. Fade the correction in from black to half scale using balanced capture blue. This keeps dark blues and leaves neutrals alone.

Check the corners separately against the embedded JPEG. The α7 IV keeps the recorded shading because extra gain brightened the edges beyond the camera's rendering.

Estimated colour can make bright foliage look fluorescent even inside sRGB. After tone, mix half the excess green into red and a quarter into blue. Fade the adjustment out towards grey and in shadow. It leaves warm highlights alone, so a sunset keeps its gold.

The exposure offset is `g·x / (1 + (g − 1)·x)`, with `g` as 2 to the power of the offset. It lifts by `g` near black and keeps white at white. A plain multiplier clipped more sky on the α7 IV.

### Sources and licences

[camera_matrices.py](../Scripts/camera_matrices.py) generates the measured pairs and estimates from [rawtoaces-data at e9b8503](https://github.com/AcademySoftwareFoundation/rawtoaces-data/tree/e9b8503cf8a0641f40e5345d9757bde60c15f423/data):

- Sensor measurements by Weta Digital: [5D Mark IV](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Canon_EOS_5D_Mark_IV_380_780_5.json), [ILCE-7M3](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Sony_ILCE-7M3_380_780_5.json), [ILCE-7M4](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Sony_ILCE-7M4_380_780_5.json), [R6 Mark II](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Canon_EOS_R6m2_380_780_5.json) and [Z f](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera/Nikon_Z_f_380_780_5.json). With scitech's [190 reflectances](https://github.com/AcademySoftwareFoundation/rawtoaces-data/blob/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/training/training_spectral.json) they carry [Apache 2.0](rawtoaces-LICENSE.txt).
- The observer: International Commission on Illumination (CIE), Vienna, 2019, [CIE 1931 colour-matching functions](https://doi.org/10.25039/CIE.DS.xvudnb9b), under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

For a missing optional matrix, the general pair averages the XYZ-to-camera matrices at each light across 12 [Weta Digital sensors](https://github.com/AcademySoftwareFoundation/rawtoaces-data/tree/e9b8503cf8a0641f40e5345d9757bde60c15f423/data/camera) under the same Apache 2.0 licence. The script lists them explicitly so adding data upstream cannot change a photo. The estimate uses the recorded neutral with no extra exposure offset. It cannot replace missing required DNG tags or damaged calibration.

Keep these notices with any distribution. No Lightroom image enters the calculation. We also fitted matrices to charts from photographers and from the DPReview studio. The rights to distribute those numbers are unclear, so none of them is in the app or this repository.

The script samples 380 to 780 nm every 5 nm and fits camera RGB to XYZ by least squares, with white exact, under Planck radiators at 2856 K and 6504 K. The α7 IV and R6 Mark III missed the low-light neutral limit, so their forward matrices use standard A and D65.

```sh
python3 -m venv .build/matrices
py=.build/matrices/bin/python
"$py" -m pip install "colour-science==0.4.4"
"$py" Scripts/camera_matrices.py /path/to/rawtoaces-data/data
"$py" -m unittest Scripts.test_camera_matrices
```

## From camera samples to Colour

`profileJob` in [raw_develop.zig](../Zig/raw_develop.zig) sets up the stages, [sdr_profile.zig](../Zig/sdr_profile.zig) and [gamut.zig](../Zig/gamut.zig) run them. `lampLight` and its neighbours in [preview.metal](../Zig/preview.metal) have to match.

1. **White balance, matrix and exposure.** Integer codes from the decoder limit how smooth a dark gradient can be at +5 EV. Later floating point can't bring that precision back.
2. **Lamps.** A camera matrix can give a deep blue or violet lamp no luminance, or less than none. It never counts for less than 6% of its strongest channel. sRGB blue has 7.0%, the least of any screen colour, so nothing from 6.99% up changes. Colour noise reduction divides by the same light and needs the same floor.
3. **Negative channels.** A channel below 4% of the luminance approaches zero smoothly at constant luminance. Clipping it there left the luminance flat while the hue still turned.
4. **Curve.** `(1 + 0.074)·y / (0.074 + y)` with `y = x^1.75`. It moves the lightest and darkest channels and keeps the relative position of the middle one. The [fit](https://github.com/paulbalaji/flowstate/commit/591f6c36db1a0b7a08677560332d98a285d84e74) weighted three shoots equally. Extra curve terms barely changed the lightness error.
5. **Shadow colour.** Where the curve would raise saturation, Colour goes halfway back to a plain gain at the same luminance.
6. **Sky.** A narrow correction moves blue with nearly equal red and green slightly towards cyan at constant luminance. The iPhone skies leaned violet. It moves a chart's sky patch by less than 0.1°.
7. **Highlights.** Where a mosaic clips, colour is [rebuilt before the demosaic](#clipped-highlights). In every other photo colour fades to grey over the last sixteenth below sensor white. Files with a positive baseline lose weak casts near white. Saturated colours stay.
8. **Hue.** Saturated colours keep the hue of the same light at midtone. Otherwise one clipped channel turns the hue before the others reach white.
9. **Working space.** The last 4% of chroma eases towards the edge of real colours in ProPhoto. There is no upper limit on exposure.

Monochrome is the luminance of Colour. B&W Mix uses the original hues. It has no local contrast of its own.

Edits run in linear ProPhoto. The [export preview and file](../Sources/Grain/Delivery.swift) use the same 16-bit ProPhoto image conversion. ProPhoto TIFF keeps those values. For JPEG (sRGB) and TIFF (sRGB or Display P3), [exportRGB](../Zig/preview.metal) converts to linear destination RGB and clips each channel to 0–1 before applying the transfer curve. This can flatten detail and shift the hue of strong colours. The Lab compression used to fit colours into ProPhoto does not run again at the sRGB or Display P3 boundary. At very strong Saturation, bright yellow can show pale specks.

### Clipped highlights

[raw_rebuild.zig](../Zig/raw_rebuild.zig) uses darktable’s inpaint opposed on the Bayer mosaic. From 98.7% of the range between black and the clipping level, take the cube of the mean cube root of the surrounding two colours. Add each colour’s mean error at nearby unclipped sites. Keep higher measured samples.

Lossy Sony coding and some Canon files leave clipped sites below that threshold. From 96% of the same range, count a site if one of its four nearest same-colour neighbours clips.

- **All three clipped.** Blend from three quarters of the last channel’s range to its clipping level, capped at four times sensor white. This gives a smooth, white core at As Shot.
- **Room above white.** Sensor white stays 65535. On rebuilt photos each stored step above 37,447 spans eight codes, with maximum error four. [sample.zig](../Zig/sample.zig) enforces decoding. Other photos keep their codes.
- **Elsewhere** light ends at white and fades to grey. [rebuilt_area.zig](../Zig/rebuilt_area.zig) disables that fade around rebuilt light on a 128 × 128 grid. Allow one border cell, more near corners for lens correction, and restore the fade over three cells.
- **Metering** caps rebuilt light at the sensor stop. Noise measurement excludes light above white. White balance, Exposure, Highlights and masks use rebuilt light. Changing white balance also tints the core.
- **Not rebuilt:** files without a Bayer mosaic (linear DNG, X-Trans, mRAW and sRAW, reduced ARW, ProRAW) and photos without a recorded white balance. They fade to grey near white as before.

### Rejected for Colour

- **A gamut limit in sRGB before editing**: gave up colours that wide screens can show.
- **Compressing lamps to the gamut edge instead of the 6% floor**: slightly closer to camera JPEGs, but it left a dark band in a fade from blue to violet and changed about three times as many ordinary photos.
- **A lower lamp floor (2 or 4%)**: lamps stayed too dark. **8%**: no better and joins at a colour that screens can show.
- **Lifting lamp areas as a whole to win back local contrast**: dark rings around lamps.
- **One luminance gain instead of the curve on channels**: mean error against Adobe Color rose on six of nine photos.
- **Turning all blues towards cyan to match Adobe Color**: moved four of five measured sky patches further from the printed chart.
- **A hue and saturation correction fitted to charts**: neighbouring colours swapped order.
- **Matrices fitted to a chart, or carried over from another camera in the same scene**: neither recovered the known GR III matrix.
- **One exposure offset for all cameras**: the R6 Mark III and ZR got worse.

### Known limits of Colour

- Lamps are about 14 L* darker than in camera JPEGs, and bluer. The brightest parts look flat. Strong blue light stays pure blue where a JPEG turns paler.
- At high exposure, single noisy pixels near black can turn blue when Colour noise reduction is off.
- Low light stays warm at As Shot, as in Lightroom.
- We have no RAW chart from the Leica Q3 or iPhone 18 Pro. The match on those comes from photos.

## RAW noise reduction

[clean.zig](../Zig/clean.zig) cleans a Bayer mosaic before the colours are interpolated. It compares 2 × 2 blocks of sites with the blocks around them, weighs each by how alike they are against the measured noise, then gives back detail and slow changes that stand out from it. The two greens are levelled. [Clipped highlights](#clipped-highlights) are rebuilt first, from the sites as the sensor counted them, and the light above white is then cleaned like any other. Cleaning used to spare clipped sites and those around them. At high ISO single noisy sites are full all over the glow of a lamp, so its rim stayed rough at every setting. Zero counts as a defect only where black is above it.

The photo is then decoded a second time from the cleaned mosaic, with the first frame's black, white, noise model and colour noise calibration. Only the correction for noise cut off at black stays out, because the cleaned mosaic has next to none. With it, blacks of an EOS 6D at ISO 102,400 turned green and strong reds of a Sony A7 at ISO 20,000 turned orange. The shadow cells stay. Without them, blacks of a Q3 at ISO 100,000 turn purple. [clean_mix.zig](../Zig/clean_mix.zig) mixes the two frames per pixel in root light. The untouched share is 100, 51, 35, 18 and 8% at Noise 0, 25, 50, 75 and 100, with straight lines between. Masks add to the amount at each pixel. At 0 every sample stays as decoded. Colour Noise runs on both frames first, Heal and Clone come last.

At ISO 1600 and above, with Noise and Colour Noise both on, the mix uses the cleaned frame to keep red inside an edge. The centre and eight neighbours predict colour from light before the 8 × 8 cells can blur the boundary. The correction fades in as red overtakes both green and blue in their white-balanced mean. This keeps it away from blue lights, where predicting colour from brightness can leave a dotted grey line. The mix keeps its brightness. On the darker side a colour can fade to grey without crossing into its opposite.

- **Fit needs it too.** With the filter after the profile, Fit differed from a scaled export by a p99.9 of 1.9 to 16.7 ΔE00 on seven photos from ISO 6400 to 102,400.
- **At Fit while dragging** three reduced frames stand for every setting. The mean of a mix is a parabola in the share before the edge correction. Fit also corrects the middle and clean frames before reducing them. The clean end gets a little less correction to limit overshoot between the two.
- **Without a noise model** the camera's table is scaled by gain, then the photo's own flat blocks. The slider always does something.
- **Deep shadows get darker at the top ISOs, and that is right.** Interpolation cuts negative noise at zero, which lifts the untouched mean. The cleaned frame has less to cut. In a 5D Mark IV photo at ISO 102,400 the darkest twentieth averages 175/134/211 on the sensor with negative values kept, 721/699/729 at Noise 0 and 214/210/214 at Noise 100 (balanced red, green and blue of 65,535). Below ISO 10,000 the difference stays under 0.4 L*.
- Files without a mosaic keep the filter after the profile, with its Detail and Contrast.

## RAW colour noise reduction

[raw_chroma.zig](../Zig/raw_chroma.zig) estimates colour once on the camera's own samples, in 8 × 8 pixel cells, before the picture is reduced. Each site keeps its own luminance. Below ISO 1600 the default strength follows estimated shot noise.

From ISO 1600 it uses per-channel noise to correct the bias from clipping at black. It restores colour above a threshold set by Smoothness and Amount, two standard errors at their defaults. With one standard error, single noisy cells stayed behind as coloured spots in dark skin. With two there can still be faint olive or purple patches in the darkest skin.

Where read noise is high, patches of similar colour can span several cells. The filter compares brightness and colour up to 48 sensor pixels away, allowing less difference on the dark side of a bright stroke so that fine lettering keeps its colour. It uses the same fade as the black correction below. Check even skin, fine coloured thread and lettering together at 100%.

On the 5D Mark IV, R6 Mark III, α7 IV, GR III and Q3, [raw_shadows.zig](../Zig/raw_shadows.zig) averages signed 16 × 16 blocks. This prevents clipped negatives turning black purple after white balance. Use signed colour near the noise floor where enough samples fell below black. Fade in between half and one linear 8-bit code of read noise. Preserve brightness. Inspect black hair and dark fabric at 100%.

The Leica Q3 marks dead pixels with zero. At its highest ISOs it also cuts noise off there, which hits 9% of all sites in a photo at ISO 100,000. [q3_render.zig](../Zig/q3_render.zig) only repairs a zero when its neighbours are bright or hardly any site around it lies under half of black, because light can only add to black. Repairing them all lifted black, turned it violet and took a third of the colour out of yellow.

A dead pixel below black must not switch off the black correction, and a channel without measurable shot noise must not pull the others along under violet light.

Compare a filtered photo with the raw samples, not with the unfiltered picture. The cut at black and the tone curve shift the average colour of a noisy dark area by about 2 units of a\*b\* on their own, so even a perfect filter could fail that test.

## How to judge Colour

Lightroom is a target for how a picture looks. Agreement with it doesn't prove accurate colour. Keep three questions apart.

- **Neutral, against a printed chart.** Balance both renders on the same grey patch, scale both to the same luminance on the light greys and compare the mean and the worst ΔE00 with Adobe Standard on the same frame. Balanced greys have to stay grey.
- **Hue and chroma, against a printed chart.** At As Shot, without rescaling the exposure, match or beat the mean and the worst hue error of Adobe Color. Count only patches with C\* above 5. The median chroma has to be 0.70 to 1.30 times the chart, and each patch 0.50 to 1.50.
- **Whole photos, against Adobe Color.** Use the [reference captures](reference-rendering.md) and look at the photo at 100% as well.

Use the X-Rite values from [after November 2014](https://www.xrite.com/service-support/new_color_specifications_for_colorchecker_sg_and_classic_charts) for a ColorChecker Classic. On 19 charts from five cameras, 18 passed on neutral, 18 on hue and 15 on chroma. The misses were the R6 Mark III (neutral in low light, hue in daylight) and chroma on the 5D Mark IV, GR III and α7 IV in low light and on one 5D Mark IV chart in daylight.

Ramps are the quick test for a new stage. Colour has to stay in order, without bands, casts or jumps, on gradients of grey, foliage, blue light, sunset, skin and neon from −5 to +5 EV. [The Develop sweep](develop-sweep.md) covers the controls.
