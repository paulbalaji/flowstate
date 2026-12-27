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
- **Lightroom presets are approximate.** You can see which profile was adapted and which settings were skipped before you apply a preset.

## Required RAW cameras

On all seven cameras, flowstate opens supported RAW files at any ISO, even if the camera didn’t record it. The same files work in Develop, JPEG export and [TIFF export](#export-tiffs). At high ISO, shadows can change as you drag a slider. When you let go, Fit updates to match the export more closely.

| Camera | ISO | File | Orientation |
|---|---|---|---|
| Leica Q3 | Tested from 100 to 100000 | 60 MP DNG, including centred digital zoom crops. Excludes the Q3 43 | Landscape or portrait |
| Canon EOS R6 Mark III | Tested from 100 to 12800 in RAW, 100 in C-RAW | Full-size RAW or C-RAW CR3, or a supported lossless DNG conversion | Landscape or portrait |
| Canon EOS 5D Mark IV | Tested from 100 to 8000 in full-size CR2, 100 in mRAW and sRAW, 1600 to 102400 in converted DNG | Full-size CR2, including Dual Pixel, or a supported lossless DNG conversion. One mRAW and one sRAW opened. No multiple exposures | Landscape or portrait |
| Nikon ZR | Tested from 100 to 4000 | Lossless 14-bit NEF. Unknown lens corrections are skipped. No High Efficiency | Landscape. Portrait checked only on rotated copies |
| Sony α7 IV | Tested from 100 to 12800 lossless and 100 to 25600 uncompressed | Full-size lossless or uncompressed ARW | Landscape or portrait |
| Sony α7 IV | Tested from 100 to 2500 in 14-bit and 100 to 6400 in 12-bit | Full-size compressed ARW | Landscape or portrait |
| Ricoh GR III | Tested from 100 to 51200 | Original DNG. Not the GR IIIx | Landscape or portrait |
| iPhone 18 Pro | Public ProRAW samples from 20 to 80. Other files tested up to 12500 | ProRAW DNG with lossless JPEG or JPEG XL compression, or Bayer DNG with lossless JPEG compression | Landscape or portrait |

The ISO ranges above show which files we opened and checked. They do not promise a colour match. Of 13 photos we set aside, none matched Lightroom closely in both profiles in Develop and export. Monochrome exports came closest.

- **Leica Q3** · We compared 47 photos up to ISO 100000 and found that from ISO 25000, shadows tended to look greener and yellower in Colour exports and pinker while moving a slider.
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

- A RAW photo can take a few seconds to open. If a saved preview matches your profile and RAW settings, you can see slider changes on it while you wait. At 100%, the preview stays enlarged until fine detail is ready. Temp and Tint wait unless you have already set them.
- The eyedropper (W) sets the Temp and Tint that make the area you click neutral. If none can, it says why and changes nothing.
- **Auto** exposure aims for a mid-tone average and holds back when highlights would clip. It changes only Exposure, while Lightroom’s Auto also moves other sliders.
- **Lens Corrections** says which corrections the file carries and which are applied.
- RAW photos use As Shot or your own Temp in Kelvin and Tint. For JPEG, HEIC, PNG and TIFF photos, 6500 and 0 mean As Shot.
- JPEG and [TIFF](#export-tiffs) export use the same profile with your edits, at full size.
- In 0.3.1, RAW photos start without sharpening or colour noise reduction. Lightroom starts with **Sharpening → Amount** at 40 and **Noise Reduction → Colour** at 25.
- Lens corrections are automatic. You can still adjust distortion and vignetting manually.
- Copy, Sync and Paste carry the profile.
- When the original is offline, Loupe, Compare and Develop can show the preview saved by Add. Grid and the filmstrip mark camera previews until your RAW colours are ready.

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

1. **Import** with ⇧⌘I. **Add** is the default for folders, even after a card, unless you choose **Copy** for folders. It leaves originals in place and lets you start editing while photo details load. **Copy** checks every selected original before opening photos, even if a RAW cannot be opened. Exact duplicates already copied to that folder are skipped. Cards and USB sticks default to **Copy**, including when reviewing a tracked folder. Choose a drive separate from the card. Choose **Second copy…** for another checked copy on a different drive. If flowstate cannot tell whether the drives are separate, it tells you. Names already in the folder get a number, keeping RAW, JPEG and XMP files together.
2. **Cull** in Grid (G), Loupe (E) or Compare (C). Sort by import order, capture time or highest rating. Press 1 to 5 to rate, 0 to clear, P to pick, X to reject and U to unflag. Hold Shift to move to the next photo. Filter by rating, camera, lens, exposure or time, then drag photos into collections or save the search as a smart collection. In the unreleased build, press ⌘N in Library to create a collection from the selection.
3. **Develop** with D. Press R to crop, W for white balance, V for Monochrome, J for clipping, `\` for the original and Y for before and after. Click a slider’s name, then use `+` and `−` to change it. Double-click the name to reset it.
4. **Export** with ⇧⌘E. Choose JPEGs, TIFFs, original RAWs or JPEGs with RAWs. Only selected photos are exported.

In Loupe or Develop, choose **Fit**, **100%** or **200%**. At Fit, pause after dragging to see the detail in a tight crop. At 100%, one photo pixel fills one screen pixel, including on Retina. Click to zoom in on a detail, then drag to pan. Z or Space switches between the last two sizes. The same area stays in view when you step through photos or switch between Loupe and Develop. Reconnect offline originals to check focus.

In Library, press **C** to compare the selection or one photo and its neighbour. Up to six photos fit on screen. During Add you can compare photos that have finished loading. Left and Right step through photos while the first stays put. Return swaps the outlined photo with the first, or the first two when the first is outlined. Up and Down move the highlight. Flags and stars apply only to the highlighted photo. Click a detail or press Z or Space to switch between Fit and 100%. Drag or press Shift with an arrow key to pan. Press K to move one photo independently, then K again to keep that offset as you pan together. Wait for the loading label to clear before judging focus. Press G to return to the selection with your choice active.
In the unreleased build, Add saves larger previews in the background. Loupe prepares the next two photos and one behind as you browse. On an unedited RAW, **Camera preview** means you’re seeing the camera’s colours. At 100%, Loupe uses that preview only if it covers the full photo. Wait for **Loading 100%** to clear before judging focus.

In Library, press **C** to compare the selection or one photo and its neighbour. Up to six photos fit on screen. Left and Right step through candidates while the first photo stays put. Press Return to swap the active candidate with the first photo. Up and Down move the highlight. Flags and stars apply only to the highlighted photo. Click a detail or press Z or Space to switch between Fit and 100%. Drag or press Shift with an arrow key to pan. Press K to move one photo independently, then K again to keep that offset as you pan together. Wait for the loading label to clear before judging focus. Press G to return to the selection with your choice active.

On the photo or in the grid, Tab hides the side panels and Shift-Tab hides all panels, as in Lightroom Classic. The same key brings them back. Click a slider’s name to give it the keyboard. Tab then moves to the next slider in the panel and Shift-Tab goes back, and from the last one Tab returns to the photo. To reach every control without a mouse, press Control-F7 to turn on **Keyboard navigation** in macOS. Tab then always moves between controls.

Use the arrow keys on a focused slider, with Shift for larger steps or Option for fine adjustments. Press Esc to cancel a drag on a slider, the tone curve or a colour wheel. After a drag or a change of photo, Left and Right move between photos again. Space opens Loupe or toggles zoom, even on a focused slider.

F shows the photo full view and F5 to F8 toggle each panel. Option-Tab and Option-Shift-Tab hide panels from anywhere except a text field. Right-click the photo in Loupe or Develop to change the **Background Colour** from Darker Grey. See the [full shortcut list](docs/lightroom-coverage.md#mac-shortcuts).

In the unreleased build, press ⇧W for **Masking**. Press M and drag for a linear gradient or ⇧M for a radial one. Choose **Subject** to select the foreground on this Mac. Add, subtract or intersect selections under the mask, then set its sliders. O shows the overlay, ↑ and ↓ move through the list and Delete removes the selected part. Sync and Paste leave the destination’s masks alone if the source includes Subject.

Choose **Brush** to paint. Adjust Size with `[` and `]`, or hold Shift with those keys to change Feather. Flow sets how much a stroke adds. Turn on Follow edges for a clear boundary such as a skyline. Hold Option to erase from the selected brush. Esc discards the current stroke and Undo removes one finished stroke at a time.

In the unreleased build, crop freely. Drag a corner or an edge. Drag inside the frame to move the photo, or outside it to turn the photo. The lock keeps the shape, and holding Shift does the opposite of the lock for one drag. To straighten, use the **Angle** slider, or click the level and draw a line along the horizon. Holding ⌘ while you draw does the same. X swaps orientation, a double-click brings back the whole photo, **Return** applies and Escape cancels. Going to another photo or tool, or quitting, keeps the crop. Crops and angles imported from Lightroom open in the same tool.

If two cameras disagree on the time, right-click selected photos and choose **Adjust capture time…**. The originals’ EXIF does not change.

### Share Develop settings

Copy with ⇧⌘C, paste with ⇧⌘V or sync the selection with ⇧⌘S. You choose which settings to include and can save that list as a subset. In the unreleased build, Copy and Sync start with the changes on this photo except masks, crop and 90° turns. **Modified** restores that selection. Paste applies the settings you copied. White Balance only transfers between RAW photos or between finished pictures. **Auto Sync** applies each change to the selection and switches off when you leave Develop. In the unreleased build, presets, Paste, Sync and Auto Sync skip offline photos and tell you how many they skipped. **Match Total Exposures** (⌥⇧⌘M) evens out a sequence using shutter speed, aperture and ISO. It skips photos with missing data or whose Exposure would pass ±5, and cannot account for changing light. One Undo restores the whole batch.

### Choose grain

In the unreleased build, open **Grain** in Develop and choose **Type**. Try Standard, Speckled or Coarse for neutral grain. Night Colour adds flecks of colour that turn grey in Monochrome.

If Amount is zero, choosing any type except Standard sets it to 25. One Undo takes both changes back. Double-click **Type** to return to Standard and keep Amount, Size and Roughness. Lightroom presets that include grain use Standard.

### Name, size and post-process exports

In the unreleased build, Export reuses your last settings and folder if available. Save settings as a preset to reuse them later. Under **Existing files**, choose **Number** to keep both files, skip existing names or confirm replacement. A completed export offers **Show in Finder** on the status line. Skipped or failed files stay in the summary. Under Metadata, click Credit to set the photographer, copyright and keywords for a selection. You can include them in JPEGs and TIFFs.

- **File → Export Again** (⌥⇧⌘E) exports the current selection with the previous folder and settings. Replace still asks before overwriting. If there’s no previous folder or it’s unavailable, Export opens so you can choose one.
- Develop, previews and exports use the same profiles. Exports render from the original, so highlights and colour can differ from the preview.
- Set a prefix and starting number, or keep the original names. By default, existing files are skipped.
- Set the long edge. Smaller photos are not enlarged. With **Grain** on, a tight crop can grow to fit the requested size within the original frame. Full size keeps the crop’s own dimensions. Grain looks finer in smaller exports and stays the same size and strength when you crop at a fixed output size.
- Set a size limit in KB. The app lowers quality to as little as 10% to fit. If that is not enough, the photo fails and its dimensions stay the same.
- JPEGs are sRGB. JPEGs and TIFFs leave out the camera’s EXIF and your Develop settings. RAWs are exact copies, including any location or edits already inside them.
- For JPEG export of a RAW and JPEG pair, the JPEG is developed unless only the RAW has edits.
- With JPEGmini Pro installed, you can open finished JPEGs there. The app remembers this choice and cannot confirm the compression. **Check JPEGmini’s save settings first**, because it may replace your exports.

**In development for 0.4.0** · If you cancel an export or some files fail, the summary groups missing files by reason. **Try Again** keeps their names and settings and leaves completed files alone. **Show in Library** selects the affected photos so you can locate missing originals or change the export settings.
### Keep another edit (unreleased)

Press ⌘' to make a virtual copy. It shares the original file and has its own edits. In Develop, press ⌘N to save a named snapshot. Choose it in Snapshots to apply it, then use ⌘Z to go back. Removing a photo from the catalogue also removes its copies, snapshots and export records. Undo restores them.

### Find the edit behind an export (unreleased)

Drop a JPEG or TIFF on the window or choose **File → Find Exported Edit…**. A single exact match opens in Develop and shows the export date, even after a rename. If several edits match, flowstate selects the one with the same filename first. If the edit has changed, compare the export on the left with the current edit on the right. Choose **Save Snapshot** to keep the exported edit or **Create Virtual Copy** to work on it separately. Neither replaces the current edit. Apply a saved snapshot from **Snapshots** in Develop.

Resized, recompressed or slightly cropped pictures can give several possible matches. Click a thumbnail or use the arrow keys to compare each one with your file. Press Return to open the selected photo or Escape to close. Older exports without a record can only suggest an original by picture, with no export date or saved edit. The search stays on your Mac and never changes the file.

## Projects and backups

The first time you open an older catalogue, flowstate saves a dated backup beside it. To go back, open the backup with your previous version of flowstate.

**Show backup in Finder** selects the backup. **Done** or Esc keeps your current view. **Show photos** opens **After update** in the grid. **Check RAW support** lists RAW photos that may no longer open, based on their camera and file type. These lists last until you close the catalogue or quit flowstate. Offline and unsupported RAW photos keep any saved previews with a warning. Reconnect the originals to finish updating Temp and Tint. You can still rate, flag and tag a photo that can’t be displayed.

Work in the default catalogue or choose **File → New Project** for a separate `.flowstate` project (⌥⌘N in the unreleased build). Edits save as you work, only in the catalogue. If something else changes an open project, saving stops until you reopen it. The app never writes sidecars or changes your originals.

In the unreleased build, reopening a project or the default catalogue on this Mac brings back your photo, folder or collection, filters, sort order and place in the grid. Develop reopens only on the same photo or virtual copy. If it’s gone or hidden, you return to the grid at a nearby photo. Click **Filtered** to clear a search or filter. Restored backups start in the grid.

**File → Back Up Catalogue…** saves edits, ratings and collections, **not your photographs**. **File → Restore Catalogue…** opens a backup as a new project. Opening the backup with ⌘O edits the backup itself. Close a project before moving its file. **Export Catalogue Metadata** writes every photo’s details, even those hidden by filters, and cannot be restored. Keep both files private. They contain file paths and can include camera serial numbers.

### Track a shoot folder

Browse by folder under **Folders** in the Library, even when a drive is offline. Choose **File → Track Folder…** to watch a folder and its subfolders. New photos wait for your review before import. Finish copying before you import them. Hidden files, links and photos stored only in the cloud are skipped.

### Locate a moved original

In the unreleased build, you can keep editing and exporting a supported DNG after another app saves metadata. flowstate checks that the picture, colour, crop and orientation still match. It keeps your edits, virtual copies and catalogue capture time, and rebuilds previews from the RAW. It ignores edits saved by Lightroom. For photos added before this update, let flowstate verify the unchanged original first.

You can browse offline photos from saved previews, but exporting needs the original. When only an older preview is left, it is marked **Preview out of date**. The **Unavailable** filter shows files that are missing, changed or unreadable. Right-click one and choose **Locate Original…**, or select several and choose **File → Find Originals…**. The search compares file contents, so names can change. If Add stops, photos you rated or edited show **Import unfinished**. Reconnect the drive to finish adding them. If you moved a photo before Add finished reading it, confirm the match by name, size and capture time. Without a capture time, the file’s modification time must match. Your edits stay attached.

## Preview a preset

In the unreleased build, rest the pointer on a preset, profile or grain type in Develop. The photo and Navigator show the change. Move away to go back or click to apply it. In the preset list, use ↑ and ↓ to preview, Return to apply and Escape to go back.

Even with Auto Sync on, only the active photo previews the change. Copy, export and History use the settings you’ve applied.

### Try a preset on the selection

In development for 0.6.0. Select photos in Library and click **Try**, or click **Try** beside a preset in Develop. In Compare, press G first. The Grid shows just the selection. Rest the pointer on a preset or use ↑ and ↓ to preview it. Click its name or press Return to keep it in view. Choose **Current** to see your existing edits.

Click a photo to leave it out. Click again to include it. Offline and locked photos stay unchanged. Check the count beside **Apply** and any skipped settings. Click **Apply** or press ⌘Return to save the included edits together. ⌘Z undoes the batch. Esc cancels without saving.

## Save your own presets

In the unreleased build, edit a photo and press ⇧⌘N in Develop. You can also choose **Settings → Save Preset…** or **+** in the Presets panel. Name the preset and choose a folder or type a new one. Changed settings start checked except White Balance, Exposure, crop and rotation. Save Preset lists any changes left out. Choose **Include** or **Include changes** to tick them all. Tick any setting to include its current value, even zero. Unchecked settings stay as they are on each photo.

Your folders appear above Lightroom’s. Click the arrow to see what will change. Click the name to apply it to this photo, or to the selection with Auto Sync on. ⌘Z undoes the whole change. Control-click a preset you made to rename it, move it, update it from the current photo or move it to the Trash.

If you replace a preset, press ⌘Z to restore the previous settings. All catalogues share your presets. To take them to another Mac, copy the contents of `~/Library/Application Support/flowstate/Presets` to the same folder there and choose **Settings → Read Presets Again**.

flowstate doesn’t apply Lightroom edits from XMP files or from XMP saved inside a RAW. If another app writes metadata into a photo after import, flowstate treats it as a changed original and won’t export it. Restore the original from a backup, or import the changed file under a new name. To keep your flowstate edits, select the old photo, copy the settings you want with ⇧⌘C, then select the new photo and paste with ⇧⌘V.

## Bring presets and catalogues from Lightroom

The app finds your installed Lightroom presets, both XMP and older `.lrtemplate` files. Use + under **Presets** to add others. Click the arrow beside a preset to see its settings. Clicking the preset applies it. Black and white profiles become Monochrome and other profiles become Colour. Presets that use Modern 01 adjust Saturation. Those that use B&W 03 adjust Contrast and the Aqua and Blue sliders in B&W Mix. You can change these settings after applying the preset. The unreleased build adds linear and radial gradients from XMP presets to existing masks. Other masks and automatic B&W mixes are skipped. [How settings are mapped](docs/lightroom-coverage.md#preset-mapping).

### Import a Lightroom Classic catalogue

**In development for 0.5.0. Only Lightroom Classic 16.1 has been verified.** Back up your catalogue and close Lightroom Classic. In the project where you want the photos, choose **File → Import Lightroom Catalogue…** and select the catalogue. Review what will come across before you click Import. flowstate leaves the Lightroom catalogue and original photos alone.

Folders, stars, picks, rejects and ordinary collection memberships come across. Virtual copies keep their names, ratings and edits while sharing the original file. Copies that can’t be matched to an original stay in Lightroom. Photos with the same name in different folders stay separate. Offline photos keep their place. Reconnect the drive to see them and export.

The review counts edits without a photo, photos without a matching original and files whose dimensions or capture time conflict with the catalogue. These stay out. If two entries point to the same file on a connected drive, flowstate keeps the later entry. An original already in the project stays in place.

New photos join existing collections with the same name. If several collections in Lightroom share a name, their memberships stay in Lightroom. Supported Develop settings come across, including crop and straighten. Photos may look different with flowstate’s Colour and Monochrome profiles. Unedited photos start as they do with Add. In Develop, open **Presets** to see what was imported, adapted or skipped for the current photo.

Keep your Lightroom catalogue for masks, healing, Lens Blur, Glow, unrecognised edits, snapshots, history, stacks, smart collections, collection sets, colour labels, titles, captions, keywords and credits.

Cancel leaves your project unchanged. **Undo Import** removes the new photos and restores earlier settings in one step. Import again to add new photos and bring edits to photos previously imported without them. Photos you’ve edited in flowstate stay as they are, even after Reset.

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

- **0.4.0, in progress** · [Free crop and straighten](https://github.com/paulbalaji/flowstate/issues/51), [your own presets](https://github.com/paulbalaji/flowstate/issues/25), [four types of film grain](https://github.com/paulbalaji/flowstate/issues/128), [Compare](https://github.com/paulbalaji/flowstate/issues/46) for two to six photos and [finding the edit behind an exported photo](https://github.com/paulbalaji/flowstate/issues/124). Supported RAWs open [whatever the ISO](https://github.com/paulbalaji/flowstate/issues/126), and the GPU updates the photo as you drag a slider.
- **0.5.0, planned** · [Masks](https://github.com/paulbalaji/flowstate/issues/52), [healing](https://github.com/paulbalaji/flowstate/issues/22) and importing a [Lightroom Classic catalogue](https://github.com/paulbalaji/flowstate/issues/53) with its edits.
- **0.6.0, planned** · [Try a preset on the selection](https://github.com/paulbalaji/flowstate/issues/136) and leave out individual photos before applying it.
- **Later** · [Lens Blur](https://github.com/paulbalaji/flowstate/issues/36) and [reading RAW files by format instead of by camera model](https://github.com/paulbalaji/flowstate/issues/127).

Not planned: tethering, merging HDR and panoramas, face search, maps, print, books, slideshows and web galleries. The [north star](docs/north-star.md) says why.

There is no video support. The [Lightroom comparison](docs/lightroom-coverage.md) covers each workflow in detail.

## Technical documentation

[App structure, data and tests](docs/zig.md) · [Compare with Lightroom](docs/lightroom-rendering.md#compare-with-lightroom-locally) · [Reference tests](docs/reference-rendering.md) · [RAW processing](docs/raw-profiles.md) · [Apple silicon](docs/apple-silicon.md) · [Screenshots and website](docs/screenshots.md)

[Issues](https://github.com/paulbalaji/flowstate/issues) · [MIT licence](LICENSE)
