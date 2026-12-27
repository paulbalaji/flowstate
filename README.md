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

## Before you rely on it

- **Colour and Monochrome** are built in. You can edit and export without Lightroom. Colours may differ from Lightroom, and older edits can look different.
- **RAWs from other cameras no longer open.** Check the seven cameras and file types below before you update.
- **Presets are approximate.** You can see which profile was adapted and which settings were skipped before you apply a preset.

## Required RAW cameras

The same RAW files work in Develop, JPEG export and [TIFF export](#export-tiffs).

| Camera | ISO | File | Orientation |
|---|---|---|---|
| Leica Q3 | Tested from 100 to 100000 | 60 MP DNG, including centred digital zoom crops. Excludes the Q3 43 | Landscape or portrait |
| Canon EOS R6 Mark III | Tested from 100 to 12800 in RAW, 100 in C-RAW | Full-size RAW or C-RAW CR3, or a supported lossless DNG conversion | Landscape or portrait |
| Canon EOS 5D Mark IV | Tested from 100 to 8000 in CR2, 1600 to 102400 in converted DNG | Full-size CR2 at ISO 100 to 8000, including Dual Pixel, or a supported lossless DNG conversion. mRAW opens but hasn’t been compared with Lightroom. No sRAW or multiple exposures | Landscape or portrait |
| Nikon ZR | Tested from 100 to 4000 | Lossless 14-bit NEF. Unknown lens corrections are skipped. No High Efficiency | Landscape. Portrait checked only on rotated copies |
| Sony α7 IV | Tested from 100 to 6400, also 25600 uncompressed | Full-size lossless or uncompressed ARW | Landscape or portrait |
| Sony α7 IV | Tested from 100 to 2500 | Full-size compressed ARW | Landscape or portrait |
| Ricoh GR III | Any that the file records. Tested from 100 to 51200 | Original DNG. Not the GR IIIx | Landscape or portrait |
| iPhone 18 Pro | Tested up to 12500 | ProRAW DNG with lossless JPEG or JPEG XL compression, or Bayer DNG with lossless JPEG compression | Landscape or portrait |

The ISO ranges above show which files we opened and checked. They do not promise a colour match. Of 13 photos we set aside, none matched Lightroom closely in both profiles in Develop and export. Monochrome exports came closest.

- **Leica Q3** · We compared 47 photos up to ISO 100000 and found that from ISO 25000, shadows tended to look greener and yellower in Colour exports and pinker in Develop.
- **Canon EOS R6 Mark III** · 31 full-size RAW photos up to ISO 12800. Develop and exports still tended to look a little darker.
- **Canon EOS 5D Mark IV** · Four original RAW photos up to ISO 8000. The ISO 8000 export looked slightly lighter.
- **Nikon ZR** · Of eight photos from one flight at ISO 1600 to 4000, the two at ISO 1600 and 2200 had lighter shadows in both Develop and exports.
- **Sony α7 IV** · Of 13 photos up to ISO 25600, some looked brighter in black and white exports, while two compressed RAWs at ISO 1600 and 2500 were brighter in Colour in both Develop and exports.
- **Ricoh GR III** · 46 photos up to ISO 51200. Lighter midtones often looked brighter in Develop and exports. All six photos from ISO 1600 upwards showed the same test chart.
- **iPhone 18 Pro** · No high ISO photos compared with Lightroom. Our checks up to ISO 12500 cannot tell us how closely colour or grain matches.

On iPhone 18 Pro we have checked rear cameras, including 12 MP and 48 MP ProRAW. For Bayer DNGs, flowstate skips optional lens corrections it cannot apply and keeps the others. If a required correction is unavailable, flowstate explains why the photo cannot open. Front camera files and colour accuracy on the newer file types remain unverified.

The **R6 Mark III** uses the colour fringing corrections recorded in the CR3 when present.

We have few examples of standard 5D Mark IV RAW at ISO 200 to 5000, Nikon ZR with a NIKKOR lens above ISO 100 and lossless α7 IV at ISO 101 to 399.

## Choose a profile in Develop

In **Basic**, choose **Colour** or **Monochrome** under **Profile**. New photos start in Colour. Press V to switch between the two. Older black and white edits open in Monochrome and other edits open in Colour.

- The first view of a photo takes a few seconds. Until then you see a temporary picture with the profile name below it, and Temp and Tint wait unless you have already set them.
- The eyedropper (W) sets the Temp and Tint that make the area you click neutral. If none can, it says why and changes nothing.
- **Auto** exposure aims for a mid-tone average and holds back when highlights would clip. It changes only Exposure, while Lightroom’s Auto also moves other sliders.
- **Lens Corrections** says which corrections the file carries and which are applied.
- RAW photos use As Shot or your own Temp in Kelvin and Tint. For JPEG, HEIC, PNG and TIFF photos, 6500 and 0 mean As Shot.
- JPEG and [TIFF](#export-tiffs) export use the same profile with your edits, at full size.
- Lightroom adds some sharpening and colour noise reduction to every RAW. This app starts without them. For a similar start, set **Sharpening → Amount** to 40 and **Manual Noise Reduction → Colour** to 25.
- Lens corrections are automatic. You can still adjust distortion and vignetting manually.
- Copy, Sync and Paste carry the profile.
- When the original is offline, Develop shows the last saved preview and labels it.

## Export TIFFs

Choose **TIFF** in **Export** to continue in another editor. You get a full-size 16-bit file with your edits and crop, and you can export a batch. Set the **Colour space** to ProPhoto RGB, Display P3 or sRGB, and a long edge if you want smaller files.

A photo that can’t be exported is listed with the reason, and the rest of the batch continues. Select both files in a RAW and JPEG pair to make the TIFF from the RAW.

## Install

You need an Apple Silicon Mac with macOS 14 or later.

1. Download `flowstate-<version>.zip` from the [latest release](https://github.com/paulbalaji/flowstate/releases/latest), open it and move flowstate to Applications.
2. Open flowstate. macOS blocks it the first time, because the app isn't notarised by Apple yet.
3. Go to **System Settings → Privacy & Security**, scroll down to **Security** and click **Open Anyway**. You only do this once per download. [Apple's guide](https://support.apple.com/en-gb/102445)

Apple can't vouch for an app that isn't notarised, so only use downloads from this repository. Each one has a SHA-256 checksum next to it.

### Build

To build it yourself you also need Swift 6.2 or later, the macOS SDK, Git and Python 3. These commands install [Zig 0.17.1](https://ziglang.org/download/) inside the project folder. Skip the two Python lines if you already have that version.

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

1. **Import** with ⇧⌘I. **Add** is the default. It leaves your files where they are and writes no second file. **Copy** puts them in one folder, checks each copy and skips exact duplicates already copied into that folder. A memory card or USB stick starts on Copy, since photos added from it only open while it is connected. Inserting a card also offers to import it.
2. **Cull** in Grid (G) or Loupe (E). Sort by import order, capture time or highest rating. Press 1 to 5 to rate, 0 to clear, P to pick, X to reject and U to unflag. Hold Shift to move to the next photo. Filter by rating, camera, lens, exposure or time, then drag photos into collections or save the search as a smart collection.
3. **Develop** with D. Press R to crop, W for white balance, V for Monochrome, J for clipping, `\` for the original and Y for before and after. Click a slider’s name, then use `+` and `−` to change it. Double-click the name to reset it.
4. **Export** with ⇧⌘E. Choose JPEGs, TIFFs, original RAWs or JPEGs with RAWs. Only selected photos are exported.

On the photo or in the grid, Tab hides the side panels and Shift-Tab hides all panels, as in Lightroom Classic. The same key brings them back. When a control has the keyboard, Tab moves to the next one and Shift-Tab goes back. Click a slider’s name to start there. To reach the controls from the photo without a mouse, press Control-F7 to turn on **Keyboard navigation** in macOS. On macOS 14 and 15, Tab does not reach every slider yet. Click a slider’s name there.

Use the arrow keys on a focused slider, with Shift for larger steps or Option for fine adjustments. Press Esc to cancel a drag on a slider, the tone curve or a colour wheel. After a drag or a change of photo, Left and Right move between photos again. Space opens Loupe or toggles zoom, even on a focused slider.

F shows the photo full view and F5 to F8 toggle each panel. Option-Tab and Option-Shift-Tab hide panels from anywhere except a text field. Right-click the photo in Loupe or Develop to change the **Background Colour** from Darker Grey. See the [full shortcut list](docs/lightroom-coverage.md#mac-shortcuts).

Crops use fixed shapes such as 3:2, 4:5, 16:9 and square. Press X while cropping to swap orientation and **Return** to apply. Changing photo or tool first discards the crop. You cannot resize a crop freely yet, and the crop tool has no straighten control. **Transform → Rotate** can level a photo. Imported crops and angles are kept.

If two cameras disagree on the time, right-click selected photos and choose **Adjust capture time…**. The originals’ EXIF does not change.

### Share Develop settings

Copy with ⇧⌘C, paste with ⇧⌘V or sync the selection with ⇧⌘S. You choose which settings to include and can save that list as a subset. Manual lens corrections, Transform, crop and rotation start unchecked. White Balance only transfers between RAW photos or between finished pictures. Sync shows how many photos it skips. **Auto Sync** applies each change to every selected photo and switches off when you leave Develop. **Match Total Exposures** (⌥⇧⌘M) evens out a sequence using shutter speed, aperture and ISO. It skips photos with missing data or whose Exposure would pass ±5, and cannot account for changing light. One Undo restores the whole batch.

### Name, size and post-process exports

- Develop, previews and exports use the same profiles. Exports render from the original, so highlights and colour can differ from the preview.
- Set a prefix and starting number, or keep the original names. Existing files are skipped.
- Set the long edge. Smaller photos are not enlarged.
- Set a size limit in KB. The app lowers quality to as little as 10% to fit. If that is not enough, the photo fails and its dimensions stay the same.
- JPEGs are sRGB. JPEGs and TIFFs leave out the camera’s EXIF and your Develop settings. RAWs are exact copies, including any location or edits already inside them.
- For JPEG export of a RAW and JPEG pair, the JPEG is developed unless only the RAW has edits.
- With JPEGmini Pro installed, you can open finished JPEGs there. The app remembers this choice and cannot confirm the compression. **Check JPEGmini’s save settings first**, because it may replace your exports.

## Projects and backups

The first time you open an older catalogue, flowstate saves a dated backup beside it. To go back, open the backup with flowstate 0.2.0.

**Show backup in Finder** selects the backup. **Done** or Esc keeps your current view. **Show photos** opens **After update** in the grid. **Check RAW support** lists RAW photos that may no longer open, based on their camera and file type. These lists last until you close the catalogue or quit flowstate. Offline and unsupported RAW photos keep any saved previews with a warning. Reconnect the originals to finish updating Temp and Tint. You can still rate, flag and tag a photo that can’t be displayed.

Work in the default catalogue or make a separate `.flowstate` project with ⌘N. Edits save as you work, only in the catalogue. If something else changes an open project, saving stops until you reopen it. The app never writes sidecars or changes your originals.

**File → Back Up Catalogue…** saves edits, ratings and collections, **not your photographs**. **File → Restore Catalogue…** opens a backup as a new project. Opening the backup with ⌘O edits the backup itself. Close a project before moving its file. **Export Catalogue Metadata** writes every photo’s details, even those hidden by filters, and cannot be restored. Keep both files private. They contain file paths and can include camera serial numbers.

### Track a shoot folder

Browse by folder under **Folders** in the Library, even when a drive is offline. Choose **File → Track Folder…** to watch a folder and its subfolders. New photos wait for your review before import. Finish copying before you import them. Hidden files, links and photos stored only in the cloud are skipped.

### Locate a moved original

You can browse offline photos from saved previews, but exporting needs the original. When only an older preview is left, it is marked **Preview out of date**. The **Unavailable** filter shows files that are missing, changed or unreadable. Right-click one and choose **Locate Original…**, or select several and choose **File → Find Originals…**. The search compares file contents, so names can change. Your edits stay attached.

flowstate doesn’t apply Lightroom edits from XMP files or from XMP saved inside a RAW. If another app writes metadata into a photo after import, flowstate treats it as a changed original and won’t export it. Restore the original from a backup, or import the changed file under a new name. To keep your flowstate edits, select the old photo, copy the settings you want with ⇧⌘C, then select the new photo and paste with ⇧⌘V.

## Bring presets and catalogues from Lightroom

The app finds your installed Lightroom presets, both XMP and older `.lrtemplate` files. Use + under **Presets** to add others. Click the arrow beside a preset to see its settings. Clicking the preset applies it. Black and white profiles become Monochrome and other profiles become Colour. Presets that use Modern 01 adjust Saturation. Those that use B&W 03 adjust Contrast and the Aqua and Blue sliders in B&W Mix. You can change these settings after applying the preset. Masks and automatic B&W mixes are skipped. [How settings are mapped](docs/lightroom-coverage.md#preset-mapping).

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

- **[0.3.1](https://github.com/paulbalaji/flowstate/releases/tag/v0.3.1), latest** · Opens more RAWs that other apps changed before you imported them, and Nikon ZR photos marked as portrait.
- **[0.3.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.3.0)** · [Colour and Monochrome](https://github.com/paulbalaji/flowstate/issues/74) without Lightroom Classic, a [new interface](https://github.com/paulbalaji/flowstate/issues/122) in neutral greys and [16-bit TIFFs](#export-tiffs). [High ISO comparisons](#required-raw-cameras) show where photos still differ from Lightroom.
- **[0.2.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.2.0)** · Silvergrain became flowstate. White balance uses Lightroom’s Temp and Tint numbers.
- **[0.1.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.1.0)** · First release.

What comes next:

- **0.4.0, in progress** · [Free crop and straighten](https://github.com/paulbalaji/flowstate/issues/51), [your own presets](https://github.com/paulbalaji/flowstate/issues/25), [types of film grain](https://github.com/paulbalaji/flowstate/issues/128), [Compare](https://github.com/paulbalaji/flowstate/issues/46) for two to six photos and [finding the edit behind an exported photo](https://github.com/paulbalaji/flowstate/issues/124). Supported RAWs open [whatever the ISO](https://github.com/paulbalaji/flowstate/issues/126), and the GPU updates the photo as you drag a slider.
- **0.5.0, planned** · [Masks](https://github.com/paulbalaji/flowstate/issues/52), [healing](https://github.com/paulbalaji/flowstate/issues/22) and importing a [Lightroom Classic catalogue](https://github.com/paulbalaji/flowstate/issues/53) with its edits.
- **Later** · [Lens Blur](https://github.com/paulbalaji/flowstate/issues/36) and [reading RAW files by format instead of by camera model](https://github.com/paulbalaji/flowstate/issues/127).

Not planned: tethering, merging HDR and panoramas, face search, maps, print, books, slideshows and web galleries. The [north star](docs/north-star.md) says why.

There is no video support. The [Lightroom comparison](docs/lightroom-coverage.md) covers each workflow in detail.

## Technical documentation

[App structure, data and tests](docs/zig.md) · [Compare with Lightroom](docs/lightroom-rendering.md#compare-with-lightroom-locally) · [Reference tests](docs/reference-rendering.md) · [RAW processing](docs/raw-profiles.md) · [Apple silicon](docs/apple-silicon.md) · [Screenshots and website](docs/screenshots.md)

[Issues](https://github.com/paulbalaji/flowstate/issues) · [MIT licence](LICENSE)
