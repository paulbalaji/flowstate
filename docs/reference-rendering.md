# Comparing RAW rendering with Lightroom

How to capture references in Lightroom Classic, score flowstate against them and avoid the traps we fell into. [lightroom-rendering.md](lightroom-rendering.md) covers single sliders, [raw-profiles.md](raw-profiles.md) the decoders and [camera-profiles.md](camera-profiles.md) the app's own colour. The results behind this page are in the [long version](https://github.com/paulbalaji/flowstate/blob/8a7493f32a8a9f81c59e7716b7824fdcfc8728b8/docs/reference-rendering.md).

There are two renderers, and a score belongs to one of them:

- **The app** develops with Colour or Monochrome. It isn't meant to be a copy of an Adobe profile.
- **The offline comparison** (`RenderPairs`, in [ProfileTIFF.swift](../Sources/RenderPairs/ProfileTIFF.swift) and [NativeExport.swift](../Sources/RenderPairs/NativeExport.swift)) runs the same decoder with an Adobe camera profile from your own Lightroom. It shows whether the decoder, lens corrections and exposure are right. The app never contains those profiles.

One original from each of the first seven cameras has met all targets offline, in Adobe Color and Adobe Monochrome, at 0 and +1 EV. The original α7 has no offline result yet. Check the change between exposures too. On the GR III, Monochrome changed too little even though both endpoints passed.

## References for every rendering loop

Start with one stage that fails and one prediction. Keep an unchanged control, change one thing, and repeat it on a second photo before you change a default. Keep untouched import, controlled neutral and Develop results apart. Lightroom's exports are the target. Use the projects below to design checks, and look at their licences before you reuse code.

