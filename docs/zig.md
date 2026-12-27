# Zig-first flowstate

Zig is the default for new application logic. Keep platform services behind a narrow interface where they provide a concrete benefit. Share a pbio package once a second project actually needs the same code and has tests for the same behaviour.

## Current boundary

- [build.zig](../build.zig) builds the engine and the [executable entry point](../Zig/main.zig) for Apple Silicon, targeting macOS 14 with M1 instructions and runtime safety checks. SwiftPM builds a static host and the developer tools. The app, tools and checks use the same Zig object.
- [Portable Zig](../Zig/portable.zig) handles workspace transitions, layout, selection, shortcuts, slider gestures, capture times, histogram bins, colour tables, curves and render planning. It builds without Apple frameworks. [SQLite](../Zig/catalogue.zig) owns the schema, queries, transactions and writer checks. It delivers pages of keyed photo records, merges updates in a batch and stores each photo’s `rendering` value in its own column. Swift Codable supplies typed snapshots for the Mac.
- The [project model](../Zig/model.zig) owns photo identities, searchable fields, metadata ranges, facet counts, ordering, recent edits and Undo batches. The Mac supplies Unicode normalisation, ImageIO metadata and UndoManager grouping. SwiftUI observes the published records and visible order after each save. Relinking changes the path key while keeping the same identity for each original and virtual copy until the project closes.
- [Edit batches](../Zig/edits.zig) apply settings groups for Paste and Sync, or individual changed controls for Auto Sync. [Jobs](../Zig/jobs.zig) queue source URLs for import and stable IDs for export, plan RAW and JPEG pairs and allocate names. Native tasks perform file operations and acknowledge results. A cancelled batch leaves committed work intact.
- [Develop sliders](../Sources/Flowstate/DevelopSlider.swift) use Zig geometry and a [Metal shader](../Zig/slider.metal). Objective-C returns the rendered pixels asynchronously. SwiftUI shows the same geometry while waiting and on machines without Metal. This path still copies a small texture for each changed control.
- SwiftUI and AppKit own the event loop, views, text, accessibility and native dialogs. Swift still hosts project selection, file monitoring, presets and parts of the processing pipeline. Apple frameworks provide image containers, colour management, Vision, Core Image and GPU execution. See the [remaining migration](https://github.com/paulbalaji/flowstate/issues/64). Keep imaging research and experiments separate in Neuro.

## Develop canvas

[PhotoCanvas](../Sources/Flowstate/PhotoCanvas.swift) keeps one request in flight per view and replaces pending requests with the newest edit. For opaque JPEG, HEIC, PNG and TIFF originals, Zig decodes a reduced ProPhoto RGB source once and directs the [Metal plan](../Zig/preview.zig) into a texture. The host converts it to an sRGB proof on the GPU. Core Animation handles the display profile. RAW treatments, transparency and offline previews still use their reference processing before presentation. Export always starts from the original.

The photo and Navigator sample the same unmarked texture. Clipping reads the nearest codes. The histogram reads back only 768 counts. Zoom and pan move the layer in a scroll view.

On an idle Mac, run `Scripts/zig.sh timing -- edit PHOTO1 PHOTO2 PHOTO3 PHOTO4` with four local photos. The tool creates a disposable project, drives the front window and restores focus. Set `FLOWSTATE_TIMING_RAW` to a private output prefix for the sample log. Use actual drawable presentation times for the canvas and transaction markers for SwiftUI. Missing display times stay missing.

## Rendering versions

[Rendering.swift](../Sources/Grain/Rendering.swift) numbers each renderer. A build draws only `Rendering.current`, so there is no choice of renderer per photo.

Zig develops every supported RAW, JPEG, HEIC, PNG and TIFF. Colour and Monochrome use built-in camera data. A RAW decode failure reports the reason. Core Image handles colour conversion, unedited thumbnail resizing and output, with no Develop adjustments.

`Catalogue.loadUpdated` runs each time a catalogue opens. It first saves a verified backup beside an older catalogue. One transaction updates the records, keeping the earlier edit values and original profile name. If the save fails, the catalogue does not open and nothing changes. A build refuses to open a catalogue that holds a photo with a newer version. It checks before it writes anything, because saving a photo would drop edits it does not know.

`PreviewKey` combines the original’s hash, rendering version (currently 3), source type and the picture to show. A saved RAW picture includes the profile, exposure, white balance and any B&W Mix. A finished picture uses a hash of the edits. Edits at their defaults do not count. If you add a group of settings, add it to `PreviewKey.defaults`. An offline photo can show an older preview, marked **Preview out of date**, until the original is back.

A build from before versions existed cannot make that check. It ignores the version and drops it from the JSON when it saves a photo. It does not touch the `rendering` column, so the version and earlier edits return when a newer build opens the catalogue. That build draws updated photos with its own renderer. A virtual copy made there starts at version 1 and moves when a newer build opens the catalogue. A read-only catalogue without the column does not open, and the message says why.

## Verify

Install [Zig 0.17.1](https://ziglang.org/download/) as described in the [build instructions](../README.md#build). With a system install, `zig build` and `Scripts/package.sh` produce the same app. The wrapper uses `ZIG`, the local Python environment or the system binary, in that order.

```sh
Scripts/zig.sh test
Scripts/package.sh
codesign --verify --strict .build/flowstate.app
.build/flowstate.app/Contents/MacOS/flowstate --check-workspace
Scripts/zig.sh bench
```

The packaged check opens a temporary catalogue and checks the macOS command bridge. It also samples the Metal output if a device is available. Check the actual Develop window after changing the compositor. A successful shader readback alone cannot verify that controls are visible.

On Linux, run `zig test Zig/portable.zig -Osafe` to exercise the portable modules alone. On macOS add `-lc -framework ImageIO -framework CoreGraphics -framework CoreFoundation` for JPEG XL tiles. The desktop app requires macOS.

The test suite creates temporary fixtures, checks the catalogue, image processing, copy and export paths, and exits nonzero on failure. Pass local image paths after `Scripts/zig.sh test --` for additional decode and classification smoke tests. Keep camera files and personal catalogues out of git.

## Data and processing

- Originals remain ordinary files. The app stores paths, metadata, tags, credits, ratings, collection membership and edit settings as JSON records in SQLite. Back up `~/Library/Application Support/flowstate/Catalogue.sqlite` with the app closed. The adjacent `Previews` folder is disposable when originals are available. It currently has no automatic size limit.
- Set `FLOWSTATE_HOME` to use a separate catalogue directory. The app then keeps its settings there too, in `Settings.plist`. Paths are absolute. Moving a source can leave a cached image visible while export fails. Export checks the source hash before rendering.
- Zig owns the executable entry point, workspace decisions, layout, SQLite transactions, image kernels and render planning. SwiftUI and AppKit host the workspace. Metal draws the photo and Develop sliders and accelerates Core Image when available. Browsing uses cached JPEG previews up to 2048 px. A small in-memory cache keeps recent frames available and the previous edit stays visible while the next one renders. Export renders the original again, so RAW highlights and colour can differ from the preview.
- Vision supplies local subject labels when available. The app never rejects a photo automatically.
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

### Reproduce on the same Mac

Use a new directory for each run. Keep the driver and Apple SDK identical. Compare projects in both directions before using timings. The following builds the historical engine from the local git history and runs one pair.

```sh
scratch=$(mktemp -d)
mkdir "$scratch/baseline"
git archive 94502a0 | tar -x -C "$scratch/baseline"
(cd "$scratch/baseline" && swift build -c release --product Checks)
old="$scratch/baseline/.build/release"
swiftc -O -swift-version 6 -package-name baseline -parse-as-library -I "$old" \
  "$old/Grain.o" Sources/WorkflowBench/WorkflowBench.swift -o "$scratch/previous"
Scripts/zig.sh workflow -- run "$scratch/warmup"
current="$(swift build -c release --show-bin-path)/WorkflowBench"
/usr/bin/time -l "$scratch/previous" run "$scratch/a" > "$scratch/a.json"
/usr/bin/time -l "$current" run "$scratch/b" > "$scratch/b.json"
"$scratch/previous" verify "$scratch/b"
"$current" verify "$scratch/a"
cmp "$scratch/a/evidence.json" "$scratch/b/evidence.json"
```

The historical Swift build used Swift Build's combined `Grain.o` on this machine. The timing JSON includes the individual samples. The generated projects contain local paths and should stay private.
