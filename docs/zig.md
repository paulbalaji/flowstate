# How flowstate works

## Current boundary

- [build.zig](../build.zig) builds the engine and the [executable entry point](../Zig/main.zig) for Apple Silicon, targeting macOS 14 with M1 instructions and runtime safety checks. SwiftPM builds a static host and the developer tools. The app, tools and checks use the same Zig object.
- [Portable Zig](../Zig/portable.zig) handles workspace transitions, layout, selection, shortcuts, slider gestures, capture times, histogram bins, colour tables, curves, crop geometry and thumbnail bounds. The portable tests also run on Linux. [SQLite](../Zig/catalogue.zig) owns the schema, queries, transactions and writer checks. It delivers pages of keyed photo records, merges updates in a batch and stores each photo’s `rendering` value in its own column. Swift Codable supplies typed snapshots for the Mac.
- The [project model](../Zig/model.zig) owns photo identities, searchable fields, metadata ranges, facet counts, ordering, recent edits and Undo batches. The Mac supplies Unicode normalisation, ImageIO metadata and UndoManager grouping. SwiftUI observes the published records and visible order after each save. Relinking changes the path key while keeping the same identity for each original and virtual copy until the project closes.
- [Edit batches](../Zig/edits.zig) apply settings groups for Paste and Sync, or individual changed controls for Auto Sync. [Jobs](../Zig/jobs.zig) queue source URLs for import and stable IDs for export, plan RAW and JPEG pairs and allocate names. Native tasks perform file operations and acknowledge results. A cancelled batch leaves committed work intact.
- [Develop sliders](../Sources/Flowstate/DevelopSlider.swift) use [Zig](../Zig/slider.zig) for positions, steps and drag sensitivity. SwiftUI draws the track, handle and default marker in [SliderRail](../Sources/Flowstate/SliderRail.swift). The [Metal shader](../Zig/preview.metal) is for photo previews.
- SwiftUI and AppKit handle windows, events, text, accessibility and dialogues. The Mac also supplies file monitoring, ImageIO, colour conversion and local subject labels through Vision.

## Rendering versions

[Rendering.swift](../Sources/Grain/Rendering.swift) numbers each renderer. A build draws only `Rendering.current`, so there is no choice of renderer per photo.

[EngineFrame](../Sources/Grain/Engine.swift) passes the original RAW bytes to [`sg_raw_prepare`](../Zig/raw_develop.zig). Develop can reduce that frame before applying Colour or Monochrome. Export starts again from the verified original, so highlights and fine detail can differ. Unsupported files and decoding failures are reported. See [camera limits](../README.md#required-raw-cameras).

For JPEG, HEIC, PNG and TIFF, Core Image supplies colour conversion and resizing. [Zig](../Zig/rgb_develop.zig) applies the edits. Neither workflow needs Adobe software.

`Catalogue.loadUpdated` runs each time a catalogue opens. It first saves a verified backup beside an older catalogue. One transaction updates the records, keeping the earlier edit values and original profile name. If the save fails, the catalogue does not open. The backup can remain on disk. A build refuses to open a catalogue that holds a photo with a newer version. It checks before it writes anything, because saving a photo would drop edits it does not know.

`PreviewKey` combines the original’s hash, rendering version (currently 3), source type and the picture to show. A saved RAW picture includes the profile, exposure, white balance and any B&W Mix. A finished picture uses a hash of the edits. Edits at their defaults do not count. If you add a group of settings, add it to `PreviewKey.defaults`. An offline photo can show an older preview, marked **Preview out of date**, until the original is back.

## Verify

Install [Zig 0.17.1](https://ziglang.org/download/) as described in the [build instructions](../README.md#build). With a system install, `zig build` and `Scripts/package.sh` produce the same app. The wrapper uses `ZIG`, the local Python environment or the system binary, in that order.

```sh
Scripts/zig.sh test
Scripts/package.sh
codesign --verify --strict .build/flowstate.app
scratch=$(mktemp -d) || exit 1
FLOWSTATE_HOME="$scratch" FLOWSTATE_BACKGROUND=1 \
  .build/flowstate.app/Contents/MacOS/flowstate --check-workspace
Scripts/zig.sh bench
```

Remove the temporary directory after the check. The packaged check opens a temporary catalogue and checks the macOS command bridge. It also draws the sliders off screen and samples their pixels. Check the actual Develop window after changing a control. Sampled pixels alone cannot verify that it is visible there.

On Linux, run `zig test Zig/portable.zig -Osafe` to exercise the portable modules alone. On macOS add `-lc -framework ImageIO -framework CoreGraphics -framework CoreFoundation` for JPEG XL tiles. The desktop app requires macOS.

The test suite creates temporary fixtures, checks the catalogue, image processing, copy and export paths, and exits nonzero on failure. Pass local image paths after `Scripts/zig.sh test --` for additional decode and classification smoke tests. Keep camera files and personal catalogues out of git.

## Data and processing

- Originals remain ordinary files. The app stores paths, metadata, tags, credits, ratings, collection membership and edit settings as JSON records in SQLite. Back up `~/Library/Application Support/flowstate/Catalogue.sqlite` with the app closed. The adjacent `Previews` folder is disposable when originals are available. It currently has no automatic size limit.
- Set `FLOWSTATE_HOME` to use a separate catalogue directory. The app then keeps its settings there too, in `Settings.plist`. Paths are absolute. Moving a source can leave a cached image visible while export fails. Export checks the source hash before rendering.
- Browsing uses cached JPEG previews up to 2048 px. Keep them if you need to browse offline.
- Vision supplies local subject labels when available. Sharpness is estimated from edge contrast on a reduced image. Compare similar compositions. Texture and noise can score highly. The app never rejects a photo automatically.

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