| Reference | Use it for |
|---|---|
| [Adobe DNG SDK](https://helpx.adobe.com/camera-raw/desktop/dng-and-file-formats/digital-negative.html) | Order of opcodes, active area and crop. Its sample renderer is not the target |
| [Lightcraft at 5b3b1fd](https://github.com/storytold/lightcraft/tree/5b3b1fd555b6d19429f33a0da88c37340df22b6f) | [Table format](https://github.com/storytold/lightcraft/blob/5b3b1fd555b6d19429f33a0da88c37340df22b6f/crates/pipeline/src/color_table/decode.rs), [values above white](https://github.com/storytold/lightcraft/blob/5b3b1fd555b6d19429f33a0da88c37340df22b6f/crates/raw/src/profile.rs), [tone](https://github.com/storytold/lightcraft/blob/5b3b1fd555b6d19429f33a0da88c37340df22b6f/docs/default-tone.md) |
| [RawTherapee at 1924179](https://github.com/RawTherapee/RawTherapee/tree/1924179107995b01b73cdc7f4fe91e44fc8227a7) | Demosaicing. Pin every PP3 switch: it [clears the baseline exposure](https://github.com/RawTherapee/RawTherapee/blob/1924179107995b01b73cdc7f4fe91e44fc8227a7/rtengine/rawimage.cc#L1024-L1026) of integer RAWs |
| [ART](https://artraweditor.github.io/Reference.html) | Which profile table applies, and where tone goes |
| [darktable](https://github.com/darktable-org/darktable) | Edges on different surroundings |
| [LibRaw](https://www.libraw.org/docs) | Black, white, colour filter order and margins |
| [DCamProf](https://rawtherapee.com/mirror/dcamprof/dcamprof.html) | Neutral patches and patches of constant hue |
| [dcptool](https://dcptool.sourceforge.net/DCP%20FIles.html) | Matrices, table sizes, exposure offset and curve of a profile |
| [Colour Science](https://colour.readthedocs.io/en/latest/) | A second opinion on D50, Lab and ΔE00 |
| [Lightroom Classic SDK](https://developer.adobe.com/lightroom-classic/) | Options for capture and export |

## Targets

[reference_score.py](../Scripts/reference_score.py) compares full-size ProPhoto RGB16 files. A frame passes with a mean ΔE00 below 1, a p95 below 3 and an SSIM of linear Y above 0.99, on every pixel. First, the two Lightroom exports have to be identical and nine tiles have to match at zero offset.

Exit 0 is a pass, 1 a miss, 2 an invalid or excluded frame. Count exclusions in the total and never shift a candidate to help it. Look at any frame with `candidate_only_full_pct` above 0.05, because a pass proves nothing about clipping or fine detail. For a slider, compare each app with its own untouched photo, then check the absolute error as well.

## Capture a reference

You need the [comparison environment](lightroom-rendering.md#compare-with-lightroom-locally), Lightroom Classic and originals that nobody has edited. Keep originals, profiles, exports and reports private and outside the repository.

```sh
py=.build/metrics-env/bin/python
"$py" Scripts/reference_capture.py "$lab" --lightroom 16.1 --process 15.4 \
    --frame /path/to/q3.dng 'Adobe Standard v2' \
    --frame /path/to/canon.CR3 'Adobe Standard'
```

1. The script copies and hashes the originals into the new folder `$lab` and writes a manifest and `SilvergrainReference.lua` there.
2. Put a copy of the Lua file into `~/Library/Application Support/Adobe/Lightroom/Scripts/`. In Lightroom create the catalogue `$lab/SilvergrainReference/SilvergrainReference.lrcat`. Turn off automatic XMP and sync, and write down the RAW defaults.
3. Run **Scripts → SilvergrainReference** once and wait for the file `complete`. Check `readback.tsv`. If it stops, keep what is there and start a new folder.
4. Score import and neutral with `"$py" Scripts/reference_run.py "$lab" > "$lab/report.json"`.

| Folder | What Lightroom exports | What has to hold |
|---|---|---|
| `imported`, `imported_repeat` | A fresh import | Identical pixels |
| `neutral`, `repeat` | Camera profile alone, As Shot, [listed controls](../Scripts/reference_capture.lua) reset | Identical pixels at the start and the end |
| `perturbed` | The same at +1 EV | Brighter midtones |
| `look`, `look_repeat` | Imported profile named by `--look-pair`, or explicit Adobe Color with `--color` | Identical, and different from neutral |
| `mono`, `mono_repeat` | Adobe Monochrome, with `--monochrome` | Identical, with equal channels |

The Lua script checks the catalogue, Lightroom version, input path and listed settings. Don't assume other controls reset.

### Reuse the Silvergrain catalogue

Leave the test catalogue open between batches. Keep its first folder whole and outside any build folder. Pass that **first** run and a new output folder, with the same versions:

```sh
"$py" Scripts/reference_capture.py "$next" --reuse-catalogue "$lab" \
    --lightroom 16.1 --process 15.4 --frame /path/to/another.dng 'Adobe Standard v2'
```

Replace only the earlier test script in Lightroom's folder, then run it again. The script refuses a run that itself reused a catalogue, changed inputs and links. A reused catalogue is a warm session, so test a restart on its own.

### Check Adobe Color and Adobe Monochrome together

Supply both installed XMP files. A name and UUID alone left the pixels unchanged. Use `Adobe Standard v2` on the Q3.

```sh
"$py" Scripts/reference_capture.py "$pair" --reuse-catalogue "$lab" \
    --lightroom 16.1 --process 15.4 --frame "$raw" 'Adobe Standard v2' \
    --look-pair 'Adobe Color' --color "$color_xmp" --monochrome "$mono_xmp" --paired-look
Scripts/zig.sh render -- --q3-sdr "$raw" "$dcp" "$output" "$mono_xmp" --perturbed
```

`--paired-look` puts both profiles in `ev0` and `ev1`. Run `reference_run.py` separately on each, adding `--look-plus-one` for `ev1`. For +1 EV alone replace `--paired-look` with `--look-plus-one` at capture.

`--isolate-clarity` separates the Clarity inside Adobe Monochrome, `--isolate-color-noise` and `--detail-grid` the noise reduction and sharpening of Adobe Color. [raw-profiles.md](raw-profiles.md) lists the `RenderPairs` option for each camera. `--perturbed` goes last and adds 1 EV.

### Test lens corrections

`--lens-sweep` exports every combination of lens profile and automatic lateral colour correction three times, 29 files per photo. `--reverse-lens-sweep` turns the order round. [lens_sweep.py](../Scripts/lens_sweep.py) checks the result. Keep these runs apart from other captures.

## Traps

- **Never mix batches.** Match the hash of the RAW, the numbers for Temp and Tint and the pixels of the neutral export. Importing the same iPhone DNG again moved As Shot from 6050 K to 5350 K, a mean ΔE00 of 4.3. Two batches can agree on neutral and Color and still differ on Monochrome.
- **Choose references before you score.** Count each original once.
- **Reset white balance with numbers.** As Shot by name once left the last export warm.
- **The R6 Mark III doesn't repeat.** None of 45 untouched pairs matched. The cause is automatic lateral colour correction: 48 of 48 pairs matched without it, none with it. Leave untouched imports out for this camera, and don't use another setting in their place.
- **Adobe Monochrome contains Clarity +8.** Develop Clarity −8 cancels it. The app's Monochrome has none.
- **Noise changes the comparison on the Q3.** Above ISO 800 the offline comparison adjusts interpolation for noise in Adobe Color and Monochrome but leaves controlled neutral alone. A change from neutral then mixes two causes.

## Score what the app exports

[app_score.py](../Scripts/app_score.py) renders originals through the app and compares them with captured pairs. It reads a private TSV:

| Column | Value |
|---|---|
| `original` | The RAW. Relative paths start at the manifest |
| `reference`, `repeat` | The two Lightroom TIFFs |
| `treatment` | `import`, `neutral`, `color` or `mono` |
| `camera` | A name from [camera_check.py](../Scripts/camera_check.py), such as `LEICA Q3` |

```sh
"$py" Scripts/app_score.py "$lab/scores.tsv"
"$py" Scripts/camera_check.py "$q3" "$r6iii" "$zr" "$eos5div" "$a7iv" "$a7" "$gr3" "$iphone18pro"
```

The first three treatments all render Colour, `mono` renders Monochrome. The default `--path apple` is an old name for these profiles, and `--path matched` can't score anything because `RenderPairs` refuses it. `camera_check.py` needs no Lightroom. It checks that one file from each camera exports at full size, gets brighter at +1 EV and stays unchanged on disk.

## What we learnt for the engine

- **Contrast** needs one pivot per photo, measured on the full frame before white balance and Exposure. Smaller previews copy it. With the right pivot the curve is within 0.004 L*, with a fixed one 3.5 L*.
- **Whites and Blacks** are one curve for the whole photo, because Classic changed a patch equally on dark and on light surroundings.
- **Highlights and Shadows** are local, because there Classic did not. The guide reaches as far as the picture is large, so the pyramid runs down to a long edge of 24 px. Four samples have to agree before the guide moves. Without that rule flat steps had a rim of up to 6 L*.
- **Masks never change that measurement**, or a mask would alter Highlights outside its area.
- **Exposure from masks** joins Basic Exposure before the curve. After it, bright skies lost colour.
- **Above white**, only what all three channels share is kept. One channel alone could turn a white highlight blue.
- **Crops:** a straightened crop rounds the long edge and scales the short one, which matched 24 of 24 sizes from Classic. Rounding both matched 7. A straight crop rounds origin and size in sensor pixels, then turns.
- **Grain** is one field per finished picture, scaled to its long edge, so a crop keeps the same grain. Standard was matched to Classic on grey charts. The other three are our own.

Rejected:

- **One curve or grey mix that turns our Monochrome into Adobe's**: mean ΔE00 stayed above 1.3 on 18 photos.
- **A wide blur for the +8 Clarity**: halos.
- **A softer RAW curve above white**: fewer white pixels, no more detail, and worse on 9 of 28 renders.
- **A cubic Contrast curve around a fixed pivot**: tones swapped order.
- **Extra room for detail in Highlights and Shadows**: [US 8,831,340 B2](https://patents.google.com/patent/US8831340B2/en#claims) describes such a method. Read its claims first.

## Known limits

- Classic's Highlights and Shadows depend on parts of the picture far away. Ours do so only partly.
- Classic measures its Contrast pivot in a way that depends on 8 px blocks and changes at 2048 and 4096 px. On [right-edge charts](../Scripts/contrast_boundary.py), halving at step n matched a width of round(original width / 2ⁿ), ties up. Drop or duplicate the last column as needed before averaging pairs. Reflection predicted the wrong direction.
- At +2 EV more of our pixels are white than Classic's: 3.1% against 0.3% on seven photos.
- Adding the Apple ProRaw gain map alone made Colour worse. For a mask, sampling gain before Exposure and applying the edit before the embedded curve came closer. Basic +2 EV gave a different target.
- On the α7 IV a white pixel can get slightly darker between +2 and +4 EV.
- The evidence for the iPhone 18 Pro is three linear DNGs from one shoot. For ZR lenses it is one zoom.
