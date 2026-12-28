# How flowstate works

## Current boundary

- [build.zig](../build.zig) builds the engine and the [executable entry point](../Zig/main.zig) for Apple Silicon, targeting macOS 14 with M1 instructions and runtime safety checks. SwiftPM builds a static host and the developer tools. The app, tools and checks use the same Zig object.
- [Portable Zig](../Zig/portable.zig) handles workspace transitions, layout, selection, shortcuts, slider gestures, capture times, histogram bins, colour tables, curves, crop geometry and thumbnail bounds. The portable tests also run on Linux. [SQLite](../Zig/catalogue.zig) owns the schema, queries, transactions and writer checks. It delivers pages of keyed photo records, merges updates in a batch and stores each photo’s `rendering` value in its own column. Swift Codable supplies typed snapshots for the Mac.
- The [project model](../Zig/model.zig) owns photo identities, searchable fields, metadata ranges, facet counts, ordering, recent edits and Undo batches. The Mac supplies Unicode normalisation, ImageIO metadata and UndoManager grouping. SwiftUI observes the published records and visible order after each save. Relinking changes the path key while keeping the same identity for each original and virtual copy until the project closes.
- [Edit batches](../Zig/edits.zig) apply settings groups for Paste and Sync, or individual changed controls for Auto Sync. [Jobs](../Zig/jobs.zig) queue slots in fixed lists of import URLs and export plans, plan RAW and JPEG pairs and allocate names. Native tasks perform file operations and acknowledge results. A cancelled batch leaves committed work intact.
- [Develop sliders](../Sources/Flowstate/DevelopSlider.swift) use [Zig geometry and gestures](../Zig/slider.zig). SwiftUI draws the controls.
- SwiftUI and AppKit own the event loop, views, text, accessibility and native dialogs. Swift still hosts project selection, file monitoring, presets and parts of the processing pipeline. Apple frameworks provide image containers, colour management, Core Image and GPU execution. See the [remaining migration](https://github.com/paulbalaji/flowstate/issues/64). Keep imaging research and experiments separate in Neuro.

## Masks

The [Develop C interface](../Zig/include/develop.h) exposes linear, radial and brush masks to preview and export. The catalogue stores the JSON snapshot. Panel work is separate. Pass a mask handle in `sg_develop_settings.masks` and keep it alive through rendering. Each render size and concurrent render needs its own handle. An absent handle means no local adjustments.

### Saved edits

Keep one UTF-8 JSON value for copy, paste, sync and undo. A minimal example darkens a sky by half a stop and cuts out an ellipse.

```json
{"version":1,"orientation":1,"masks":[
  {"id":"sky","name":"Sky","edits":{"exposure":-0.5},"components":[
    {"id":"top","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,0.6]}}},
    {"id":"cut","combine":"subtract","shape":{"radial":{"centre":[0.4,0.4],"radii":[0.1,0.2],"angle":15,"feather":0.5}}}
  ]}
]}
```

- IDs are unique among siblings. Keep them across moves and edits, and give a duplicate a fresh ID. List order determines the order of composition. A group contains one list of components with no further groups. The first component always starts the selection, even after deletion.
- `enabled` defaults to true, `amount` to 100 percent (0 to 200), `invert` to false. Inversion is available on each component and on the whole mask. Inverting a linear component swaps its ends, as Lightroom does, so the slower part of the falloff changes sides. Everything else inverts to the complement. Add combines coverages as a union, subtract multiplies by the complement and intersect multiplies coverages. Independent masks add weighted slider amounts before each stage.
- Exposure runs from −4 to +4 stops and hue uses degrees. Sharpness accepts 0 to 100 and maps to global Amount 0 to 60. Local Clarity softens at three quarters of the global setting and reaches global +75 at +50 and +100 at +100. Positive local Dehaze reaches global +62.5 at +50 and +100 at +100. These conversions precede weighting and addition. Raising local Whites brightens every tone alike by up to 74 percent at +100 and rolls off at white, on RAW and finished pictures. Lightroom Classic 16.1 gave 1.18 times the light at +25 and 1.37 times at +50 on one photo of each. Larger amounts are extrapolated, and lowering local Whites still follows the slider for the whole photo. The other controls use signed percentages. Noise changes luminance reduction down to zero. On RAW photos, add the weighted Exposure of every mask in stops to Basic Exposure before white recovery and the camera curve. Use the original sensor values for recovery weights. On finished pictures keep the existing white point. Temperature and Tint shift the already balanced picture and preserve white. XMP import leaves masks with negative Sharpness or local Hue unapplied.
- `sg_masks_read` copies the input. Status 3 locks a newer record. Preserve its bytes through `sg_masks_json` and release the handle. The caller must preserve the previous record on any failed edit. A non-zero mask or component edge or feather outside the radial shape is reserved and rejected.
- `sg_preset_read` imports Camera Raw correction groups from XMP. A correction with unsupported fields or components remains in the record with its name, reason and ordered source fields in `unsupported`. Enumerate `sg_preset_key(preset, false, index)` for unapplied names. The preset owns this handle. Copy the JSON before releasing the preset. For a photo from a Lightroom catalogue, `sg_masks_stored` sets the orientation of its file and leaves out the masks with `unsupported`.

### Coordinates and rendering

Store centres and line ends as fractions of the original unrotated axes. The record carries the EXIF orientation. The input picture is upright. Both radii use the original long edge, angles are clockwise degrees and radial feather runs from 0 to 1. Imported XMP can instead supply `diagonal: true` with the half diagonal in original axis fractions. Its components can be negative after `sg_masks_add` moves a mask to a photo stored another way up. Resolve those corners with `Selection.init` at the destination size before editing handles.

`sg_mask_handles`, `sg_mask_hit` and `sg_mask_drag` project through framing, lens corrections, manual rotation and resize. `sg_masks_overlay` writes one float per output pixel. Rendering samples coverage before the frame is resampled, so neighbourhood filters see the whole picture.

A [brush](brush.md) component stores a 64-digit hexadecimal head in `shape.brush`. Catalogue rendering version 5 keeps the actual strokes in `brush_nodes`. Each SHA-256 digest covers the parent marker, optional parent digest and little-endian stroke bytes. One lift saves the node and photo together. Each stroke has a 1 MiB limit, with 64 MiB across distinct reachable strokes per edit. The catalogue keeps detached nodes for Undo. The 8 MiB mask JSON limit still applies.

Brush points use the upright original axes and long-edge radius. Bind the verified heads with `sg_brush_bind` before rendering. Follow edges reads the same unedited native sRGB guide throughout a stroke and on replay. CPU Develop and Metal sample the same native 16-bit coverage before transforming or reducing the result. Saved brush previews use the original through the export path. Live opaque pictures without repairs use the Metal preview at native input resolution. RAW, transparency and repairs use the CPU colour stages.

The CPU caches up to 256 MiB of 16-bit weights per handle, then evaluates additional layers on demand. `sg_masks_prepare` accepts the preceding snapshot to reuse unchanged planes and stage revisions. Metal evaluates the same shapes from compact commands in the affected passes. No masks or cached planes are stored in the global slider values.

## Develop canvas

[PhotoCanvas](../Sources/Flowstate/PhotoCanvas.swift) keeps one request in flight per view and replaces pending requests with the newest edit. For opaque JPEG, HEIC, PNG and TIFF originals, Zig decodes a reduced ProPhoto RGB source once and directs the [Metal plan](../Zig/preview.zig) into a texture. The host converts it to an sRGB proof on the GPU. Core Animation handles the display profile. RAW treatments, transparency and offline previews still use their reference processing before presentation. Export always starts from the original.

The photo and Navigator sample the same unmarked texture. Clipping reads the nearest codes. The histogram reads back only 768 counts. At 100% and 200%, a [native region](../Zig/region.zig) covers the visible part of the photo.

A covered window can finish rendering before Metal can present a frame. Fit and Navigator keep a picture in place until presentation. Checking the original requests fresh pixels on the same surface so a drag keeps its last frame. If Metal gives no answer for a second on a visible window, the surface logs the missed presentation and retries the latest prepared texture.

On an idle Mac, run `Scripts/zig.sh timing -- edit PHOTO1 PHOTO2 PHOTO3 PHOTO4` with four local photos, or `timing -- masks RAW1 RAW2` to drag a gradient with one and five masks. The tool creates a disposable project, drives the front window and restores focus. Set `FLOWSTATE_TIMING_RAW` to a private output prefix for the sample log. Use actual drawable presentation times for the canvas and transaction markers for SwiftUI. Missing display times stay missing.

Heal repairs the photo before anything else reads it. `sg_raw_repair` derives a frame whose camera pixels already hold the repairs, after colour noise reduction and before the tone guides are measured. Fit, 100%, thumbnails and export read that frame, so none of them has its own repair step. The full-size plane shares its memory with the original and only copies the pages a repair touches. `sg_rgb_repair` does the same for finished pictures.

Glow follows Highlights and Shadows and comes before colour, curves, detail and crop. Zig and Metal pool the linear light of the whole photo into a small grid, estimate clipped highlights from it and spread it. The photo itself stays at its own resolution. At 100% a [native region](../Zig/region.zig) reads the grid measured on the original. While a slider moves, the photo at Fit works the light out and lends it to the region, then the original's own light replaces it at rest.

## Rendering versions

[Rendering.swift](../Sources/Grain/Rendering.swift) numbers each renderer. A build draws only `Rendering.current`, so there is no choice of renderer per photo.

[EngineFrame](../Sources/Grain/Engine.swift) passes the original RAW bytes to [`sg_raw_prepare`](../Zig/raw_develop.zig). Develop can reduce that frame before applying Colour or Monochrome. Export starts again from the verified original, so highlights and fine detail can differ. Unsupported files and decoding failures are reported. See [camera limits](../README.md#required-raw-cameras).

For JPEG, HEIC, PNG and TIFF, Core Image supplies colour conversion. [Zig](../Zig/rgb_develop.zig) applies the edits. Neither workflow needs Adobe software.

`Catalogue.loadUpdated` runs each time a catalogue opens. It first saves a verified backup beside an older catalogue. One transaction updates the records, keeping the earlier edit values and original profile name. If the save fails, the catalogue does not open. The backup can remain on disk. A build refuses to open a catalogue that holds a photo with a newer version. It checks before it writes anything, because saving a photo would drop edits it does not know.

`Rendering.updates` has one rule for each version from 2 on, which says whose pictures it changed. Its length sets `Rendering.current`, so nobody can raise the version without deciding. `updateListChecks` also needs a RAW and a JPEG for each version. **After update** lists a photo if any rule between its version and the current one applies. The rules come from exporting a JPEG and a RAW with up to 158 sets of edits in 0.1.0, 0.2.0, 0.3.1, 0.4.0, 0.5.0 and 0.6.0, then opening those catalogues in this version and exporting again. A control counts if some value of it moved more than 1 pixel in 1,000 by more than 4 of 255 levels. For Transform and Distortion, [`moved`](../Zig/geometry.zig) compares the part of the photo shown with what that version showed. Two known differences are not listed. JPEGs decode up to 2 levels differently since 0.4.0, which strong edits stretched to 8. The catalogue does not record transparency, so it cannot tell which unedited PNG, HEIC or TIFF 0.2.0 changed.

`PreviewKey` combines the original’s hash, rendering version, source type and the picture to show. A saved RAW picture includes the profile, exposure, Whites, white balance, noise reduction and any B&W Mix. A finished picture uses a hash of the edits. Edits at their defaults do not count. If you add a group of settings, add it to `PreviewKey.defaults`. For a noisy RAW the grid saves its own quicker picture under a `quick_` name, because the exact one takes up to ten times as long. Loupe uses that picture only until it can read the original.

[SavedPreviews](../Sources/Grain/SavedPreviews.swift) writes these files and removes the ones they replace. All projects share the folder, and one may be on a drive that is offline now. So a file goes only if the same picture was saved under a newer name, or if an edit replaced it, this session drew it and no virtual copy shows it. An edit removes nothing until the unedited picture is saved, because Undo on a lost drive falls back on it. Each session in which the RAW settings of a photo change can leave its last picture behind. Nothing goes while another flowstate runs, because an older one still reads the earlier names.

Grid saves its finished picture of an edited photo, 640 pixels at quality 0.94 or about 120 KB. That is the one after the last refinement, never a quick one, a stand-in for an offline original or a look from Try. The next start reads it if the original, the edits and the version match, and skips the refinement. Writing waits until a photo has kept its edits for 0.6 seconds, then runs one photo at a time behind everything else. Quitting before that only means drawing the photo again, and so does a full disk. The clean-up is the same, except that a finished picture replaces the one before it even if no unedited picture is saved, and never the RAW picture it was drawn from.

An offline photo can show an older preview, marked **Preview out of date**, until the original is back.

## Verify

Install [Zig 0.17.1](https://ziglang.org/download/) as described in the [build instructions](../README.md#build). With a system install, `zig build` and `Scripts/package.sh` produce the same app. The wrapper uses `ZIG`, the local Python environment or the system binary, in that order.

```sh
Scripts/zig.sh test
Scripts/package.sh app-checks
codesign --verify --strict .build/flowstate.app
scratch=$(mktemp -d) || exit 1
FLOWSTATE_HOME="$scratch" FLOWSTATE_BACKGROUND=1 \
  .build/AppChecks workspace .build/flowstate.app
FLOWSTATE_HOME="$scratch" FLOWSTATE_BACKGROUND=1 \
  .build/AppChecks controls
Scripts/zig.sh bench
```

Remove the temporary directory after the check. [`AppChecks`](../Sources/AppChecks/AppChecks.swift) links the same compiled library as the app, so the app itself contains no checks. It reaches the library’s internals with `@testable`. `Scripts/package.sh` alone builds only the app.

`workspace` starts the packaged app in the background with a home of its own. It checks the version, signature, file types and settings, then quits it. Checks from another build refuse the app. They also refuse to run without someone logged in on the screen, for example over SSH. The other checks open a temporary catalogue and check the macOS command bridge. They also draw the sliders off screen and sample their pixels. Check the actual Develop window after changing a control. Sampled pixels alone cannot verify that it is visible there.

`AppChecks controls` takes about a minute. It drags every slider the panels show, the curve, a wheel and the tools on the photo, then ends each drag with a release, Escape, Undo, another app, another photo, a lost drive, quitting, Copy, a dialogue or a release that never arrives. Keys go straight to the app’s key handler, so check by hand in the app that macOS 27 delivers them during a drag. It finds the sliders itself, so a new one needs no check of its own for these. A new drag on the photo belongs in its list of tools.

On an idle Mac, run `Scripts/check-response.sh` after `Scripts/package.sh app-checks`. It runs the workspace check and enforces the 50 ms response limit for Replace, Paste on 200 RAWs and Stop with a stalled drive. The ordinary workspace check verifies the same actions and their saved results under load without judging speed.

On Linux, run `zig test Zig/portable.zig -Osafe -lc -lz` to exercise the portable modules alone. The desktop app requires macOS. Before pushing, run `Scripts/check-linux.sh` on the Mac to compile and link everything CI builds on Linux. It ends with `Scripts/check-swift.sh`, which type-checks every Swift target with the older compiler of CI’s Macs and shows the errors of all of them. The first run fetches that compiler from swift.org into `.build` of the main checkout, 1.5 GB for all worktrees. Nothing is installed.

CI runs the jobs that a push can break. [`Scripts/ci_jobs.py`](../Scripts/ci_jobs.py) holds the table and compares the commit with earlier ones that passed. The run’s summary gives a reason for each job. A file without a rule runs everything, and `Scripts/test_ci_jobs.py` asks for the rule. A tag needs one run with every job in it, for the same app code. A release has one before its tag, since the new version in `Scripts/host.sh` runs everything.

CI compiles Swift file by file to save time. `Scripts/release.sh` builds the released app as one module, then runs the workspace and controls checks. It refuses a tag that CI has not passed.

CI has no camera files, so before tagging a release run `Scripts/real_files.py` on the Mac that holds them. It takes about five minutes. It opens, edits and exports one photo from each of the seven cameras, three at a time, and compares the results with [the numbers of the last release](../Scripts/real_files.json). It prints one line per camera. `WORSE` means that an export is further from what Develop shows. `CHANGED` means a different colour, brightness or white balance reading. If a change is intended, run it again with `--save` and the new version, and commit the numbers with the reason. The script’s first lines explain the list of photos, which stays out of git.

`FLOWSTATE_PART=0/3` limits `AppChecks controls` to the first of three parts. CI runs the parts side by side.

The test suite creates temporary fixtures, checks the catalogue, image processing, copy and export paths, and exits nonzero on failure. Pass local image paths after `Scripts/zig.sh test --` for additional decode and classification smoke tests. Keep camera files and personal catalogues out of git.

## Data and processing

- Originals remain ordinary files. The app stores paths, metadata, keywords, credits, ratings, collection membership and edit settings as JSON records in SQLite. Back up `~/Library/Application Support/flowstate/Catalogue.sqlite` with the app closed. The adjacent `Previews` folder is disposable when originals are available. It has no size limit. An edit removes the picture it replaces, but only if it was drawn since the catalogue opened.
- Set `FLOWSTATE_HOME` to use a separate catalogue directory. The app then keeps its settings there too, in `Settings.plist`. Paths are absolute. Moving a source can leave a cached image visible while export fails. Export checks the source hash before rendering.
- Zig owns the executable entry point, workspace decisions, layout, SQLite transactions, image kernels and render planning. SwiftUI and AppKit host the workspace. Metal accelerates Core Image when available. Browsing uses cached JPEG previews up to 2048 px. A small in-memory cache keeps recent frames available and the previous edit stays visible while the next one renders. Export renders the original again, so RAW highlights and colour can differ from the preview.
- RAW decoding depends on the installed macOS version. See the [camera limits](../README.md#required-raw-cameras) for model and compression limits. No video workflow is included.

## Matched workflow comparison

Apple M5 Pro, macOS 27.3, Swift 6.4.4 release, Zig 0.17.1 safe. An earlier version of the [driver](../Sources/WorkflowBench/WorkflowBench.swift) ran against Swift commit `94502a0` and the Zig cutover. It used one synthetic 3072 × 2048 JPEG, local disk, a fresh project per process and 20 edits varying exposure, curves and the colour mixer. Both builds opened each other's project, preserving ratings, flags, album and edits. Source bytes, sharpness, all 20 preview raster hashes and all 20 decoded export hashes matched across six runs.

Three processes per build ran in A/B, B/A, A/B order. Each stage used three warmups followed by 20 samples per process. Times below pool 60 samples per stage per build. Each p95 is the 57th sorted sample. Hashing and verification run outside the timed interval.

| Stage | Swift median (ms/image) | Cutover median (ms/image) | Swift p95 (ms/image) | Cutover p95 (ms/image) |
|---|---:|---:|---:|---:|
| Ingest including local classification | 67.01 | 67.15 | 73.58 | 73.12 |
| Cached 2048 px preview | 4.97 | 4.78 | 5.89 | 5.36 |
| Full-size JPEG delivery | 53.14 | 53.20 | 58.28 | 56.88 |

| Median of three process peaks | Swift (MiB/process) | Cutover (MiB/process) | Reduction |
|---|---:|---:|---:|
| Peak memory footprint | 1141.36 | 397.24 | 65.2% |
| Maximum resident set | 2222.38 | 1623.56 | 26.9% |

Memory fell after adding per-image autorelease pools around native import, preview and JPEG work. Before that change the Zig build also peaked around 1140 MiB of footprint. Ingest and delivery medians were essentially unchanged. Preview generation was 1.04× faster in this sample. These timings exclude window presentation. Real RAW shoots, cold storage and [input-to-display latency](https://github.com/paulbalaji/flowstate/issues/75) still need measurement.
