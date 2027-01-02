# How flowstate works

[raw-profiles.md](raw-profiles.md) describes the RAW decoders, [camera-profiles.md](camera-profiles.md) the colour. The [open work on the boundary between Zig and Swift](https://github.com/paulbalaji/flowstate/issues/64) is on GitHub.

## Who does what

- **Zig** owns the decisions, the data and every pixel: the [project in SQLite](../Zig/project.zig), the [photo model with sorting, filters and Undo](../Zig/model.zig), [Paste, Sync and Auto Sync](../Zig/edits.zig), [import and export plans](../Zig/jobs.zig), layout, shortcuts, slider gestures, the RAW decoders and all rendering.
- **SwiftUI and AppKit** own the event loop, views, text, accessibility and dialogues. Swift tasks do the file operations that Zig planned and report back. A cancelled batch keeps what it finished.
- **Apple frameworks** read and write image containers, manage colour for screens and files, and run the GPU.

[build.zig](../build.zig) links the same safety-checked engine into the app, tools and checks. SwiftPM supplies a static library. All Macs use the [M1 target](apple-silicon.md#compiler-target) on macOS 14 or later. Linux tests the modules in [portable.zig](../Zig/portable.zig).

## Data

- Originals stay ordinary files at absolute paths. The project holds paths, metadata and edits as JSON records. Projects share the `Previews` folder in `~/Library/Application Support/flowstate`. Previews can be rebuilt while the originals are there.
- Background edits save in order. A pause stops new edits but leaves room to finish the gesture in progress. Its Auto Sync changes enter the queue together behind any failed batch, with one Undo step. Closing the update notice also goes through this queue so only the writer uses the project connection.
- Each batch writes a unique token in the same transaction. If the drive disappears during commit, **Try Again** checks the returning file and token before repeating any edits. If the whole folder returns, a later change from another writer blocks the save.
- **Known risk of losing edits.** Moving only the project file during a save can leave its rollback journal behind. If you edit the file elsewhere and put it back beside that journal, either **Try Again** or opening the project can roll back the newer edits. Keep the file and its journal together.
- If the drive stalls and you force quit in the first half second, you can lose unsaved edits before **Saving…** appears.
- `FLOWSTATE_HOME` isolates the project list, previews, settings, Trash and suggested project folder for checks.
- Before 1.0, `EarlierProject` gives SQLite a private copy of the earlier database and its journal. SQLite copies every page and checks integrity. Missing paint stays a warning on the affected photo.
- The wall hides the earlier entry but saves it until a checked project takes its place. Only then, with a separate backup, can the old file go. A link leaves its target intact. Read-only originals stay in place.
- Publishing a name does not put it on disk. Flush the project, backup and list before removing the earlier file, and their folders where supported. On a write error, keep the earlier file and retry on the next start.
- Resume a move only if the staged identity and contents match and no recovery files exist. For 0.9.0, require one match at the private copy’s exact write time and no subsequent file or list change. Listing clears the identity. Reopening after interrupted publication should leave one project and one backup.
- Consolidating a journal releases the file lock. If the earlier file changed in place, leave it for the next start to check again. A restore can arrive in that gap.
- Export checks the hash of the original before it renders. A photo whose drive is gone can still show its saved preview.
- A photo keeps its identity while the project is open, also when its path changes.

Queue edits using the last check before [OriginalPresence](../Sources/Flowstate/OriginalPresence.swift) asks drives off the main thread. A missing original triggers an availability check. Show **Saving…** until pending edits finish. Project reads preserve confirmation. Late replies must preserve later edits, Undo and export counts. Try verifies the displayed file before applying.

## Rendering

[export_size.zig](../Zig/export_size.zig) estimates an export’s size. Export starts from the original. [EngineFrame](../Sources/Grain/Engine.swift) hands the RAW bytes to `sg_raw_prepare` in [raw_develop.zig](../Zig/raw_develop.zig). JPEG, HEIC, PNG and TIFF go through [rgb_develop.zig](../Zig/rgb_develop.zig) after Core Image has converted their colour. An unsupported or damaged file gives an error. There is no second decoder.

[Heal](../Zig/spots.zig) repairs the photo after colour noise reduction and before the tone guides are measured. Follow edges reads the untouched original first. Fit, 100%, thumbnails and export therefore need no repair step of their own. [Glow](../Zig/glow.zig) comes after Highlights and Shadows and before colour, curves, detail and crop.

Move a RAW repair on the original plane, keeping independent targets. Replay overlaps from both positions, tracing sources back to earlier targets and targets forward to later readers. Show Spots measures contrast once per edited preview. Threshold remaps it to grey.

### The Develop canvas

[PhotoCanvas](../Sources/Flowstate/PhotoCanvas.swift) has one request in flight and replaces waiting ones with the newest edit.

For JPEG, HEIC, PNG and TIFF, Core Image converts overlapping bands to 16-bit ProPhoto RGB. [Metal](../Zig/preview.metal) uses the linear grid of `sg_rgb_reduce` for 2048 px Fit. Zig handles opaque 16-bit inputs to avoid repeated rows, dimensions above 16384 px and Macs without Metal.

- **During a drag at Fit** it draws a copy of the whole photo with a long edge of 2048 px on the [GPU](../Zig/preview.zig).
- **At rest** export reduces the original crop to 2048 px. Cropping the Fit preview loses detail. Live previews stop at 4096 px.
- **A noisy RAW, one with Noise or one with Sharpening** also uses the full frame at rest. Averaging before the curve shifts dark colours and hides edges from Sharpening. Grid keeps the faster reduction for Sharpening. `sg_raw_needs_fit` holds the ISO per camera from which either profile differed by more than one 8-bit code on average.
- **At 100% and 200%** a [region](../Zig/region.zig) covers the visible part. The live RAW preview keeps the sensor grid for colour noise and the photo coordinates for grain. Both read enough extra pixels for their neighbours. At 200% the noise slider uses the local guides without preparing the whole scene. Linear and radial gradients keep their original coordinates through the filter margin. Brush and Subject need full coverage. Masks with Highlights, Shadows, Clarity, Dehaze or Glow need more than the section, and so does Noise in a mask on photos that keep the filter after the profile. In those cases, or with missing guides, the canvas enlarges Fit until release.

A covered window can finish a frame before Metal can show it. Fit and Navigator keep their picture until the new one is on screen. If Metal gives no answer for a second, the canvas shows the latest frame again.

### Rendering versions

[Rendering.swift](../Sources/Grain/Rendering.swift) numbers each renderer. A build draws only the current one. Nobody can choose a renderer per photo.

`Project.loadUpdated` refuses newer records before writing. For older projects it verifies a backup, then updates records and the `catalogue_metadata` notice atomically. Failure stops opening. Reuse interrupted backups only when schema, keys, import order and records match. Until dismissal the notice restores review lists and can restore the previous viewing position.

`Rendering.updates` has one rule per version for whose picture it changed. **After update** lists a photo if any rule since its version applies. To raise the version, add a rule and an example of a RAW and a JPEG to `updateListChecks` in [RenderingChecks.swift](../Sources/Checks/RenderingChecks.swift). To find the rule:

1. Export a JPEG and a RAW with each control at several values in the older release.
2. Open that project in the new build and export again.
3. A control counts if a value moved more than 1 pixel in 1,000 by more than 4 of 255 levels. For Transform and Distortion, `moved` in [geometry.zig](../Zig/geometry.zig) compares which part of the photo is shown.

Two differences aren't listed: JPEGs decode up to 2 levels differently since 0.4.0, and the project doesn't record transparency.

Version 8 unifies ProRAW Colour. Review v7 edits and snapshots before dropping their marker. Earlier projects list both Bayer and ProRAW because they couldn’t distinguish them. Preserve adjustments.

Version 8 lists finished pictures with negative Exposure, combining masks with identical selections even offline. Matching adjustments that cancel out are skipped.

It also lists RAWs with Colour Noise on at a recorded ISO of at least 6,400. Redraw all previews and reductions at the new version even for lower or unknown ISO.

Version 9 changes Nikon, Canon and Fujifilm decoding and Bayer colour. Offline, **After update** conservatively lists every RAW except RAF, regardless of Colour Noise. The schema stays unchanged.

Version 10 rebuilds clipped highlights. The list stays the same because clipping can be unknown offline.

Version 11 changes Saturation on warm colours. Check the photo and its snapshots, including active masks. Skip Monochrome and matching masks whose adjustments cancel out. Zig and Metal combine the slider and mask values before adjusting colour once, after the grey mix and before grading.

It also moves Noise onto the mosaic. It lists every RAW except RAF where the photo or a mask adds Noise, because a project can’t tell offline which RAWs hold a mosaic. A mask that could only take Noise away changes nothing. Above ISO 400 or when the ISO is missing, it lists these RAWs even at Noise 0 because [measured greens](raw-noise.md#noise) can change. List every DNG and ARW regardless of ISO. Offline the project cannot tell which DNGs mark dead pixels or which Sony lens tables apply. This includes linear DNGs that draw as before.

Version 12 changes positive Shadows on RAWs and finished pictures. Check the current edits of each photo and virtual copy. Without opening the original, add positive active mask values scaled by Amount to the global slider. A sum above zero can over-list disjoint masks, but a negative mask cannot rule out a lift elsewhere. Films add none.

Version 13 changes ORF colour. List every ORF, because a project can’t tell offline which carry a matrix.

### Saved previews

`PreviewKey` combines the original’s hash, rendering version, source kind and non-default edits. **Add new settings to `PreviewKey.defaults`**. Grid marks provisional noisy RAW previews with `quick_`.

All projects share the folder, and one of them may be on a drive that is offline. [SavedPreviews](../Sources/Grain/SavedPreviews.swift) therefore deletes a file only if the same picture exists under a newer name, or if this session drew it, an edit replaced it and no virtual copy shows it. It skips this cleanup while another flowstate runs.

Add, Grid and the canvas share a pending read by its temporary ID. The first caller admitted starts the read, so a queued Add never blocks Fit. Each caller checks the file stamp again before using the result. Only successful reads are kept. Separate readers let other tiles start within the shared memory and worker limits.

Add checks a JPEG’s main image at one eighth size before asking ImageIO for the 640 px thumbnail. An embedded thumbnail can survive a damaged main image. Checking first lets ImageIO reuse the decoded scan.

Grid saves a finished 640 px JPEG at quality 0.94 when edits settle. Quick pictures and offline stand-ins never replace it.
Incomplete masks have no saved key, so missing brush strokes in one project cannot affect a healthy copy. A saved JPEG needs an end marker.
Grid can decode a connected RAW or reopen its 2,048 px frame. Rounding to 13 bits before compression can change the thumbnail JPEG. Extra previews share 5 GB or 10% of free space in Application Support, whichever is smaller. Evict oldest first.
When a RAW frame displaces other RAW frames, leave up to 2% free so a batch needn't scan the directory for every frame.
Keep the reserve at 0.1% for small Grid tiles. Original thumbnails and Loupe pictures are outside this limit.

## Masks

A mask record is one JSON value for saving, Copy, Sync and Undo. This one darkens a sky by half a stop and cuts out an ellipse:

```json
{"version":1,"orientation":1,"masks":[
  {"id":"sky","name":"Sky","edits":{"exposure":-0.5},"components":[
    {"id":"top","shape":{"linear":{"start":[0.5,0.2],"end":[0.5,0.6]}}},
    {"id":"cut","combine":"subtract","shape":{"radial":{"centre":[0.4,0.4],"radii":[0.1,0.2],"angle":15,"feather":0.5}}}
  ]}
]}
```

- IDs are unique among siblings and survive moves and edits. A duplicate gets a new one. The first component always starts the selection. A group holds components and no further groups.
- Add is a union, subtract multiplies by the complement, intersect multiplies. Inverting a linear gradient swaps its ends, as in Lightroom, so the slow part of the falloff changes sides. Everything else inverts to the complement.
- Masks add their weighted amounts before each stage. `Edits.strength` in [masks.zig](../Zig/masks.zig) converts local Sharpness, Clarity and Dehaze to the global scale first. The factors come from Lightroom sweeps.
- On RAW photos the Exposure of all masks joins Basic Exposure before white recovery and the camera curve. Recovery still weighs the original sensor values. On finished pictures Basic and masks use the same highlight protection, first for Basic and then for the combined mask amounts.
- Raising Whites in a mask brightens all tones alike and rolls off at white. Classic gave 1.18 times the light at +25 and 1.37 at +50. Larger amounts are extrapolated.
- A record from a newer version is locked: keep its bytes and don't edit. If an edit fails, the caller keeps the previous record.
- An imported mask with one unsupported field is left out whole, with its name and reason, because half a mask is a different edit. Negative Sharpness and local Hue are unsupported.

Positions are fractions of the original's unrotated axes, and the record carries the EXIF orientation. Radii refer to the long edge. Coverage is sampled before the frame is resampled, so filters see the whole picture. [develop.h](../Zig/include/develop.h) and [mask_edit.h](../Zig/include/mask_edit.h) describe the calls. Each render size and each concurrent render needs its own handle.

### Mask limits

[Limit to](../Zig/mask_range.zig) samples upright sRGB before Heal and adjustments. Copied masks match the sample against the destination original. Overlay, preview and export multiply the final selection after inversion by that coverage. Metal reads the guide directly, fits with 16-bit weights and stores one byte per pixel. Release filtered RGB, weights and fit buffers after dragging. Develop and export share immutable coverage for matching masks and original within the photo budget. Older frames retain theirs until finished.

Fit, Navigator and the histogram share a canvas keyed by drag state. When a photo that isn’t RAW opens, the first of them to ask decodes it for all. A waiting view can verify the original and save the preview if the first view cancels. Releasing the pointer requests a fresh frame even when the last edit is unchanged. For a resized RAW with only Exposure masked and no surrounding detail needed, the native profile reads the crop in original coordinates. Later stages need no second copy of the mask.

Only mask records with a limit use version 2. The project schema and rendering version stay the same. In 0.10.0 those records are preserved as newer masks. The photo cannot be rendered with those edits and Reset can remove them. Choose Off on every limited mask in 0.11.0 to save version 1 again.

### Brush

[BrushTool](../Sources/Flowstate/BrushTool.swift) collects points while drawing. Release saves strokes and photo atomically with one Undo step. JSON references `brush_nodes` by SHA-256 of parent and stroke bytes. Keep orphan nodes for Undo. Limits are 1 MiB per stroke and 64 MiB per photo.

Use upright coordinates and radius relative to the long edge. Follow edges always needs the unedited guide in Develop and export, including for saved strokes. Until it loads, thumbnails and overlays can show plain strokes. Other brushes need no guide.

At Fit, keep one RAW and brush coverage through a drag. Verify the file each draw. Colour Noise, repair or mask changes invalidate the input. Neutral masks need coverage only for overlays. Paint directly from the canvas unless combined weights need rebuilding.

A warm preview of an opaque finished picture without repairs redraws only the painted area. Global noise, tone pyramids, Glow and grain need a full redraw, as do RAW, transparency and repairs. `Scripts/brush-timing.sh` measures input to finished frame on a generated 60 MP JPEG, after `Scripts/zig.sh test` has built the checks.

### Subject

Vision sees an upright, unedited picture of up to 2048 px. On 19 public photos the median overlap with a selection at full size was 99.8%, and it took about a fifth of the time. Fine hair, spokes and glass stay difficult. People can't be selected separately.

[subject.zig](../Zig/subject.zig) stores the mask as a node like a stroke. If its data is missing, the whole mask is off, also when inverted. Paste and Sync skip masks with a Subject and say so. Finding the subject again on each photo of a batch isn't built.

## Checks

Install [Zig 0.17.1](https://ziglang.org/download/) as in the [build instructions](../README.md#build). `Scripts/zig.sh` uses `ZIG`, then `.build/toolchain`, then the system's copy.

| Command | What it does |
|---|---|
| `Scripts/zig.sh test` | Zig tests and the native [Checks](../Sources/Checks/Checks.swift) on generated files. Add photo paths after `--` to try them as well |
| `Scripts/package.sh app-checks` | Builds the app and `.build/AppChecks`. `Scripts/package.sh` alone builds just the app |
| `.build/AppChecks workspace .build/flowstate.app` | Starts the packaged app in the background and checks it with a temporary project |
| `.build/AppChecks controls` | Drags every slider and tool and ends each drag in every way |
| `Scripts/check-linux.sh` | Builds what CI builds on Linux, then compiles the non-timing Swift targets with CI's older compiler. Some actor isolation errors appear only after type checking. |
| `.build/metrics-env/bin/python Scripts/run_tests.py` | Python tests in the [comparison environment](lightroom-rendering.md#compare-with-lightroom-locally) |
| `Scripts/check-response.sh` | On an idle Mac: 50 ms limit for Replace, Paste on 200 RAWs and Stop |
| `Scripts/zig.sh timing -- raw RAW1 RAW2` | On an idle Mac: input to displayed frame in the front window. `browse`, `edit` and `panels` take at least four photos |
| `Scripts/zig.sh bench` | Kernel speed |
| `FLOWSTATE_STALE=5000 Scripts/zig.sh test` | Before a release: many more random edits in the check for stale pixels below. `Scripts/zig.sh test-core -Dtest-filter="random edits"` runs the engine’s part alone |
| `.build/AppChecks sequences 1000 1` | Before a release: 1000 generated runs of edits, crops, masks, stacks, Undo and refused writes, starting with seed 1. CI runs seeds 1 to 13, 40 and 60071 |
| `.build/AppChecks orders 300 1` | Before a release: the same for Add, Copy, Export, previews and changes of project in every order. CI does 10. `REPLAY=file` repeats the steps that either prints |
| `python3 Scripts/test_import_places.py` | Before a new camera format: that no two photos in `.build/samples` agree in the four places that Import compares |
| `Scripts/real_files.py` | Before a release: one real photo per camera against [the last release](../Scripts/real_files.json) |

Run AppChecks with `FLOWSTATE_BACKGROUND=1` and `FLOWSTATE_HOME` set to a temporary folder, and delete the folder afterwards. It needs somebody logged in on the screen.

Each test process uses its own preferences identifier. A path can make macOS treat the settings as managed and ignore later writes.
A run with `FLOWSTATE_HOME` removes its own settings on normal exit. AppChecks verifies that the appearance is writable before showing a window and sweeps up after crashes.
The window restoration check shares one identifier across its three starts so it can check the saved appearance too.

- `controls` finds the sliders itself, so a new one is covered. Add a new drag on the photo to its list of tools. Keys go straight to the app's key handler. Check by hand that macOS delivers them during a drag.
- Pixels sampled off screen don't prove that a control is visible. Look at the window after changing one.
- `real_files.py` prints `WORSE` if an export is further from Develop and `CHANGED` for a different colour, brightness or white balance. If you meant it, run it again with `--save` and the version, and commit the numbers with the reason.
- On the iPhone control at (0.8, 0.8), the eyedropper rounds to tint 10 on a fresh frame and 11 after the saved 13-bit reduction. The Leica Q3 at (0.5, 0.2) has two recorded readings, tint 40 and 41. For either camera, `--save` keeps both readings when one matches in full within the usual tolerances. Otherwise it stops without changing the file.

#### Stale pixels

[stale.zig](../Zig/stale.zig) and [StaleChecks.swift](../Sources/Checks/StaleChecks.swift) compare reused pixels with fresh renders after each edit. Fixed steps exercise rare changes before random edits.

| Compared after every step | With | Allowed difference |
|---|---|---|
| Fit, and the patch after a brush stroke | A new preview | None |
| A 100% section | The same section after it forgets every result | None |
| | A new section | None at the same place in the photo, else 1 of 65,535 |
| Pans and the maps for a drag | The whole photo, developed in one piece | None |
| The same maps drawn on the graphics chip, and export strips | The same photo, developed on the processor | 128 of 65,535, half a step of 8 bits, or 8 with grain. The most seen was 93, and 1 with grain |
| The app at Fit and 100%, with three photos in turn | An app that has just started | None, or two steps of 255 during a drag at 100% |

Running sums restart every eight pixels from the corner of a section or strip. In another section the same pixel adds up in another order, so the last digit can differ.

- Every comparison is counted. A fixed step fails if it doesn't make the comparison it names. Random edits fail if they never make one of them, except in the app's quick form, which is too short for that.
- The quick form uses the same seeds every time. The long one prints how often each comparison ran and how far apart it came.
- Failures name the step and seed where applicable. Random failures get ten seconds of reduction.
- In CI a Mac without Metal fails the check. Elsewhere it is skipped, and the app's part prints NOT RUN.
- A new field in `develop.Settings` or `masks.Edits` takes part by itself. Give it limits in `range` if −100 to 100 doesn't suit it. A field of a new type doesn't compile until `vary` knows how an edit changes it.
- A new field in `raw.Settings`, or in what a preview or the maps keep, doesn't compile until `stale.zig` lists it. First say there what finds a stale picture when it changes.
- One seed in three draws a photo with [rebuilt highlights](../Zig/sample.zig), whose samples hold more light than the sensor's white.
- To let the canvas keep something new, make the check fail once by taking out the guard that drops it. If it passes, add a fixed step that shows the difference. The top of `stale.zig` lists the guards that can go without a pixel changing.

### CI

[ci_jobs.py](../Scripts/ci_jobs.py) decides which jobs a push needs by comparing it with earlier commits that passed. A file without a rule runs everything. A tag needs one run with every job in it, for the same app code.

`FLOWSTATE_PART` divides independent `AppChecks` and `Checks` pieces. Balance the first Checks half with packaging. Adjust `checkSecondPart`, `checkThirdPart` or [HeldControlChecks.swift](../Sources/AppChecks/HeldControlChecks.swift) estimates as needed.

CI enforces 30 seconds per workspace check except where [WorkspaceChecks.swift](../Sources/AppChecks/WorkspaceChecks.swift) explains why. Local runs report slow checks.

To save time, CI compiles Swift once for each job, in groups of files and beside the engine, and then only links. [host.sh](../Scripts/host.sh) lists what each job needs. `Scripts/release.sh` builds the app as one module, runs the workspace and controls checks on it and refuses a tag that CI hasn't passed.

Each tag rebuilds and tests the app. The release uses that run’s Metal library and stops if the commit, shader source or library differs. Local builds without the Metal compiler use source.

For the local release gate, verify both SHA-256 sums in the CI `shaders` artifact, then run `Scripts/zig.sh test -Dmetallib=/absolute/path/to/preview.metallib`. Keep both CI engine jobs for their GPU and OS combinations.
