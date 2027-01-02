# RAW facts by format

[Issue #127](https://github.com/paulbalaji/flowstate/issues/127). The RW2, ORF and PEF layouts that open in 0.20.0 remain experimental. A tag on one body says nothing about another body or compression. “File” means recorded metadata; “Table” means constants; “Measured” separates fitted data from estimates.

| Format and checked body | Black and white | As Shot and camera matrix | Colour filter array | Crop and orientation | Noise | Lens |
|---|---|---|---|---|---|---|
| RW2, V4, 12- or 14-bit V6, and 12-, 14- or 16-bit V8 | File levels with the packing’s pedestal and highlight reserve | File gains and estimated colour | File Bayer | File crop inside active area, TIFF rotation | Picture | No automatic correction |
| ORF, packed, uncompressed in either byte order, and compressed | Processing record and valid bits | File gains and matrix, estimated colour without one | EXIF Bayer | Processing crop and TIFF rotation | Picture | No automatic correction |
| PEF, 12-bit packed or unpacked, and 12- or 14-bit compressed | File black by Bayer site and bit depth | File gains and estimated colour | EXIF Bayer | File crop and TIFF rotation | Picture | No automatic correction |
| DNG, Leica Q3 | File levels checked against layout | File neutral and dual matrices | File Bayer, checked phase | File active area, default and centred user crop, TIFF rotation | Measured ISO curve and picture | File warp opcodes |
| DNG, Ricoh GR III | File, common black and checked white span | File neutral and matrices | File Bayer, checked phase | File crop matched to three table entries, TIFF rotation | Optional file profile and measured ISO curve | No general lens solver |
| DNG, iPhone 18 Pro | File linearisation and range checks by mode | File calibration, measured telephoto adjustment | Linear RGB has none, mosaic checks Bayer | File dimensions and rotation checked per layout | Optional file profile | File gain maps and warp where supported |
| DNG, Canon conversions | File levels, R6 normal white reconstructed by table | File neutral, checked camera profile selection | File Bayer | File geometry checked against body, TIFF rotation | File profile or measured picture | Conversion metadata where recognised |
| CR3, R6 Mark III | File ColorData v66, four blacks, normal and specular white | File gains, measured R6 II donor table | File CMP1 checked RGGB | File CDI1 matched to table, TIFF rotation | Measured ISO curve | File lens samples and correction records, fitted mapping |
| CR2, 5D Mark IV | Measured masked pixels, white 16383 | File ColorData v13 gains, measured spectral table | Table RGGB, reduced images already combined | File SensorInfo and AspectInfo checked against table, TIFF rotation | Measured ISO curve | File lens identity alone gives no calibrated correction |
| NEF, ZR | File black checked at 1008, table white scaling | File balance, measured Z f donor table | File RGGB | Nikon crop record checked against four grids, TIFF rotation | Measured patches | Nikon lens and vignette records plus fitted mapping |
| ARW, original α7 | SR2 levels | File gains, measured α7 III donor with red correction | File Bayer | EXIF dimensions, TIFF rotation | Estimated from the image | File correction packets where present |
| ARW, α7 IV | File 0x7310 and WhiteLevel checked against 12/14-bit table | File balance, measured spectral table | File Bayer checked | File rectangle checked against sensor bounds, TIFF rotation | Measured ISO curve | File correction packets and measured lens scaling |

The GH5S uses Panasonic V5 compression. Add and Develop report an unsupported RW2 layout.

RW2, ORF and PEF keep the file’s white for scaling. For 12-bit and 14-bit photos, highlight rebuilding can use a lower clipping point when at least three Bayer positions show a sharp peak at nearly the same level, with almost no brighter samples. V8 tiles may include up to four extra encoded rows of variable length. The reader checks that the complete image fits within the tile’s bit count and bounds the unused tail; it does not decode those extra rows.

Panasonic V4 RW2 repairs isolated zero codes and small groups surrounded by exposed samples of the same Bayer phase. Detection uses the original codes for the damaged-row warning. ORF balances a consistent sensitivity difference between the two green phases in flat areas before interpolation, with the correction fading towards clipped highlights.

For RW2, ORF and PEF, Develop warns under **Profile** if 64 consecutive sites in a cropped row fall below half their black level, or a V4 sample exceeds 4098. With a black level of zero, genuine shadows can reach zero, so the warning needs 256 consecutive zeros. In interleaved ORF files, Develop also warns if exactly one field is filled with 0xFF. The photo still opens. A flipped bit or a run of 0xFF can still read as valid pixels, as can 64 KB blocks swapped within a file or pixels from another photo under the original header.

When a DNG links several exposures, Develop shows the first and says so under **Profile**. A linked preview alone does not trigger the notice.

DNG, RAF, RW2, ORF and PEF share a ceiling of 320 million sites. Before copying or decoding, Import checks the larger of the sensor and a padded DNG tile. Three RGBA16 planes must fit in the photo budget after reserving 400 MB. At 64 bytes per pixel, the working image must also fit in 75% of physical memory. Develop uses the same limit.

For other Canon stills, [canon_illumination.zig](../Zig/canon_illumination.zig) reads [PeripheralLighting](https://exiftool.org/TagNames/Canon.html#VignettingCorr) and the radial light samples in MakerNote 0x4015. It scales the radii by recorded pixel pitch and frame size and lifts all three channels together before colour rendering. An off switch, unknown layout or incomplete radial coverage disables the light correction. The measured R6 Mark III and 5D Mark IV paths keep their own calibration.

Some compact cameras store 17 pairs of radii and inward displacements in version 0x8004 of the same lens record. CR3 records such as 0x3060 and 0x3100 give relative changes at uneven radii. The dense 0x3040 grid ends at the corner. Fit displacement with the [R6 model](../Zig/r6_lens.zig) and require an inward, increasing map within one pixel at every knot. Apply illumination before resampling.

Without a usable warp, a steep rise in green at the same radius in three dark CR3 corners suggests the lens does not cover the sensor. Crop inside that rim. This removes the edge but cannot straighten lines.

For CR3 files with separate red and blue corrections, [r6_cr3.zig](../Zig/r6_cr3.zig) checks the dimensions, sampling margin and radial coverage. The non-compact 0x3040 and 0x3060 tables use relative shifts in CTMD item 9. The longer table needs a smaller blue shift. Leave small shifts alone there to avoid adding colour to aligned edges. On dense 0x3040 with 61 light samples, interpolate the 17 lateral samples at the distorted sensor radii and combine the shifts in one resampling. The channel scales are empirical. The newer 0x5002 layout requires matching samples in items 9 and 14.

For earlier CR2 files, read as-shot gains from ColorData or compact [WBInfo](https://exiftool.org/TagNames/Canon.html#WBInfo). Compact ColorData -3 repeats the black level, avoiding a border sample that includes the photo. Reduced ColorData 6 and 7 store quarter-scale [JFIF chroma differences](https://www.w3.org/Graphics/JPEG/jfif.pdf#page=4) before channel gains.

On general CR2 and CR3 stills, [LightingOpt](https://exiftool.sourceforge.net/TagNames/Canon.html#LightingOpt) identifies Highlight Tone Priority, which reserves one stop at capture. Restore that stop before the exposure edit. Only CR2 estimates a third of a stop for Standard Auto Lighting Optimizer up to ISO 800.

For CR3, use the normal and specular white levels at the recorded sensitivity. As on the R6 Mark III, meter grey against normal white after subtracting black. Apply the ratio of the usable range to that span through the shared tone curve. Earlier ColorData versions can have detail above specular white, so keep the full 14-bit range. Auto Lighting Optimizer changes the JPEG independently of the sensor levels.

Read Zig/raw_develop.zig alongside camera_profiles.zig and raw_noise.zig for precedence. The readers are dng_warp, gr3_dng, iphone_dng, iphone_mosaic, r6_mosaic, r6_identity, r6_container, cr2_ifd, zr_correct and arw2_input. Exposure offsets and lens fits are separate from sensor colour. ISO alone supplies neither.

## Where a sensor stops

A CR2 or a CR3 without a white we trust starts at the last code of its bit depth. Many Canon bodies scale the lowest and in-between ISOs down after readout, so blown areas stop earlier: 13422 instead of 16383 at ISO 2500 on the 5D Mark IV, about 13583 at ISO 100 on the 60D, 70D and 700D. The code also moves with the aperture. No tag gives it. The specular white in ColorData, which darktable uses, lies below real detail.

[raw_clip.zig](../Zig/raw_clip.zig) therefore looks for a code that towers over those below it. In one colour or more, it holds at least 100 samples and 16 times as many as any of the 64 codes below, not counting the nearest eight, over which lossy compression spreads a pile. Next to nothing may lie above it in any colour. It never goes below 70% of the range and ignores the last 2%, where nobody sees a difference. Without such a code the photo stays as it is.

That code sets the clipping level for [rebuilt highlights](camera-profiles.md#clipped-highlights) and caps the green samples used for metering. White stays at the last code of the file, because everything else is measured in units of it: the tone curve, the noise model, the colour noise threshold and what Auto, Highlights and Shadows read. A photo with a lamp in it therefore looks like the next one without. Making the lower code white and taking the difference back in the tone curve didn’t work. That curve bends towards white, which made unclipped skies up to 7 L lighter and bleached a yellow petal.

A white stated by the file (DNG, ARW and the R6 Mark III) stays, even where samples go higher.

## Order for experiments

Count distinct make and model strings with at least one CC0 file of each extension in the [raw.pixls.us index](https://raw.pixls.us/json/getrepository.php) on 27 December 2026. These are opportunities, not coverage.

1. DNG (217). The file can supply the whole calibration. Check mandatory opcodes, colour, orientation and actual samples before accepting.
2. ARW (98). Existing readers handle compressed, lossless and uncompressed. Check the crop and levels from the file, then source independent matrices. No assumption that every generation shares these tags.
3. CR2 (98). Similar reach but ColorData revisions, margins, slices and reduced modes need more work.
4. NEF (82). Separate compression families and private record versions first.
5. CR3 (29). Check container layouts, calibration versions and compressed tiles independently.

Proposed label for a file outside the checked cameras: “This camera hasn't been checked.” No new setting.

## When to open a RAW

Import, folder discovery and relinking list ARWs and DNGs by extension. Develop estimates colour for ARWs from other Sony cameras. Before counting an embedded preview, Add checks the sensor layout and data ranges in the bytes it already read. An intact preview can hide a truncated original. Unfamiliar DNGs still need the developed size. A fixed-width strip may have padding smaller than one sample, pair or packet. Any more leaves the row width ambiguous. A zero image dimension, an impossible storage offset or a short file means damage once the layout is recognised. Test a good file, then each broken field and a 1,024-byte prefix.

RAF, NEF, CR2 and CR3 distinguish missing camera settings from broken records. Import rejects impossible colour values, offsets and crop bounds before accepting a camera preview. A missing white balance can be estimated from the image. Develop shows the estimate under Profile. CR2 can include an odd number of masked rows because only the active Bayer rectangle needs complete pairs.

Import and Develop follow TIFF directory offsets and use the defaults for omitted fields ([TIFF 6.0](https://www.itu.int/itudoc/itu-t/com16/tiff-fx/docs/tiff6.pdf), pp. 13, 38–39). JPEG marker fill is legal before Exif and lossless scans ([T.81](https://www.w3.org/Graphics/JPEG/itu-t81.pdf), B.1.1.2). Canon can identify a camera by its name when the maker number is missing. Without a camera identifier, use the general reader.

For DNG, apply these rules.

| Group | What the reader finds | What happens |
|---|---|---|
| A | Missing or conflicting image directories, dimensions, offsets or counts. Unsupported storage, compression or sensor pattern. Truncated pixels, unsafe arithmetic or ambiguous packing. | Refuse and say why. Never retry a checked camera through another reader. |
| B | Bad framing, orientation, levels, calibration, white balance, exposure, noise data or correction. Unambiguous padding after the last row. | Keep each usable value. Replace only the damaged part with a neutral value, or skip that correction. Show estimates and unreadable lens corrections separately under Profile. |
| C | Unknown private tags, absent optional metadata with a defined default, optional instructions we can skip, storage beyond a complete JPEG. | Leave the picture alone. No notice. |

Check bounds, types and counts before every read in all three groups. A bad pixel offset stops the decode. A bad offset to a crop leaves the full active image. A damaged instruction length ends that list because the next instruction cannot be located safely.

Compressed Sony packets take one byte per site at both capture depths. If BitsPerSample is 65535, accept only compression 32767, Sony mode 2, an exact strip length and WhiteLevel 16383. Use the 14-bit range and mark it as estimated. The strip length alone cannot distinguish the two depths.

Sony distortion tables in 0x7037 use 11 or 16 samples. Read the count, since padding can repeat the last value. Check that the mapped radius increases throughout the crop, including between samples. A strong barrel correction can still be monotonic when its polynomial terms alternate in sign.

For Sony colour fringing, check the shift from green at the sample radii and the crop corner. Limit it to 0.2544% of the sensor radius so that a higher pixel count alone cannot rule out a lens. Check the filter margins separately in pixels.

For a rectilinear DNG warp, keep the specified crop when its samples fit. Otherwise narrow the field of view just enough to keep the four-tap filter inside the active image, with a single scale for all three colours.

## DNG geometry

Use sensor coordinates until lens corrections and the crop are complete. The same EXIF transform then places the picture, brush strokes and repairs. See [DNG 1.7.1](https://helpx.adobe.com/content/dam/help/en/photoshop/pdf/DNG_Spec_1_7_1_0.pdf), pp. 23, 29–31, 44, 58 and 62. The table covers the general reader. The camera readers above also check their specific layouts.

| Tag | Handling |
|---|---|
| Orientation | Honour all eight values, including reflections. If IFD0 omits the tag, check the raw directory and preview Exif. Otherwise show the stored orientation. |
| DefaultScale | Honour the default (1, 1). Refuse other scales because the output grid would need resampling. |
| BestQualityScale | Harmless at native resolution. This suggests an optional enlargement. |
| ActiveArea | Honour the active rectangle. Without it, use the full image. |
| MaskedAreas | Harmless outside ActiveArea. Black comes from the recorded levels and deltas. |
| DefaultCropOrigin, DefaultCropSize | Honour whole pixels relative to ActiveArea. Refuse fractional or out-of-bounds crops. |
| DefaultUserCrop | Honour the four fractions within the default crop, rounded to pixel edges. |
| OpcodeList1 | Honour gain maps on stored samples and supported Bayer defect and vignette corrections. |
| OpcodeList2 | Honour gain maps and supported linear corrections in the active area. |
| OpcodeList3 | Honour gain, radial vignette and supported rectilinear warps after demosaicing, including optional lens corrections. |

In OpcodeList1, honour FixBadPixelsConstant even when optional. On the Q3, keep zeros caused by clipped noise dark. Only points and rectangles named by FixBadPixelsList take precedence and exclude a patch from noise measurement. Skip a malformed list before marking any sites. Sweep the top and bottom edges of valid rectangles in row order so overlapping lists mark each pixel only once. Fill defects before cleaning, using original neighbours of the same colour. If a site has none, leave it alone and repair the rest. This keeps a black border outside the crop from cancelling repairs inside it. Because BayerPhase can be wrong, take the colour from the CFA at the active origin (DNG 1.7.1, pp. 22, 58, 111 and 112).

TrimBounds still requires a different crop. Skip unreadable lens corrections, including unsupported warps, and warn under Profile. Check the file’s switches after applying the available corrections. An absent or disabled correction needs no warning. Rebuild a preview with a notice from the original so that reopening it keeps the notice.

Ignore unused TIFF fields without following their pointers. Compression defaults to uncompressed (TIFF 6.0, pp. 30 to 31). A compressed stream still needs its compression tag.
For a Q3 without a reliable ISO, invert the measured shot-noise curve before interpolation. Prefer the file’s noise profile to a fit from the mosaic. Use the median across channels if the estimates agree within one stop. Otherwise keep the unknown sensitivity. Develop distinguishes missing ISO, unreadable ISO and conflicting values. Both values can be valid for the camera, so neither takes precedence.

## DNG admission and evidence

The existing checked readers take precedence. If none recognises a layout, `sg_raw_prepare` can use `Zig/dng_reader.zig` for a DNG with one full-size image. The seven earlier camera models cannot retry through this reader. The original α7 calibration applies only to ARW, so a DNG naming the ILCE-7 uses the general reader. The saved preview header lacks the full calibration, so generic DNGs bypass that cache. The returned handle owns its samples and calibration. Develop and export share the built-in profile stages. No external camera profile, sensitivity-based exposure correction or substitute preview is used.

- A full-frame image with no level, table or opcode corrections reuses its unpacked plane. The DNG read limit is one sixth of the photo memory budget, also for metadata rewrite checks.
- Read unsigned, scene-referred samples in row order. Refuse extra channels, non-unit row or column interleaving, sub-tile blocks and output-referred colour. See [DNG 1.7.1](https://helpx.adobe.com/content/dam/help/en/photoshop/pdf/DNG_Spec_1_7_1_0.pdf), pp. 20–23, 47, 56 and 97. Check new pixel layout tags together before decoding.
- Try the full calibration, then a single valid matrix. Keep the recorded white where possible. Otherwise use daylight. With no usable matrix, use the measured sensor mean for Bayer or linear sRGB primaries for RGB. An estimated start never changes the file or the Exposure slider.
- Missing WhiteLevel means 2 raised to BitsPerSample minus one, per plane. Black, black deltas and exposure offsets default to zero. The default CFA planes are red, green and blue. Analog balance defaults to one and camera calibration to identity. None of these defaults needs an estimate.
- Subtract the site or RGB triplet and its row and column deltas at the active origin. Divide by white minus the highest combined black on each sample plane (DNG 1.7.1 p. 99). Bayer has one plane.
- Follow LONG and IFD pointers to the full-size image ([TIFF Technical Notes, SubIFDs](https://www.alternatiff.com/resources/TIFFPM6.pdf), pp. 4–5). Support rectangular Bayer and interleaved linear RGB, strips or tiles. Uncompressed packed samples start on a new byte each row. Lossless JPEG support depends on frame layout, predictor and tables. Interleaved RGB scans can restart on whole rows. Each interval resets prediction and must end with valid padding and the expected marker (T.81 Annex H). Lossy JPEG and JPEG XL use the native RGB sample provider. Use the last linearisation value for codes beyond a short table. Ignore an empty table. Apply valid corrections in order, including the per-channel polynomials in lossy conversions.
- Lossless JPEG predicts before white clipping ([T.81 Annex H](https://www.w3.org/Graphics/JPEG/itu-t81.pdf#page=138), pp. 138–140). Preserve 16-bit sums for linear RGB. Refuse negative or overflowing sums in narrower scans. At 16 bits use modulo 65536. A category 16 difference has no amplitude in DNG 1.1 onwards. DNG 1.0 records sixteen amplitude bits instead (DNG 1.7.1 pp. 123–124). The two-table mosaic reader checks dimensions against each strip or tile, including rectangular tiles. For a complete 16-bit DNG 1.1 or newer mosaic scan it accepts up to seven trailing zero bits as well as the usual one bits. Only DNG 1.0 may end a byte-aligned scan with a single stuffed all-ones fill byte. A two-component 14-bit strip can include storage after the JPEG end marker. Only bytes through that marker belong to the image.
- Apply valid gain maps in list order before linearisation, on the linear active image or after demosaicing. Skip invalid maps. Mark a skipped required map as an estimate. A deferred projection ends the supported sequence.
- For Bayer mosaics on the general path, Colour limits the loss of colour separation when the balanced camera matrix contracts chromatic area in linear ProPhoto. Scale differences from D50 at constant Y towards unit area gain, by at most a factor of two. This is a rendering choice, not a correction to DNG metadata. Linear RGB may already be in a display space and skips it.
- Add the profile offset to the file exposure (DNG 1.7.1 pp. 36–37 and 63). For a positive sum, roll off the brightest channel before the tone curve. Apply the resulting gain to all three channels so bright colours keep their proportions. Fade in that gain and white recovery together over the first third of a stop so a small positive offset cannot switch the colour of a sky. Above white, use relative channel spread as well as the absolute difference so exposure does not turn small casts into coloured flecks. Zero and negative sums keep the usual Colour response.
- Compare the file’s read noise with the measured image. If the read variance alone exceeds the estimated total variance at white on every channel, use the estimate to avoid filtering away real colour.
- Use the declared strip offset. For ambiguous uncompressed data, compare same-colour neighbours with more distant samples of that colour. Require a clear winner across the possible readings. Never extend a short strip.
- Limits include unsigned samples, Bayer or interleaved linear RGB and supported compression. Monochrome and X-Trans need their own reconstruction. A camera name is never evidence of colour accuracy.

### Sample checks

From the [public repository](https://raw.pixls.us/), 43 of 48 CC0 files opened, covering 40 distinct cameras from 16 makers. These were inspection files. No colour tuning. Four conversions of the Canon EOS 5D Mark III count once. The uncompressed and lossless RGB pair (1031 and 1032) gave identical prepared pixel hashes. Both lossy conversions (1023 and 1033) opened. The general JPEG XL check used a synthetic RGB tile. It does not verify a new camera.

The five refusals were a monochrome Leica (974), invalid orientation 9 (1110), a fractional user crop (1265), exposure 0/0 (2055) and a short strip (5140). Nine opened images had no usable preview. Inspect Colour at 768 pixels against each available preview. All 34 pairs had the strongest brightness correlation upright. No visible sensor border. The Pixel 3a golf ball lost yellow saturation, the Lumia waterfall was darker and the DJI skyline was brighter. A camera preview is a separate rendering.

Compare 15 × 15 pixel patch medians against the [post-2014 Classic chart](https://raw.githubusercontent.com/colour-science/colour/develop/colour/characterisation/datasets/colour_checkers/chromaticity_coordinates.py) in D50 Lab, As Shot, with no exposure fitting. Count only coloured patches in the hue column. Chart editions and lighting are uncertain.

| File | Camera | Colour patches | Mean absolute hue error (degrees) | Grey patches | Maximum grey C* |
|---|---|---:|---:|---:|---:|
| 1376 | Pentax K-3 II | 18 | 3.46 | 6 | 3.4 |
| 2835 | Apple iPhone 8, partial chart | 14 | 4.15 | 4 | 6.5 |
| 4169 | Raspberry Pi IMX477 | 18 | 14.69 | 6 | 24.4 |

The iPhone greys are warm. The Pi chart is blue with clipped highlights. Neither establishes neutral colour. A file opening does not verify its white balance, lens corrections or Lightroom parity.
