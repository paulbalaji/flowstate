# RAW decoding and the offline comparison

The app and `RenderPairs` share the [decoders](../Zig/raw_develop.zig). The app uses [its own colour](camera-profiles.md). Only the comparison uses Adobe profiles. See [supported files](../README.md#required-raw-cameras), [capture and scoring](reference-rendering.md) and [earlier trials](https://github.com/paulbalaji/flowstate/blob/8a7493f32a8a9f81c59e7716b7824fdcfc8728b8/docs/raw-profiles.md).

## Decoding by camera

Import reads the same camera settings as Develop before accepting a preview. A strip ends at its declared byte count. Another preview can follow it. Both [CR2 paths](../Zig/cr2_ifd.zig) read the sensor area, slice widths and gains before choosing a calibration. An early unsliced layout has no slice tag. Other layouts need it to put the rows in order.

Check samples first. A profile can hide a decoder fault.

**Bayer mosaics** go through [bayer.zig](../Zig/bayer.zig), which starts from Malvar, He and Cutler's linear interpolation (ICASSP 2004). On the Q3, ZR and R6 Mark III, lens corrections run on the sensor grid with its full margins. Crop and rotation come after them.

After lens alignment, [Bayer colour reconstruction](../Zig/bayer_colour.zig) estimates colour relative to light across both phases of the mosaic. Where light reverses sharply along a row or column, it looks two pixels away because the nearest samples can share the same false colour. The estimate preserves each pixel’s light and weakens near strong colours and in noise. It needs a noise calibration. X-Trans, linear DNG and reduced colour files skip this step, including Nikon RAW Size S, Canon mRAW and sRAW and reduced Sony ARW.

- **Leica Q3.** From ISO 100 to 500 neighbours share interpolation directions. An interpolation that knows about noise fades in from ISO 800 to 3200. A code of zero is a dead pixel only if the file lists the opcode for it. The repair looks further in the last eight columns, because some files have dense strips of zeros there.
- **Ricoh GR III.** Green in smooth areas uses differences, green at edges uses ratios, because ratios amplify noise. The masked strip is read before the digital gain, so its black stops at 1024 even when the file says more.
- **Canon EOS R6 Mark III.** The fringing correction comes from the CR3's own data, for any lens. The two copies must agree when both are present. A table with no colour displacement counts as uncorrected. Its scale constants in [r6_cr3.zig](../Zig/r6_cr3.zig) come from pairs of CR3 and DNG files.
- **Canon EOS 5D Mark IV.** On full-size mosaics the masked columns give a black level for each colour plane. If the levels differ by at most one code, all planes move to the lowest. A wider spread needs to fit the noise in the masked columns. In that case the planes share the mean. A zero sample can be a clipped shadow. Dual Pixel files use the main image. Only the offline comparison tries a second interpolation for resolved dark green pairs at upright ISO 100.
- **Nikon ZR.** Missing colours average a directional and a relative estimate. [zr_lens.zig](../Zig/zr_lens.zig) turns Nikon's own polynomials into a map per colour, on the grid sizes that Lightroom's DNG converter uses. An unknown lens record is skipped.
- **Sony α7.** Compressed ARW uses the same 32-pixel packets and curve as the α7 IV. Use the EXIF dimensions when there is no explicit crop. The vertical margin gives the left margin too, with any packet padding on the right. Apply lateral colour and enabled distortion tables in one pass. The ARW lateral correction packet stores 11 or 16 samples per colour. Blue starts immediately after the last red sample, so use the recorded count for both the split and the radial spacing. Before sampling, bound the red and blue shifts relative to green across the crop. Skip both colour maps if the bound exceeds eight pixels or a bicubic sample would leave the frame. This keeps damaged tables from blocking an otherwise readable photo. Shading is unverified.
- **Sony α7 IV.** Directional interpolation, because the relative one lost badly at ISO 12800. The app corrects lateral colour, but neither distortion nor shading. The optical centre is half the size of the converted DNG, not of the visible area. The knots follow [RawTherapee's convention](https://github.com/RawTherapee/RawTherapee/blob/19241791/rtengine/lensmetadata.cc#L235-L264).
- **iPhone 18 Pro.** ProRAW is already balanced, so its neutral is (1, 1, 1) and the light has to come from `AnalogBalance`. Colour uses the embedded ProRAW map and curve together when present. It keeps the mean gain at each brightness and halves the differences between areas. A Bayer DNG's `OpcodeList3` gain map is separate and runs after demosaicing, before rotation.

## X-Trans RAF

[The reader](../Zig/raf.zig) needs the crop origin and size, 6 × 6 filter pattern and uniform black level. Without the crop, masked columns can appear in the picture. Missing gains use the same white balance estimate as other mosaics.
[Dynamic range and D Range Priority](https://app.fujifilm-dsc.com/en/manual/x-t5/menu_shooting/image_quality_setting/index.html) can reserve one or two stops for highlights. Restore those stops from the [recorded settings](https://exiftool.sourceforge.net/TagNames/FujiFilm.html), leaving exposure unchanged if absent.
Metal estimates green, refines it at red and blue sites and fills the missing colours in bands. Alternating colour differences pull green towards the measured sample. Two further passes revisit fine texture to reduce coloured specks on leaves and wires. Both back off where the local colour difference outweighs the detail, to preserve coloured edges. Compare with [the Zig reference](../Zig/xtrans.zig) across band edges. The shared Colour and Monochrome profiles use the general estimate. Bayer RAFs need a separate reader.

## Other Sony ARWs

- Check strip bounds, dimensions and compression together. Ignore surplus bytes after a complete fixed-size strip. Only the packet reader uses the packet curve. For a widescreen EXIF crop, check both the 3:2 margins and the right packet padding.
- Older 12-bit strips use little-endian pairs or differences down each column, including eight hidden rows. Both use the same 14-bit scale as the file levels. See [flashraw’s Sony format notes](https://github.com/ybouane/flashraw/blob/db36861970123ab3528a3e84fab3439ba04a98f1/docs/formats/sony.md) (MIT or Apache 2.0).
- Keep pixel placement and data bounds mandatory. If camera metadata fails, use the available sensor area, upright orientation, nominal levels or the shared sensor matrices as needed. Without gains, estimate white balance from the picture, starting from daylight. Flag the estimate in Develop and skip the disk preview cache so the warning survives reopening.
- Lossless tiles use their own [TIFF offsets and lengths](https://www.itu.int/itudoc/itu-t/com16/tiff-fx/docs/tiff6.pdf) (TIFF 6.0, pp. 66 to 68). Full-size tiles hold Bayer groups. Reduced tiles hold balanced YCbCr with separate luma predictors and [lossless JPEG differences](https://www.w3.org/Graphics/JPEG/itu-t81.pdf) (T.81, pp. 136 to 138). Remove the capture gains before the common white balance step.
- Compression 32766 uses a separate wavelet stream per tile. Rebuild the two greens before red and blue, then linearise the codes. The transfer curve is an estimate. Format references are [Lightcraft on ARW6](https://github.com/storytold/Lightcraft/blob/89af844400c6eb80bef837164cd4c161feb5b7b2/docs/arw6-compression.md) and [flashraw on Sony formats](https://github.com/ybouane/flashraw/blob/db36861970123ab3528a3e84fab3439ba04a98f1/docs/formats/sony.md), both Apache 2.0. No camera tables are required to choose a decoder.

## Full-size RAW export

On Metal, work backwards from each output rectangle through Grain, the crop and lens correction to the sensor samples its filters need. Include neighbouring pixels and keep masks in photo coordinates. Measure tone, Glow, Clarity, Dehaze and noise across the scene before using their results in each band. Repeating earlier filters for later measurements avoids keeping a second full-resolution working image. Heal reads the original before this step because a donor can be anywhere in the photo.

The native export test in `Zig/region.zig` checks the seams, a short final row and stopping with both page-aligned and offset destinations.

## Render the offline comparison

You need a matching Adobe camera profile (`.dcp`) from your own Lightroom. Supply Adobe Color or Adobe Monochrome as XMP. Use a new destination for the 16-bit ProPhoto TIFF.

```sh
Scripts/zig.sh render -- --q3-sdr "$raw" "$dcp" new.tif "$xmp" --perturbed
```

| Camera | Controlled profile | Untouched import with Adobe Color (calibrated ranges) |
|---|---|---|
| Leica Q3 | `--q3-sdr` | `--q3-import` at ISO 100 to 500. `--q3-import-detail` at the same ISOs and from 3200 to 12500 |
| Ricoh GR III | `--gr3-sdr` | `--gr3-import`. `--gr3-import-detail` at ISO 500 only |
| R6 Mark III | `--r6-sdr`. `--r6-lens` adds distortion and shading for three RF primes at upright ISO 100, 0 EV only | None |
| 5D Mark IV | `--5d4-sdr`. `--5d4-color-detail` for Adobe Color at ISO 2500 to 8000 with all four black levels at least 2047 | `--5d4-import` at upright ISO 100 |
| Nikon ZR | `--zr-sdr` | `--zr-import` at ISO 100 |
| α7 IV | `--a7iv-sdr` | `--a7iv-import`, with the lens profile (`.lcp`) as the last argument. FE 50mm F2.5 G for compressed or uncompressed, FE 24-105mm F4 G OSS for lossless |
| α7 IV, lossless ISO 12800 | `--a7iv-sdr-noise`, `--a7iv-mono-noise` | `--a7iv-import-noise`, also with the `.lcp` |

For neutral, use `-sdr` without XMP. For +1 EV append `--perturbed` to a controlled render except `--r6-lens`.

Where [green recovery](../Zig/profile_headroom.zig) runs, it precedes the camera matrix. The shoulder compresses exposed peaks, then undoes the exposure for HueSatMap. Exposure returns before the camera profile's colour table. Filter import colour noise before the XMP correction or a change in colour can change lightness.

### Render an iPhone 18 Pro SDR comparison

```sh
Scripts/zig.sh render -- --iphone-sdr "$dng" "$dcp" new.tif "$xmp" --perturbed
Scripts/zig.sh render -- --iphone-import "$dng" new.tif
```

Import applies baseline exposure, Apple's gain map in sensor coordinates, then the embedded curve. Keep values above 1 through the gain lookup. Compare only with an exact repeat from the same session.

### Check decoder samples

LibRaw is for checks only. Pin this revision. [The ZR probe](../Scripts/zr-probe.mm) checks only that the headers and library both report `0.23.0-Snapshot202611`.

```sh
git clone https://github.com/LibRaw/LibRaw.git .build/LibRaw
git -C .build/LibRaw checkout --detach 2dba47617082c23ac149d4840457c468f0f5e632
make -C .build/LibRaw -f Makefile.dist library CXX=clang++
export LIBRAW_ROOT="$PWD/.build/LibRaw"
Scripts/profile-probe.sh FILE.RAW PROFILE.dcp auto --output NEW_FOLDER
Scripts/zr-probe.sh --mosaic FILE.NEF_OR_CR2 NEW.bin
```

[profile_render.py](../Scripts/profile_render.py) takes the probe folder. Choose `--stage` from `matrix`, `map`, `look`, `tone` and `colour-tone`. [zr_he.py](../Scripts/zr_he.py) is the only way to render High Efficiency★ files. The app refuses them ([#108](https://github.com/paulbalaji/flowstate/issues/108)). [colour_edges.py](../Scripts/colour_edges.py) counts colour edges that are missing, false or reversed. A lower mean ΔE00 often hides those.

The tests with real photos are in [test_reference_render.py](../Scripts/test_reference_render.py). They skip unless `RENDER_PAIRS` and the variables for the photo and profile are set, such as `ZR_NEF` and `ZR_DCP`.

## What to know when you compare

- Compare Canon's inclusive R6 Mark III crop. LibRaw 0.22.1's visible rectangle omitted the last row and column.
- For linear JPEG XL tiles read ImageIO's RGB16 data provider directly. Each word holds a ten-bit index. Drawing converts colours and shifting loses low bits. Use the last table entry for overflow before subtracting black and scaling to white ([DNG 1.7.1](https://helpx.adobe.com/content/dam/help/en/photoshop/pdf/DNG_Spec_1_7_1_0.pdf#page=99), pp. 27 and 99).
- Lightroom's colour noise reduction leaves a pattern of two pixels in rows and columns. Sample all four phases equally. An even step can reverse a result. The pattern follows the sensor, so it turns with a portrait photo.
- Its shadows depend on distant parts of the picture. Brightening only the outer area darkened protected shadows by 1.5 L*.
- Its ProPhoto exports use few codes near black: 0, 32, 64, 95, 126. That isn't a different black level.
- The DNG SDK clips a chart at +1 EV where Lightroom compresses it.

## How the fitted tables were made

Most fitting scripts are gone. Detail fits predict Lightroom Classic 16.1 (process 15.4) minus the preceding render. Ridge penalties add to the diagonal of the least squares problem.

**Highlight shoulder**, `PatchShoulder` in [profile_headroom.zig](../Zig/profile_headroom.zig). Synthetic neutral patches from [profile_patches.py](../Scripts/profile_patches.py), no photos, at zero baseline and with the gain varied through `AsShotNeutral`. Each row is gain, knee and width. Knee and width minimise the mean error on 22 input levels up to 1. Gains outside 1.5 to 4 weren't measured and are refused. The green recovery beside it was chosen on two sweeps of green patches.

**R6 Mark III detail**, [r6_detail.zig](../Zig/r6_detail.zig). ISO 100 with the RF45mm F1.2. A 5 × 5 window of Lab differences gives a Lab correction, separately for red, green and blue sites. Lightness used 64 patches from two photos, chroma one photo in Adobe Color. The damping for the RF20mm was chosen on two photos and checked on two others.

**5D Mark IV colour, the ISO 100 fit**, `_PHASE` in [canon_color.py](../Scripts/canon_color.py). Four upright photos at 0 EV in Adobe Color, every 13th row and column. The inputs are three means of four neighbours minus the centre. Each photo is solved three times with new weights, a penalty of 0.001 per sample and at the end the median across photos.

**5D Mark IV Monochrome detail, the 5D Mark IV fit**, `_CANON_PHASE` in [mono_detail.py](../Scripts/mono_detail.py) and in [canon_mono_detail.zig](../Zig/canon_mono_detail.zig). Three photos at ISO 2500, 4000 and 6400, 0 EV, for files with a high black level. A 9 × 9 window of encoded grey, target minus its window mean, every 40 px, ridge 0.00001.

**5D Mark IV at +1 EV, the two-frame calibration**, [canon_sensor_detail.zig](../Zig/canon_sensor_detail.zig). Two photos at ISO 6400, in Monochrome. It predicts the grey difference from neighbouring greys and from sensor differences of the same colour, divided by the As Shot neutral. Every 32 px from (10, 10), one fit per grey level, ridge 0.1.

**5D Mark IV colour at high ISO**, [canon_color_phase.zig](../Zig/canon_color_phase.zig). The same three photos as for Monochrome, at 0 EV in Adobe Color. 5 × 5 groups of neighbours times four terms, 1, a/s, b/s and 32/s − 0.67 with s = max(24, L + 16). About 100,000 samples, ridge 300.

**α7 IV colour**, [sony_color_detail.zig](../Zig/sony_color_detail.zig). One lossless photo at ISO 12800, only its +1 EV pair in Adobe Color. All four sites of a 2 × 2 block every 32 px. 5 × 5 groups in Lab, weights interpolated between L* 25 and 75, ridge 64. No second scene was tested.

**α7 IV Monochrome, the single-frame calibration**, [sony_mono_detail.zig](../Zig/sony_mono_detail.zig). The same photo at +1 EV, 87,756 sites, 9 × 9 windows of encoded grey, ridge 0.25. The shadow weights also use sensor differences and fade out between codes 8192 and 24576. Using them everywhere made false bright spots.

**Where the other constants come from:**

| Constants | Based on |
|---|---|
| Q3 demosaicing at low ISO, **also in the app** | 17 public photos from two shoots |
| Noise per camera from ISO 1600, in [raw_noise.zig](../Zig/raw_noise.zig), **also in the app** | Public RAWs. The ZR and iPhone have no built-in values and use the file's or a measurement |
| Q3 import detail | 14 to 17 photos at ISO 100 to 500, six from one shoot at 3200 to 12500 |
| GR III Monochrome | Two or three photos per ISO |
| ZR imports, profiles and texture | Six photos from one shoot with one zoom, ISO 100 |
| ZR High Efficiency★ | 13 photos from the same shoot |
| iPhone import and profiles | Three ProRAW files, one per rear camera |
| α7 IV Monochrome contrast | One compressed and five lossless photos |
| Clarity +8 in Adobe Monochrome on the R6 Mark III | 14 photos, ISO 100 |
| `chartGray` | A synthetic sweep of 72 hues |
| Exposure baselines | Converted DNGs. The 5D Mark IV fit used one full-size photo for +0.35 EV and two reduced RAWs for +0.20 EV |

Most fits were scored on the photos that made them, so their scores say little about other photos.

## Rejected

For the decoder, which the app shares:

- **Relative interpolation on the α7 IV**: mean ΔE00 rose from 3.5 to 4.2 at ISO 12800.
- **The smaller gradient decides the green direction**: 0.67 to 0.97 on the Q3.
- **LibRaw's default demosaicing**: more neutral error than DHT on every photo. More AAHD or DCB in the mix helped one camera and hurt others.
- **A quarter of the neighbouring chroma on the ZR**: worse on all six imports.
- **A whole pixel for the ZR's optical centre**: helped the script, hurt the app.
- **One DNG's calibration for every α7 IV**: worse even on its own photo.

For the comparison:

- **Corrections learned per photo**: needed several renders each and failed on the next shoot.
- **White in Monochrome wherever the camera clips**: 132,384 false edges on one photo.
- **Extra shoulder and green recovery on the 5D Mark IV** lowered mean ΔE00 but missed every white in an ISO 6400 Monochrome trial.
- **A second automatic black correction** made dark greys worse on all seven charts.
- **The full XMP correction at +1 EV** when it was fitted at 0: more false edges on the ZR and iPhone.
- **Block-based black from the scene**: predicted 0.13 L* where Lightroom moved 0.87.
- **Larger colour guides or a second smoothing pass**: lost saturated edges.
- **Rounding to Lightroom's codes near black**: more false colour steps.
- **One camera's detail weights on another**: false colour changes on Sony and Canon.

## Known limits

Of 198 controlled 0 EV exports from 99 public photos (both Canons, α7 IV and ZR), 177 passed offline. Six had ambiguous alignment. Fourteen originals informed the corrections and none was unseen. Up to ISO 1600 it was 170 of 176. Above that, Adobe Monochrome passed 7 of 11 and Adobe Color 0 of 11.

- High-ISO imports miss the colour target on the Q3 and α7 IV. Stronger smoothing hid real edges on all six Q3 files. Check black subtraction and clipping on neutral first.
- All α7 IV tuning at ISO 12800 used one lossless photo. A discarded fit passed at 0 and +1 EV in Monochrome only.
- The controlled R6 Mark III comparison requires full-size frames. The app can also open some 1.6× crops. Extract single photos from a RAW burst first.
- [raw_rescue.py](../Scripts/raw_rescue.py) writes diagnostic mosaics only. [ZR](../Zig/dng_warp.zig) rejects the DNG version tag. [5D Mark IV](../Zig/r6_mosaic.zig) needs a tiled subimage. The script writes strips in the main image.
- Bayer files from the iPhone, JPEG XL files and the front camera have no colour comparison.

## Public samples

- Leica Q3: [Photography Blog](https://www.photographyblog.com/reviews/leica_q3_review), [Fotopolis](https://www.fotopolis.pl/testy/aparaty/36832-leica-q3-pierwsze-wrazenia-i-zdjecia-przykladowe-raw), [Photolari](https://photolari.com/leica-q3-que-tiene-de-especial-esta-compacta-de-6000-euros/)
- Ricoh GR III: [Photography Blog](https://www.photographyblog.com/reviews/ricoh_gr_iii_review), [raw.pixls.us](https://raw.pixls.us/) 3115
- R6 Mark III: [Photography Blog](https://www.photographyblog.com/reviews/canon_eos_r6_mark_iii_review), [CC0 samples](https://github.com/ddddavid-he/lightcraft-r6iii-cc0-samples)
- 5D Mark IV: [Photography Blog](https://www.photographyblog.com/reviews/canon_eos_5d_mark_iv_review/sample_images), [dkamera](https://www.dkamera.de/testbericht/canon-eos-5d-mark-iv/beispielaufnahmen.html), raw.pixls.us 980 to 983 and 986
- Nikon ZR: [dkamera](https://www.dkamera.de/testbericht/nikon-zr/beispielaufnahmen.html), [Photography Blog](https://www.photographyblog.com/reviews/nikon_zr_review)
- α7 IV: [dkamera](https://www.dkamera.de/testbericht/sony-alpha-7-iv/beispielaufnahmen.html), raw.pixls.us 6932
- iPhone 18 Pro: [Prophotos](https://www.prophotos.ru/reviews/25128-test-iphone-18-pro-zachem-ayfonu-diafragma)

Apart from the CC0 set we haven't checked their licences. Use them for tests and don't put them in the repository. File formats: [DNG 1.6](https://paulbourke.org/dataformats/dng/dng_spec_1_6_0_0.pdf), [lossless JPEG](https://www.w3.org/Graphics/JPEG/itu-t81.pdf), [Nikon tags in ExifTool](https://github.com/exiftool/exiftool/blob/master/lib/Image/ExifTool/Nikon.pm).
