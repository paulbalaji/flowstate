# flowstate

A photo workspace for the Mac, for people who know Lightroom. Import a shoot, cull it, make reversible edits and deliver JPEGs, TIFFs or the original RAWs. The layout, most shortcuts and slider names follow Lightroom Classic. Your catalogue, edits and originals stay on your Mac.

**This is an early preview.** The catalogue format can still change. Keep a separate backup of your originals.

**[Download the latest version](https://github.com/paulbalaji/flowstate/releases/latest)** or [build it yourself](#build). [What changed](CHANGELOG.md)

[![Develop workspace with the histogram, tone controls and filmstrip around a Glacier National Park landscape](website/screenshots/develop.jpg)](website/screenshots/develop.jpg)

<details>
<summary>Library view with ratings, collections and camera metadata</summary>

[![Library workspace with an expanded folder tree and a grid of twelve photographs](website/screenshots/library.jpg)](website/screenshots/library.jpg)

</details>

Photos from Glacier National Park, National Park Service. [Credits](docs/screenshots.md)

Sort the Library by import order, capture time or highest rating.

## Before you rely on it

- **Colour in Develop does not match Lightroom unless you choose an [Adobe profile](#use-an-adobe-profile-in-develop).** RAW files with other profiles use Apple’s RAW decoder, in Develop and in JPEGs.
- **Adobe profiles need Lightroom Classic installed** and accept only the files listed below.
- **[TIFF export](#export-tiffs) of RAW files needs an Adobe profile in Develop**, so it accepts only the files listed below too.
- **Presets are approximate.** Develop has no masks or healing, and presets do not select Adobe profiles.

## Required RAW cameras

Support focuses on these seven cameras. Other files macOS can decode may open, but we do not test or tune for them. RAW decoding also depends on your macOS version.

On macOS 27.3, at least one original from each camera exported a full-size JPEG. Two kinds of file did not open: Nikon ZR High Efficiency★ and Canon 5D Mark IV multiple exposures. Plain High Efficiency from the ZR is untested.

These are the limits for Adobe profiles in **Develop** and for [TIFFs](#export-tiffs) from RAW files.

| Camera | ISO | File | Orientation |
|---|---|---|---|
| Leica Q3 | 100 to 50000 | 60 MP DNG, including centred digital zoom crops. Excludes the Q3 43 | Landscape or portrait |
| Canon EOS R6 Mark III | 100 to 6400 | Full-size RAW or C-RAW CR3, or a supported lossless DNG conversion | Landscape or portrait |
| Canon EOS 5D Mark IV | 100 to 6400 | Full-size CR2, including Dual Pixel. No mRAW, sRAW or multiple exposures | Landscape or portrait |
| Nikon ZR | 100 to 400 | Lossless 14-bit NEF with Nikon’s lens data. Cropped files need distortion correction off. No High Efficiency | Landscape |
| Sony α7 IV | 100 to 6400 | Full-size lossless or uncompressed ARW | Landscape or portrait |
| Sony α7 IV | 100 to 250 | Full-size compressed ARW | Landscape or portrait |
| Ricoh GR III | Any that the file records, up to 65534. Tested at 100 to 500 | Original DNG. Not the GR IIIx | Landscape or portrait |
| iPhone 18 Pro | Any | ProRAW DNG with lossless JPEG or JPEG XL compression, or Bayer DNG with lossless JPEG compression | Landscape or portrait |

On iPhone 18 Pro we have checked rear cameras, including 12 MP and 48 MP ProRAW. Front camera files and colour accuracy on the newer file types remain unverified. Adobe profiles need a matching camera profile for the lens used.

- **R6 Mark III** uses the colour fringing corrections recorded in the CR3 when present.
- **α7 IV**: The file must contain the camera’s chromatic aberration data.

**Above ISO 1600, results match Lightroom Classic less closely.** We have [few examples](docs/raw-profiles.md#profile-tiffs-across-the-supported-iso-ranges) of standard 5D Mark IV RAW at ISO 200 to 5000, Nikon ZR with a NIKKOR lens above ISO 100 and lossless α7 IV at ISO 101 to 399. See the [results by camera](docs/reference-rendering.md#results-by-camera).

## Use an Adobe profile in Develop

In **Basic**, set **Profile** to **Adobe Color** or **Adobe Monochrome** to edit with the profiles from Lightroom Classic on this Mac. New and existing photos keep their profile until you change it.

- The first view of a photo takes a few seconds. Until then you see a temporary picture with the profile name below it, and Temp and Tint wait unless you have already set them.
- The eyedropper (W) sets the Temp and Tint that make the area you click neutral. If none can, it says why and changes nothing.
- **Auto** exposure aims for a mid-tone average and holds back when highlights would clip. It changes only Exposure, while Lightroom’s Auto also moves other sliders.
- **Lens Corrections** says which corrections the file carries and which are applied.
- Temp and Tint work as in Lightroom. A photo stores As Shot or its own Kelvin and Tint, and the WB menu uses Lightroom’s numbers. Other profiles keep separate values, where 6500 and 0 mean As Shot.
- JPEG and [TIFF](#export-tiffs) export use the same profile with your edits, at full size.
- Lightroom adds some sharpening and colour noise reduction to every RAW. This app starts without them. For a similar start, set **Sharpening → Amount** to 40 and **Manual Noise Reduction → Colour** to 25.
- You can’t turn lens corrections on or off with an Adobe profile yet. The other controls work, but we have not compared all of them with Lightroom across their whole range.
- Copy, Sync and Paste carry the profile. flowstate checks each original first. A photo that cannot use the profile, or whose original is offline, keeps its own profile and white balance, and the status bar counts it.
- If a file does not work with the profile, or Lightroom’s profiles are missing, you see the reason in place of the photo and cannot export a JPEG or TIFF. Choose another profile to see the photo.
- When the original is offline, Develop shows the last saved preview and labels it.

## Export TIFFs

Choose **TIFF** in **Export** to continue in another editor. You get a full-size 16-bit file with your edits and crop, and you can export a batch. Set the **Colour space** to ProPhoto RGB, Display P3 or sRGB, and a long edge if you want smaller files.

RAW files need an [Adobe profile](#use-an-adobe-profile-in-develop) in Develop. JPEG, HEIC, PNG and TIFF originals work with any profile. A photo that can’t be exported is listed with the reason, and the rest of the batch continues. For a RAW and JPEG pair, flowstate exports the RAW.

## Install

You need an Apple Silicon Mac with macOS 14 or later.

1. Download `flowstate-<version>.zip` from the [latest release](https://github.com/paulbalaji/flowstate/releases/latest), open it and move flowstate to Applications.
2. Open flowstate. macOS blocks it the first time, because the app isn't notarised by Apple yet.
3. Go to **System Settings → Privacy & Security**, scroll down to **Security** and click **Open Anyway**. You only do this once per download. [Apple's guide](https://support.apple.com/en-gb/102445)

Apple can't vouch for an app that isn't notarised, so only use downloads from this repository. Each one has a SHA-256 checksum next to it.

### Build

To build it yourself you also need Swift 6, the macOS SDK, Git and Python 3. These commands install [Zig 0.17.1](https://ziglang.org/download/) inside the project folder. Skip the two Python lines if you already have that version.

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
4. **Export** with ⇧⌘E. Choose JPEGs, TIFFs, original RAWs or JPEGs with RAWs. Only selected photos are exported.

F shows the photo full view, Tab hides the side panels and F5 to F8 toggle each panel. Right-click the photo in Loupe or Develop to change the **Background Colour**. See the [full shortcut list](docs/lightroom-coverage.md#mac-shortcuts).

Crops use fixed shapes such as 3:2, 4:5, 16:9 and square. Press X while cropping to swap orientation and **Return** to apply. Changing photo or tool first discards the crop. You cannot resize a crop freely yet, and the crop tool has no straighten control. **Transform → Rotate** can level a photo. Imported crops and angles are kept.

If two cameras disagree on the time, right-click selected photos and choose **Adjust capture time…**. The originals’ EXIF does not change.

### Keep several versions

- Select a photo and press **⌘'** to make a virtual copy. It shares the original file and starts with the same edits, rating, flag and keywords. Change them independently. Copies sit beside the original with a label in the grid and a folded corner in the filmstrip.
- In Develop, press **⌘N** or click **+** beside **Snapshots**. Keep the suggested name or type your own. Click a name to apply those edits to that version alone, even with Auto Sync on. Undo takes you back in one step. Use **…** to rename or delete a snapshot.
- Right-click to remove a copy or remove the original and all its copies from the catalogue. The file stays on disk. Removing a version removes its snapshots too.
- Export gives each selected virtual copy its own name. Only the original RAW and camera JPEG pair up.

### Share Develop settings

Copy with ⇧⌘C, paste with ⇧⌘V or sync the selection with ⇧⌘S. You choose which settings to include and can save that list as a subset. Lens corrections, Transform, crop and rotation start unchecked. **Auto Sync** applies each change to every selected photo and switches off when you leave Develop. **Match Total Exposures** (⌥⇧⌘M) evens out a sequence using shutter speed, aperture and ISO. It skips photos with missing data or whose Exposure would pass ±5, and cannot account for changing light. One Undo restores the whole batch.

### Credit and keywords

Select photos and click the pencil beside **Credit** under **Metadata**. Set the photographer, copyright and comma-separated keywords. Save applies to the photos selected when you opened Credit. Suggestions come from this catalogue. A suggestion completes the keyword you’re typing or adds a new one. With several photos selected, the field shows shared keywords. Removing one removes it from the selection. Keywords unique to individual photos stay in place. Search finds all three fields. Use Undo to revert a batch.

### Name, size and post-process exports

- Exports render from the original, so highlights and colour can differ from the preview.
- Choose **Save as…** to name your export settings. Pick a preset to reuse, update, rename or delete it. Presets with the same name get a number so you can still choose each one. Always choose the destination separately.
- Set a prefix and starting number, or keep the original names. For existing files, **Skip** is the default. **Add a number** keeps both versions and gives paired files the same suffix. **Replace after asking** shows one confirmation per batch. flowstate checks the new file before moving the previous one to the Trash. If the Trash is unavailable, the previous file gets a number in the same folder. The report tells you where to find it. Originals in the catalogue, links and folders are protected.
- The catalogue records which photo or virtual copy you exported, its edits, the settings, the time and a fingerprint of the finished file. Nothing extra goes into the file. Changes afterwards, including compression by another app, change the fingerprint. [Finding a photo from its export](https://github.com/paulbalaji/flowstate/issues/124) in the app is planned.
- Check the counts and reasons for skipped or failed files. If you stop the batch, the report lists files already written and marks replacements. **Show in Finder** opens the destination.
- Set the long edge. Smaller photos are not enlarged.
- Set a size limit in KB. flowstate lowers quality to as little as 10% to fit. If that is not enough, the photo fails and its dimensions stay the same.
- JPEGs are sRGB. **Include credit, copyright and keywords** starts on for JPEGs and TIFFs if any selected photo has a credit or copyright. A saved preset uses its own choice. Both formats leave out location, camera serial numbers and Develop settings. RAWs are exact copies, including any location or edits already inside them.
- For a selected RAW and JPEG pair, JPEG export uses the camera JPEG unless only the RAW has edits. TIFF export uses the RAW. Credit, copyright and keywords come from the photo used for the export.
- With JPEGmini Pro installed, you can open finished JPEGs there. flowstate remembers this choice and cannot confirm the compression. **Check JPEGmini’s save settings first**, because it may replace your exports.

## Projects and backups

Work in the default catalogue or make a separate `.flowstate` project with ⌘N in Library. Edits save as you work, only in the catalogue. If something else changes an open project, saving stops until you reopen it. The app never writes sidecars or changes your originals.

Before updating an older catalogue for export records, flowstate saves a backup beside it. **File → Back Up Catalogue…** saves edits, ratings, collections, snapshots and export records, **not your photographs**. **File → Restore Catalogue…** opens a backup as a new project. Opening the backup with ⌘O edits the backup itself. Close a project before moving its file. **Export Catalogue Metadata** writes every photo’s details, even those hidden by filters, and cannot be restored. Keep both files private. They contain file paths and can include camera serial numbers. A catalogue that a newer flowstate has updated won’t open in this version, so back up before you update.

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

## Not done yet

**In progress** [Consistent colour in Develop, previews and exports](https://github.com/paulbalaji/flowstate/issues/74). This covers JPEG, HEIC, PNG and TIFF photos and RAW files with an Adobe profile. Other RAW files still use Apple RAW. Our own colour profiles will eventually remove the need for Lightroom Classic.

Also open:

- Wider ISO, compression and lens coverage on the seven cameras.
- [Masks](https://github.com/paulbalaji/flowstate/issues/52), [healing](https://github.com/paulbalaji/flowstate/issues/22), and [free crop and a straighten tool](https://github.com/paulbalaji/flowstate/issues/51).
- [Compare](https://github.com/paulbalaji/flowstate/issues/46) and [colour labels](https://github.com/paulbalaji/flowstate/issues/47).
- [Output sharpening and watermarks](https://github.com/paulbalaji/flowstate/issues/55).

Not planned: tethering, merging HDR and panoramas, face search, maps, print, books, slideshows and web galleries. The [north star](docs/north-star.md) says why.

There is no video support. The [Lightroom comparison](docs/lightroom-coverage.md) covers each workflow in detail.

## Technical documentation

[App structure, data and tests](docs/zig.md) · [Compare with Lightroom](docs/lightroom-rendering.md#compare-with-lightroom-locally) · [Reference tests](docs/reference-rendering.md) · [RAW processing](docs/raw-profiles.md) · [Apple silicon](docs/apple-silicon.md) · [Screenshots and website](docs/screenshots.md)

[Issues](https://github.com/paulbalaji/flowstate/issues) · [MIT licence](LICENSE)
