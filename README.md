# flowstate

A photo workspace for the Mac, for people who know Lightroom. Import a shoot, cull it, make reversible edits and deliver JPEGs or the original RAWs. The layout, most shortcuts and slider names follow Lightroom Classic. Your catalogue, edits and originals stay on your Mac.

**This is an early preview.** The catalogue format can still change. Keep a separate backup of your originals.

**[Download the latest version](https://github.com/paulbalaji/flowstate/releases/latest)** or [build it yourself](#build). [What changed](CHANGELOG.md)

[![Develop workspace with the histogram, tone controls and filmstrip around a Glacier National Park landscape](website/screenshots/develop.jpg)](website/screenshots/develop.jpg)

<details>
<summary>Library view with ratings, collections and camera metadata</summary>

[![Library workspace with an expanded folder tree and a grid of twelve photographs](website/screenshots/library.jpg)](website/screenshots/library.jpg)

</details>

Photos from Glacier National Park, National Park Service. [Credits](docs/screenshots.md)

## Before you rely on it

- **Colour in Develop does not match Lightroom unless you choose an [Adobe profile](#use-an-adobe-profile-in-develop).** RAW files with other profiles use Apple’s RAW decoder, in Develop and in JPEGs.
- **Adobe profiles need Lightroom Classic installed** and accept only the files listed below. So does [Export Unedited TIFF](#export-an-unedited-tiff), which ignores all edits.
- **Presets are approximate.** Develop has no masks or healing, and presets do not select Adobe profiles.

## Required RAW cameras

Support focuses on these seven cameras. Other files macOS can decode may open, but we do not test or tune for them. RAW decoding also depends on your macOS version.

On macOS 27.3, at least one original from each camera exported a full-size JPEG. Two kinds of file did not open: Nikon ZR High Efficiency★ and Canon 5D Mark IV multiple exposures. Plain High Efficiency from the ZR is untested.

These are the limits for Adobe profiles in **Develop** and for **Export Unedited TIFF**.

| Camera | ISO | File | Orientation |
|---|---|---|---|
| Leica Q3 | 100 to 50000 | 60 MP DNG, including centred digital zoom crops. Excludes the Q3 43 | Landscape or portrait |
| Canon EOS R6 Mark III | 100 to 6400 | Full-size RAW CR3, or a lossless DNG made from it in Lightroom Classic. No C-RAW | Landscape or portrait rotated 90° anticlockwise |
| Canon EOS 5D Mark IV | 100 to 6400 | Full-size CR2, including Dual Pixel. No mRAW, sRAW or multiple exposures | Landscape or portrait rotated 90° anticlockwise |
| Nikon ZR | 100 to 400 | Lossless 14-bit NEF with Nikon’s lens data. No High Efficiency | Landscape |
| Sony α7 IV | 100 to 6400 | Full-size lossless ARW | Landscape |
| Sony α7 IV | 100 to 250 | Full-size compressed ARW | Landscape |
| Ricoh GR III | Any that the file records, up to 65534. Tested at 100 to 500 | Original DNG. Not the GR IIIx | Landscape or portrait |
| iPhone 18 Pro | Any | 48 MP ProRAW DNG from any rear camera | Upright portrait only (EXIF orientation 6) |

Two cameras also depend on the lens:

- **R6 Mark III**: RF20mm F1.4 L VCM, RF45mm F1.2 STM, RF50mm F1.4 L VCM, RF85mm F1.4 L VCM, RF85mm F2 MACRO IS STM or RF24–70mm F2.8 L IS USM at 70mm.
- **α7 IV**: The file must contain the camera’s chromatic aberration data. Sharpening, noise reduction and lens corrections need the FE 24-105mm F4 G OSS at ISO 100 or the FE 50mm F2.5 G at ISO 250, plus distortion data in the file and that lens’s profile in Lightroom Classic.

**Above ISO 1600, results match Lightroom Classic less closely.** We have [few examples](docs/raw-profiles.md#profile-tiffs-across-the-supported-iso-ranges) of standard 5D Mark IV RAW at ISO 200 to 5000, Nikon ZR with a NIKKOR lens above ISO 100 and lossless α7 IV at ISO 101 to 399. See the [results by camera](docs/reference-rendering.md#results-by-camera).

## Use an Adobe profile in Develop

In **Basic**, set **Profile** to **Adobe Color** or **Adobe Monochrome** to edit with the profiles from Lightroom Classic on this Mac. New and existing photos keep their profile until you change it.

- The first view of a photo takes a few seconds. Until then you see a temporary picture with the profile name below it, and Temp and Tint wait unless you have already set them.
- Temp and Tint work as in Lightroom. A photo stores As Shot or its own Kelvin and Tint, and the WB menu uses Lightroom’s numbers. Other profiles keep separate values, where 6500 and 0 mean As Shot.
- JPEG export uses the same profile with your edits, at full size.
- Lightroom adds some sharpening and colour noise reduction to every RAW. This app starts without them. For a similar start, set **Sharpening → Amount** to 40 and **Manual Noise Reduction → Colour** to 25.
- You can’t turn lens corrections on or off with an Adobe profile yet. The other controls work, but we have not compared all of them with Lightroom across their whole range.
- Copy, Sync and Paste carry the profile. flowstate checks each original first. A photo that cannot use the profile, or whose original is offline, keeps its own profile and white balance, and the status bar counts it.
- If a file does not work with the profile, or Lightroom’s profiles are missing, you see the reason in place of the photo and get no JPEG. Choose another profile to see the photo.
- When the original is offline, Develop shows the last saved preview and labels it.

## Export an unedited TIFF

Use this to start from Lightroom’s colour in another editor. Select one supported original and choose **File → Export Unedited TIFF**:

- **Adobe Color…** or **Adobe Monochrome…** applies the profile without Lightroom’s default sharpening or noise reduction. Monochrome approximates the profile’s Clarity. On the 5D Mark IV this applies only to landscape files at ISO 100, and on the GR III only at ISO 320 to 500. R6 Mark III and α7 IV files get no distortion or shading correction here.
- **Adobe Color with Sharpening and Noise Reduction…** gets closer to an untouched Lightroom import. Use a Q3 at ISO 100 to 500, a GR III with a recorded ISO, a landscape 5D Mark IV at ISO 100, a ZR at ISO 100 with lens corrections or one of the two α7 IV lens and ISO combinations above.

**File → Export Unedited ProRAW TIFF…** uses the profile inside a supported iPhone file and does not need Lightroom.

Every TIFF is full size, 16-bit ProPhoto RGB with As Shot white balance. Your edits and crops are ignored. Photos export one at a time, and an existing file is never replaced.

## Install

You need an Apple Silicon Mac with macOS 14 or later.

1. Download `flowstate-<version>.zip` from the [latest release](https://github.com/paulbalaji/flowstate/releases/latest), open it and move flowstate to Applications.
2. Open flowstate. macOS blocks it the first time, because the app isn't notarised by Apple yet.
3. Go to **System Settings → Privacy & Security**, scroll down to **Security** and click **Open Anyway**. You only do this once per download. [Apple's guide](https://support.apple.com/en-gb/102445)

Apple can't vouch for an app that isn't notarised, so only use downloads from this repository. Each one has a SHA-256 checksum next to it.

### Build

To build it yourself you also need Swift 6.2 or newer, the macOS SDK, Git and Python 3. These commands install [Zig 0.17.1](https://ziglang.org/download/) inside the project folder. Skip the two Python lines if you already have that version.

```sh
git clone https://github.com/paulbalaji/flowstate.git
cd flowstate
python3 -m venv .build/toolchain
.build/toolchain/bin/python -m pip install ziglang==0.17.1
Scripts/package.sh
open .build/flowstate.app
```

Run `Scripts/install.sh` to install or update the copy in `/Applications`.

## First shoot

1. **Import** with ⇧⌘I. **Add** leaves files where they are. **Copy** puts them in one folder, checks each copy and skips exact duplicates already copied into that folder. Inserting a card also offers to import it.
2. **Cull** in Grid (G) or Loupe (E). Press 1 to 5 to rate, 0 to clear, P to pick, X to reject and U to unflag. Hold Shift to move to the next photo. Filter by rating, camera, lens, exposure or time, then drag photos into collections or save the search as a smart collection.
3. **Develop** with D. Press R to crop, W for white balance, V for Monochrome, J for clipping, `\` for the original and Y for before and after. Click a slider’s name, then use `+` and `−` to change it. Double-click the name to reset it.
4. **Export** with ⇧⌘E. Choose JPEGs, original RAWs or both. Only selected photos are exported.

F shows the photo full view, Tab hides the side panels and F5 to F8 toggle each panel. Right-click the photo in Loupe or Develop to change the **Background Colour**. See the [full shortcut list](docs/lightroom-coverage.md#mac-shortcuts).

Crops use fixed shapes such as 3:2, 4:5, 16:9 and square. Press X while cropping to swap orientation and **Return** to apply. Changing photo or tool first discards the crop. You cannot resize a crop freely yet, and the crop tool has no straighten control. **Transform → Rotate** can level a photo. Imported crops and angles are kept.

If two cameras disagree on the time, right-click selected photos and choose **Adjust capture time…**. The originals’ EXIF does not change.

### Share Develop settings

Copy with ⇧⌘C, paste with ⇧⌘V or sync the selection with ⇧⌘S. You choose which settings to include and can save that list as a subset. Lens corrections, Transform, crop and rotation start unchecked. **Auto Sync** applies each change to every selected photo and switches off when you leave Develop. **Match Total Exposures** (⌥⇧⌘M) evens out a sequence using shutter speed, aperture and ISO. It skips photos with missing data or whose Exposure would pass ±5, and cannot account for changing light. One Undo restores the whole batch.

### Name, size and post-process exports

- Exports render from the original, so highlights and colour can differ from the preview.
- Set a prefix and starting number, or keep the original names. Existing files are skipped.
- Set the long edge. Smaller photos are not enlarged.
- Set a size limit in KB. The app lowers quality to as little as 10% to fit. If that is not enough, the photo fails and its dimensions stay the same.
- JPEGs are sRGB and leave out the camera’s EXIF and your Develop settings. RAWs are exact copies, including any location or edits already inside them.
- For a selected RAW and JPEG pair, the JPEG is developed unless only the RAW has edits.
- With JPEGmini Pro installed, you can open finished JPEGs there. The app remembers this choice and cannot confirm the compression. **Check JPEGmini’s save settings first**, because it may replace your exports.

**In development for 0.4.0** · If you cancel an export or some files fail, the summary groups missing files by reason. **Try Again** keeps their names and settings and leaves completed files alone. **Show in Library** selects the affected photos so you can locate missing originals or change the export settings.

### Find the edit behind an export (unreleased)

Drop a JPEG or TIFF on the window or choose **File → Find Original…**. A single exact match opens in Develop and shows the export date, even after a rename. If the edit has changed, compare the export on the left with the current edit on the right. Choose **Save Snapshot** to keep the exported edit or **Create Virtual Copy** to work on it separately. Neither replaces the current edit. Apply a saved snapshot from **Snapshots** in Develop.

Resized, recompressed or slightly cropped pictures can give several possible matches. Click a thumbnail or use the arrow keys to compare each one with your file. Press Return to open the selected photo or Escape to close. Older exports without a record can only suggest an original by picture, with no export date or saved edit. The search stays on your Mac and never changes the file.

## Projects and backups

Work in the default catalogue or make a separate `.flowstate` project with ⌘N. Edits save as you work, only in the catalogue. If something else changes an open project, saving stops until you reopen it. The app never writes sidecars or changes your originals.

**File → Back Up Catalogue…** saves edits, ratings and collections, **not your photographs**. **File → Restore Catalogue…** opens a backup as a new project. Opening the backup with ⌘O edits the backup itself. Close a project before moving its file. **Export Catalogue Metadata** writes every photo’s details, even those hidden by filters, and cannot be restored. Keep both files private. They contain file paths and can include camera serial numbers. A catalogue that a newer flowstate has updated won’t open in this version, so back up before you update.

### Track a shoot folder

Expand **Folders** in the sidebar to browse by folder, even when a drive is offline. Choose **File → Track Folder…** to watch a folder and its subfolders. New photos wait for your review before import. Finish copying before you import them. Hidden files, links and photos stored only in the cloud are skipped.

### Locate a moved original

You can browse offline photos from saved previews, but exporting needs the original. When only an older preview is left, it is marked **Preview out of date**. The **Unavailable** filter shows files that are missing, changed or unreadable. Right-click one and choose **Locate Original…**, or select several and choose **File → Find Originals…**. The search compares file contents, so names can change. Your edits stay attached.

## Bring presets and catalogues from Lightroom

The app finds your installed Lightroom presets, both XMP and older `.lrtemplate` files. Use + under **Presets** to add others. It lists settings it cannot apply before you use them. Masks, Adobe profiles and automatic B&W mixes are not supported. [How settings are mapped](docs/lightroom-coverage.md#preset-mapping).

### Try a Classic catalogue locally

An experimental command-line tool copies collections, ratings, flags, virtual copies and supported edits into a new project. Smart collections, masks, profiles and edit history do not transfer. Back up first, close Lightroom Classic and use an originals folder where every filename is unique.

```sh
catalogue=~/Pictures/Lightroom/Shoot.lrcat
originals=~/Pictures/Shoot
project=~/Documents/flowstate/Shoot.flowstate
python3 Scripts/mirror.py "$catalogue" "$originals" "$project" --inspect
python3 Scripts/mirror.py "$catalogue" "$originals" "$project"
```

Use your own three paths. Keep the project outside the originals and the catalogue’s folder. `--inspect` only checks for matches. After importing, read `Shoot.report.json` beside the project for failures and skipped settings. Keep both private. [What transfers](docs/lightroom-coverage.md#catalogue-import).

## Roadmap

**[0.2.0](CHANGELOG.md#020---2026-12-27) is out.** Choose Adobe Color or Adobe Monochrome in Develop on [supported RAW files](#required-raw-cameras) with Lightroom Classic installed. Previews and JPEGs keep the profile and your edits. Temp and Tint use Lightroom’s values with either profile. Offline photos show a warning when the saved preview is out of date.

- **0.3.0 planned** · A [new interface](https://github.com/paulbalaji/flowstate/issues/122) in neutral greys. Bring JPEGs closer to what you see in Develop at high ISO, especially in noisy shadows. Use [Colour and Monochrome](https://github.com/paulbalaji/flowstate/issues/74) without Lightroom Classic.
- **0.4.0 planned** · Support [every ISO on all seven cameras](https://github.com/paulbalaji/flowstate/issues/126) and use the GPU to update the photo faster as you drag a slider. Add [free crop and straighten](https://github.com/paulbalaji/flowstate/issues/51), [healing](https://github.com/paulbalaji/flowstate/issues/22), [gradient masks](https://github.com/paulbalaji/flowstate/issues/52) and [types of film grain](https://github.com/paulbalaji/flowstate/issues/128). [Retry only missing exports](https://github.com/paulbalaji/flowstate/issues/55).
- **Later** · Once every ISO works, [try reading RAW files by format instead of by camera model](https://github.com/paulbalaji/flowstate/issues/127). [Lens Blur](https://github.com/paulbalaji/flowstate/issues/36) is also planned.
- **In development** · [Find the original and edit from an exported picture](https://github.com/paulbalaji/flowstate/issues/124) and compare possible matches side by side.

Not planned: tethering, merging HDR and panoramas, face search, maps, print, books, slideshows and web galleries. The [north star](docs/north-star.md) says why.

There is no video support. The [Lightroom comparison](docs/lightroom-coverage.md) covers each workflow in detail.

## Technical documentation

[App structure, data and tests](docs/zig.md) · [Compare with Lightroom](docs/lightroom-rendering.md#compare-with-lightroom-locally) · [Reference tests](docs/reference-rendering.md) · [RAW renderers](docs/raw-profiles.md) · [Apple silicon](docs/apple-silicon.md) · [Screenshots and website](docs/screenshots.md)

[Issues](https://github.com/paulbalaji/flowstate/issues) · [MIT licence](LICENSE)
