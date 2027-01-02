# flowstate

Import a shoot, choose your photos and edit them on your Mac. Export JPEGs, 16-bit TIFFs or the original RAWs. Your edits stay in the project. Your originals stay untouched.

**[Download 0.18.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.18.0)** · [Install](#install) · [Build](#build) · [What changed](CHANGELOG.md)

[0.18.0](https://flowstate.rocks/blog/0-18-0/) adds twelve [films](#choose-a-profile-in-develop) and [double exposures](#lay-two-photos-over-each-other). Open Shadows on backlit photos and check detail in a 100% close-up.

**Updating from 0.17.0 or earlier? Back up each project first.** Use **File → Back Up Project…** and back up your originals separately. Your settings stay the same. Check **After update** for photos whose rendering may have changed, including photos with raised Shadows. 0.17.0 and earlier can’t open an updated project. [How to go back](#projects-and-backups)

[![Develop workspace with film profiles, tone controls and a filmstrip around a Glacier National Park landscape](website/screenshots/develop.jpg)](website/screenshots/develop.jpg)

<details>
<summary>Library view with ratings, collections and camera metadata</summary>

[![Library workspace with an expanded folder tree and a grid of twelve photographs](website/screenshots/library.jpg)](website/screenshots/library.jpg)

</details>

Photos from Glacier National Park, National Park Service. [Credits](docs/screenshots.md)

## Coming from Lightroom Classic

**Start with one shoot.** Choose **Add** to leave your originals in place. Press G for Grid, E for Loupe, C for Compare and D for Develop. [Walk through a first shoot](#first-shoot) or [import a Lightroom Classic catalogue](#import-a-lightroom-classic-catalogue).

**Try a preset.** Rest the pointer on a Lightroom preset to preview it. Click the arrow to see which settings flowstate adapts or skips. Colour and Monochrome work without Lightroom, but colours and preset effects can differ.

**Check the shortcuts.** ⇧⌘E opens Export in flowstate. Edits save automatically in the background. Undo works while the project saves. After half a second, **Saving…** shows how many changes are waiting. Editing, Undo and Redo pause at eight changes or three seconds, whichever comes first. If you try Undo or Redo during the pause, try again when saving finishes. You can still browse and zoom. If you’re naming a snapshot or collection, the name stays in the field until you can save it. If saving fails, reconnect the drive or make space and choose **Try Again**. **Quit Without Saving** loses unsaved edits. ⌘S won’t write them to a sidecar.

## Before you rely on it

- **Back up your originals separately.** This is an early preview. Use **File → Back Up Project…** for your edits and collections.
- **Export any versions you want to keep before updating.** A backup preserves your edits, but an update can change how they look. If you update from 0.4.0 or earlier, some photos can also crop differently. [What to check](CHANGELOG.md#050---2026-12-27)
- **Check your camera and file type below.** Other Bayer and linear DNGs and more Sony ARWs can also open.
- **Check Glow at rest.** At 100%, brightness can change slightly when you let go of a slider.
- **Use short Heal strokes on stars.** A long stroke can be visible in a dense starry sky.

## Required RAW cameras

flowstate opens supported RAW files at any ISO, including when the ISO is missing. These are the settings we checked on real files. We haven’t checked every setting between them.

| Camera | ISO checked | File | Orientation |
|---|---|---|---|
| Leica Q3 | 100 to 100000 | 60 MP DNG, including centred digital zoom crops. Excludes the Q3 43 | Landscape or portrait |
| Canon EOS R6 Mark III | 100 to 12800 in RAW, 100 in C-RAW and converted DNG | Full-size RAW or C-RAW CR3, or a supported lossless DNG conversion | Landscape or portrait |
| Canon EOS 5D Mark IV | 100 and 6400 in standard RAW, 100 to 8000, 25600, 51200 and 102400 in Dual Pixel RAW, 100 in mRAW and sRAW, 1600 to 102400 in converted DNG | Full-size CR2 or a supported lossless DNG conversion. One mRAW and one sRAW opened. No multiple exposures | Landscape or portrait |
| Nikon ZR | 100 to 4000 | Lossless 14-bit NEF. Unknown lens corrections are skipped. No High Efficiency | Landscape. Portrait checked only on rotated copies |
| Sony α7 (ILCE-7) | 50 to 25600 | Compressed ARW, full frame or APS-C. Colour is provisional | Landscape or portrait |
| Sony α7 IV | 100 to 12800 lossless, 100 to 25600 uncompressed | Full-size lossless or uncompressed ARW | Landscape or portrait |
| Sony α7 IV | 100 to 2500 in 14-bit, 100 to 6400 in 12-bit | Full-size compressed ARW | Landscape or portrait |
| Ricoh GR III | 100 to 51200 | Original DNG. Excludes the GR IIIx | Landscape or portrait |
| iPhone 18 Pro | 20, 25 and 80 in ProRAW with lossless JPEG, 1250 in ProRAW with JPEG XL, 800 to 12500 in Bayer DNG | ProRAW DNG with lossless JPEG or JPEG XL compression, or Bayer DNG with lossless JPEG compression | Landscape or portrait |

### Other RAW files that open

Opening a file doesn’t mean we’ve checked every setting on that camera. Colour and exposure can be estimates. Check a few photos from your camera in Develop before you import a shoot. **Profile** also says when flowstate estimated white balance on a Canon, Fujifilm, Nikon or Sony photo. Import flags damaged colour and crop records before using the camera preview. If flowstate skips an enabled lens correction, the photo opens with a warning under **Profile**. There’s no warning if the file has no correction or the camera switched it off.

- **Nikon NEF.** More 12-bit and 14-bit files open, including lossless, uncompressed and some older compressed files. Bright blue skies look less violet, including on the ZR. For High Efficiency or High Efficiency★, choose lossless compression on the camera for future photos.
- **Canon CR2 and CR3.** More full-size RAW and C-RAW photos open, including stills from the R5, R5 C, R5 Mark II, R6 and R6 Mark II, and some reduced mRAW and sRAW CR2s. For Dual Pixel RAW, flowstate uses the main image. For a RAW burst, extract a single photo on the camera first. Check wide-angle framing and dark corners. [How Canon corrections work](docs/raw-formats.md).
- **Fujifilm X-Trans RAF.** Check fine lines and high ISO shadows at 100%. Bayer RAF files don’t open. [RAF formats and limits](docs/raf.md).

More Panasonic RW2, Olympus and OM System ORF, and Pentax PEF photos can open experimentally. Support is limited to the eight cameras in the table above. In a test of 25 previously unseen photos per format, 24 RW2, 21 ORF and 8 PEF opened. Colour is estimated and can differ from the camera JPEG. Some Olympus skies come out violet. Photos from some Panasonic compacts show dark corners, because their lens correction isn’t applied yet. A few healthy Panasonic and Olympus photos are refused as “damaged or incomplete”. The originals are fine. A fix is planned for 0.20.0. **Profile** warns if a file opens with damaged rows. [Which file variants can open](docs/raw-formats.md)

**Unreleased:** More RW2, ORF and PEF layouts open experimentally. ORF colour uses the camera matrix when present, and RW2 and ORF have fewer dark dots and green patterns. Reds under warm light can look brown on some Olympus cameras. Healthy files using Panasonic V5, including the GH5S, still do not open, and Panasonic lens correction is still manual. Check colour, corners and straight lines before export.

For large RAW files, flowstate checks the sensor size against the memory available for one photo. If the photo is too large, try a Mac with more memory or import a smaller TIFF.

On Bayer RAWs, look for fewer coloured specks in fine patterns at 100%. This step skips X-Trans, linear and reduced files. **After update** includes RAWs that could have changed, even when the original is offline.

### Other RAW notes

RAW photos follow the orientation recorded in the file, including reflections. DNGs that require a different pixel scale can’t open yet. Large uncompressed, tiled linear DNGs need enough memory to edit and export the full picture.

If a Leica Q3 file has missing, unreadable or conflicting ISO values, flowstate estimates sensitivity from noise and tells you why under **Profile**. On the Leica Q3 and Ricoh GR III, colour noise reduction changes more gradually as Auto ISO rises. At high ISO, shadows can change as you drag a slider. When you let go, Fit updates to show more of the detail you’ll see in the export. Colour and noise can differ from Lightroom.

<details>
<summary>Where 0.3.0 differed from Lightroom at high ISO</summary>

In our [0.3.0 comparisons](https://github.com/paulbalaji/flowstate/blob/v0.3.0/README.md#required-raw-cameras), all 13 photos we set aside differed from Lightroom in at least one profile or view. Monochrome exports came closest.

- **Leica Q3** · We compared 47 photos up to ISO 100000 and found that from ISO 25000, shadows tended to look greener and yellower in Colour exports and pinker while moving a slider.
- **Canon EOS R6 Mark III** · 31 full-size RAW photos up to ISO 12800. Develop and exports still tended to look a little darker.
- **Canon EOS 5D Mark IV** · Four original RAW photos up to ISO 8000. The ISO 8000 export looked slightly lighter.
- **Nikon ZR** · Of eight photos from one flight at ISO 1600 to 4000, the two at ISO 1600 and 2200 had lighter shadows in both Develop and exports.
- **Sony α7 IV** · Of 13 photos up to ISO 25600, some looked brighter in black and white exports, while two compressed RAWs at ISO 1600 and 2500 were brighter in Colour in both Develop and exports.
- **Ricoh GR III** · 46 photos up to ISO 51200. Lighter midtones often looked brighter in Develop and exports. All six photos from ISO 1600 upwards showed the same test chart.
- **iPhone 18 Pro** · No high ISO photos compared with Lightroom. Our checks up to ISO 12500 cannot tell us how closely colour or grain matches.

</details>

iPhone 18 Pro RAWs saved with JPEG XL no longer turn nearly black as they did in 0.8.1. flowstate redraws previews for all RAWs from this phone once. While the original is offline, flowstate can show a saved preview of your edits. If the saved ProRAW preview still uses the previous Colour profile, you may see only an approximation until you reconnect the original. For an unedited photo, it uses the camera thumbnail if available.

iPhone 18 Pro ProRAW photos use the phone’s tone curve and half its local brightness adjustment. Since 0.11.0, the same profile applies to edits and snapshots from before 0.10.0. Their colours change, but your adjustments stay as you set them.

On iPhone 18 Pro we have checked rear cameras, including 12 MP and 48 MP ProRAW. For Bayer DNGs, flowstate skips unreadable lens corrections and keeps the usable ones. Front camera files and colour accuracy on the newer file types remain unverified.

**Sony ARWs** use the camera’s colour fringing correction when enabled, including the shorter table found in some original α7 files. If the correction would shift a colour too far or sample beyond the sensor, flowstate skips it and keeps any usable distortion correction.

The **R6 Mark III** uses the colour fringing correction in the CR3 when the samples are complete, their distances from the centre increase and any duplicate tables agree. A neutral table leaves the colours in place.

For these files, **Develop** warns when it skips an unusable correction. **Lens Corrections → Profile** shows which corrections were applied.

**Other DNGs (experimental).** Add and Copy can open [Bayer and linear RGB DNGs](docs/raw-formats.md#dng-admission-and-evidence) even when a crop, correction or colour setting is missing or damaged. Metadata says when we haven’t checked the camera. Bright skies, colour and shadow detail can differ from the camera preview. Develop says when it had to estimate the starting image. Monochrome cameras and some compression types are still unsupported. The original α7 calibration applies to ARW only. A DNG made from that camera uses the calibration in the file.

**Other Sony ARWs (experimental).** Add and Copy can open RAW files from more Sony cameras. Develop estimates their colour. Check exposure on a few photos before editing a whole shoot. A readable preview alone does not mean the RAW can be opened.

## Choose a profile in Develop

New photos start in **Colour**. In **Basic → Profile**, point at a tile to see your photo in Monochrome or on one of twelve films. Click to keep it. V switches to Monochrome and back, keeping your film settings. With Auto Sync, V hides or restores each photo’s own film and switches photos without a film to Monochrome or back to Colour. Clicking a different tile sets the whole selection to that profile with its starting values.

**Strength** blends the film with Colour or Monochrome. **Push** increases contrast by up to two stops. Fast is already pushed. **Film Grain** starts at 25 and works alongside the Grain panel, even at zero Strength. Choosing another film resets its sliders. A preset keeps the film when the treatment matches, unless the preset brings a film of its own.

- A RAW photo can take a few seconds to open. If a saved preview matches your profile and RAW settings, you can see slider changes on it while you wait. At 100%, the preview stays enlarged until fine detail is ready. Temp and Tint wait unless you have already set them.
- **Auto** white balance measures the whole photo, even after you crop, straighten or turn it.
- The eyedropper (W) sets the Temp and Tint that make the area you click neutral. If none can, it says why and changes nothing. Undo and Redo put the eyedropper away.
- **Auto** exposure measures the area inside the crop. It aims for a mid-tone average and holds back when highlights would clip. It changes only Exposure, while Lightroom’s Auto also moves other sliders.
- **Lens Corrections** says which corrections the file carries and which are applied.
- RAW photos use As Shot or your own Temp in Kelvin and Tint. For JPEG, HEIC, PNG and TIFF photos, 6500 and 0 mean As Shot.
- JPEG and [TIFF](#export-tiffs) export use the same profile with your edits, at full size.
- New RAW photos start with **Noise Reduction → Colour** at 25 and no sharpening. The Colour slider stays visible in Detail even at zero. Reset restores these defaults. On most RAWs **Noise Reduction → Amount** works on the sensor’s own data. The first use reads the original again. Existing photos keep their settings. At the same Amount you’ll see less noise, even some colour noise with Colour at 0. Check very dark areas at high ISO. They can get darker because noise used to lift them. At Fit, let go of the slider to see Sharpening applied before the photo is reduced, as it is on export.
- **Sharpening** measures noise across the photo, even with Noise Reduction off. It adds less contrast to grainy areas and eases off near the lightest and darkest pixels of an edge. Raise **Edge mask** to sharpen only stronger edges. Film grain comes afterwards.
- Lens corrections are automatic. You can still adjust distortion and vignetting manually.
- Copy, Sync and Paste carry the profile.
- When the original is offline, Loupe, Compare and Develop can show the preview saved by Add. Grid can show saved pictures of edited photos. **Preview out of date** on Projects means the saved picture doesn’t yet show your edits. Grid and the filmstrip mark camera previews until your RAW colours are ready.

## Export TIFFs

Choose **TIFF** in **Export** to continue in another editor. You get a full-size 16-bit file with your edits and crop, and you can export a batch. Set the **Colour space** to ProPhoto RGB, Display P3 or sRGB, and a long edge if you want smaller files.

A photo that can’t be exported is listed with the reason, and the rest of the batch continues. Select both files in a RAW and JPEG pair to make the TIFF from the RAW.

## Install

You need an Apple Silicon Mac with macOS 14 or later.

1. Download `flowstate-<version>.zip` from the [latest release](https://github.com/paulbalaji/flowstate/releases/latest), open it and move flowstate to Applications.
2. Open flowstate. macOS blocks it the first time, because the app isn't notarised by Apple yet.
3. Go to **System Settings → Privacy & Security**, scroll down to **Security** and click **Open Anyway**. You only do this once per download. [Apple's guide](https://support.apple.com/en-gb/102445)

Apple can't vouch for an app that isn't notarised, so only use downloads from this repository. Each one has a SHA-256 checksum next to it.

The installed app includes a [command-line tool](docs/command-line.md) for trying edits and exporting photos. You can also [connect an AI client](docs/command-line.md#connect-an-ai-client) to one folder of photos and a separate export folder. This is off until you set it up. The client can send the previews it sees off your Mac.

### Build

To build it yourself you also need Swift 6.2 or later, the macOS SDK, Git and Python 3. These commands install [Zig 0.17.1](https://ziglang.org/download/) inside the project folder. Skip the two Python lines if you already have that version.

```sh
git clone --branch v0.18.0 https://github.com/paulbalaji/flowstate.git
cd flowstate
python3 -m venv .build/toolchain
.build/toolchain/bin/python -m pip install ziglang==0.17.1
Scripts/package.sh
open .build/flowstate.app
```

Run `Scripts/install.sh` to install or update the copy in `/Applications`.

Build the [standalone command-line tool](docs/command-line.md) with `Scripts/zig.sh cli`.

## First shoot

Choose **New Project…** and save the project. The bar at the top switches between Import, Library, Develop and Export. Drag the space between the project name and the views to move the window.

1. **Import** with ⇧⌘I. Choose **Add** to leave files in place or **Copy** to save them to another drive. You can start rating photos while Add reads their details.
2. **Cull** in Grid (G), Loupe (E) or Compare (C). Press 1 to 5 to rate, 0 to clear, P to pick, X to reject and U to unflag. Hold Shift to advance. The flag is at the top left of the photo and the stars are below it. Rejected photos are dimmed. The status bar says which photo you are on, such as **42 of 800 photos**.
3. **Develop** with D. Press R to crop, W for white balance, V for Monochrome, J for clipping, `\` for the original and Y for before and after. Click a slider’s name, then use `+` and `−` to change it. Double-click the name to reset it.
4. **Export** with ⇧⌘E. Choose JPEGs, TIFFs, original RAWs or JPEGs with RAWs. Use the filmstrip to check the crop and name of each selected photo. Press Return to export. Escape goes back. Import and Export keep unfinished choices.

### Import from a card

Cards and USB sticks start on **Copy**. Choose a drive separate from the card. Choose **Second copy…** to check a second copy against the card. From 0.10.0, the second drive can start copying while the first reads its copy back. A warning appears if flowstate cannot confirm the drives are separate.

Import shows the number and size of the selected photos, then estimates how much each folder will receive. The estimate uses file names, sizes, capture times, camera details and what Import found when it compared the card with the project. If that doesn’t settle whether a photo is already there, you see **Up to**, for example beside a copy outside the project from a camera that leaves out its serial number, or if the original has changed since flowstate last checked it. Without **Up to** the number is still an estimate, because only Copy reads every file to the end. Copy checks every selected original, even files flowstate cannot open. It skips identical copies and adds a number when names clash, keeping RAW, JPEG and XMP files together.

If an original goes missing, use **Copy** to restore it from the card to its old folder. Your edits stay with the photo.

You can rate and edit the first photo while **Copy** continues. From 0.16.0, Grid can show a RAW’s camera preview before flowstate opens the full image. Once the files are copied, checked and added, you can export, import again or quit. Copy finishes sooner, but the last full preview arrives later than in 0.15.0. The status line counts the RAWs left to read. Background RAW checks wait up to ten seconds for a pause in editing. If you quit, open another project or disconnect the drive, it goes on when you’re back. If a RAW can’t be read, the report names it, its thumbnail keeps a warning and the photo keeps its rating. If you closed the report, click the warning in the status line for the names. Each photo waits for its selected files, including any matching JPEG and XMP, to pass their checks in both folders if you chose a second copy. Leave the card connected until copying finishes. If you stop early, the report lists checked copies still waiting to join the project. Copy again to finish. If only one file of a pair reached the project, choose its folder again to keep the pair together. If the folder is missing or the filename is taken, the other file can appear as a separate photo. The ratings and edits you made stay with the photos already in the project. Grid selects the first new photo when it arrives unless you already selected several photos, changed your selection, scrolled or started working elsewhere, including in Export. After the first two photos, **Copy** can open two RAWs at once from the internal drive on Macs with 16 GB to less than 24 GB of memory. The second reader pauses when you start an edit and waits a second after you finish. With 24 GB, Copy can open up to three at once, and with 36 GB or more up to four. From 0.16.0, that’s for the camera previews. The full RAWs open after Copy, one at a time or two with at least 24 GB. Photos still appear in import order.

Switching back to a folder restores **Add** unless you chose Copy for folders. From 0.10.0, you can rate the first photo right away. Add checks the original while reading the dates of later photos. In **Capture time**, new photos stay at the end in import order so earlier shots don’t move the one you’re looking at. Choose **Capture time** again to sort them in, or switch collections. If Add stops, photos you rated or edited keep their place. Reconnect the drive or reopen the project to finish.

### Check focus and compare photos

In Grid and the filmstrip, press to select a photo, ⌘-click to add or remove one and ⇧-click to select a range. Press on one of several selected photos to drag them together into a collection. Release without dragging to select just that photo.

Sort by import order, capture time or highest rating. Filter by rating, camera, lens, exposure or time. Press ⌘N in Library to make a collection from the selection, or save the search as a smart collection.

In Loupe or Develop, choose **Fit**, **100%** or **200%**. At Fit, pause after dragging to see the detail in a tight crop. From 0.8.0, uncropped high ISO RAWs can appear sooner in Develop while finer detail fades in. With clipping warnings or Reduce Motion on, the opening preview stays until the finer detail is ready. At 100%, one photo pixel fills one screen pixel, including on Retina. As you step through photos at 100% or 200% in Loupe, flowstate can prepare the next two photos on Macs with at least 16 GB of memory. Click to zoom in on a detail, then drag to pan. From 0.8.0, on Macs with at least 16 GB of memory, nearby detail appears faster as you pan at 100% after an edit, including a gradient. With 24 GB or more, this can extend across the photo and work with Brush and Subject masks too. Z or Space switches between the last two sizes. The same area stays in view when you step through photos or switch between Loupe and Develop. Reconnect offline originals to check focus.

In Develop, press **N** or choose **View → Close-up** to replace the Navigator with a **100% close-up**. It starts at the recorded focus area when available, otherwise at the centre. Click the photo at Fit to check a spot, then use the arrows to check the same spot in other photos. The close-up follows the slider as you drag, including on JPEGs. Edits that need the whole photo can take longer to appear. Press **Z** to zoom in on that spot. Double-click at Fit to follow focus again. Press **N** or **Esc** to return to the Navigator.

In Compare and Develop, the first zoom to **100%** can start at the single focus area recorded in a Canon EOS CR2 or CR3. This works on an upright, uncropped original once its camera details are ready. Click the photo to choose your own spot.

At 100% or 200% in Develop, wait for the photo to sharpen before dragging Noise Reduction, Colour Noise, Sharpening, Grain or Texture. On a RAW with light edits you can judge the result as you drag. You can also judge Exposure, colour, Texture and Sharpness in linear and radial gradients as you drag. With Brush, Subject or edits that need the whole photo, let go to check the fine detail.

From 0.8.0, on Macs with at least 16 GB of memory, Add can read several photos at once from the internal drive. From 0.10.0, this also works when you select photos already in the project along with new ones. Photos keep their import order. Grid can check several JPEGs at once before showing their thumbnails. Add saves larger previews in the background. Grid reuses a finished picture when the edits match. On Macs with at least 16 GB of memory, Grid can open several RAWs at once after you pause scrolling. From 16 GB up to 24 GB, Grid and Try wait until you finish editing before starting a second read. With the original connected, Develop and Grid can also reuse a smaller RAW preview after you change the edits. Together these extra previews use up to 5 GB or 10% of free space on your Mac, whichever is smaller. The oldest go first. Zooming to 100% and exporting still use the original.

Loupe prepares the next two photos and one behind as you browse. On an unedited RAW, **Camera preview** means you’re seeing the camera’s colours. At 100%, Loupe uses that preview only if it covers the full photo. Wait for **Loading 100%** to clear before judging focus.

**Bursts.** Click **Stack** after import or choose **Photo → Stack Bursts** for the selection, or the current view with one photo selected. flowstate suggests three or more shots from one camera in the same folder, at most 0.35 seconds apart. It needs fractions of a second in the capture times. If you import more frames of a burst later, even from the same card to another folder, it offers to add them to the stack you have, behind the photo on top. After Stop, it waits for the next import and then offers the whole burst. For photos you added before 0.6.0, slow bursts or missing times, select the originals and press ⌘G. Nothing folds away until you ask.

The badge counts shots. In Grid it’s at the lower left of the tile. In Loupe it’s at the upper right of the photo. Click it to open or close the stack. A matching RAW and JPEG count once, with the RAW first. Press S to see all the files or close the stack, ⇧S to put a shot on top and ⇧⌘G to unstack. A closed stack selects just the top photo, including for export, Sync and Try. **Show in Library** opens the stack when the photo is inside one. Filters and collections show matching photos separately when only part of a stack matches. Statistics count all matching photos. Virtual copies stay separate.

Select one closed stack and press C to compare its shots. Use the arrows to outline your favourite. ⌘Return picks that photo, moves it to the top and rejects the other unmarked shots, including those off screen. It leaves other picks and rated shots alone. ⌘Z undoes the whole choice.

To collect favourites across folders, right-click a collection and choose **Set as Target Collection (B)**. Press B to add the selection in Grid or the current photo in Loupe and Develop. The target symbol stays beside that collection when you reopen the project on this Mac. Pressing B again leaves existing members alone.

Press **C** in Library to compare up to six selected photos. With one selected, you’ll see its neighbour too. During Add you can compare photos that have finished loading.

- Left and Right step through candidates. Return swaps the active candidate with the first photo.
- Up and Down move the highlight. Stars and flags apply only to the highlighted photo.
- Z or Space switches between Fit and 100%. Wait for the loading label to clear before judging focus.
- Drag or press Shift with an arrow key to pan together. Press K to move one photo, then K again to keep that offset as you pan together. G returns to Grid.

If two cameras disagree on the time, right-click selected photos and choose **Adjust Capture Time…**. The correction stays in the project and travels with exported JPEGs and TIFFs. From 0.11.0, RAW copies carry the time you corrected too. Your originals don’t change.

### Use the keyboard

Press Return to rename the selected mask and start typing straight away. Press Return again to save or Esc to cancel. Switching masks, changing photos and returning to Library also save the name.

If an error interrupts your typing, press ⌘C to copy the message or Esc to close it. The field keeps your selection and any letter you’re composing. You can keep typing or use Backspace straight away.

If a background save fails, finish the drag. Your change stays on screen, including on the other photos in Auto Sync. Reconnect the drive or make space, then press Return for **Try Again**. If you confirmed **Create** for a new project, it opens once the current project is saved. Esc leaves the message open. **Quit Without Saving** loses all unsaved changes.

On the photo or in the grid, Tab hides the side panels and Shift-Tab hides all panels, as in Lightroom Classic. Press again to bring them back. Click a slider’s name, then use Tab and Shift-Tab to move between sliders. Tab after the last slider returns to the photo. To reach every control without a mouse, press Control-F7 to turn on **Keyboard navigation** in macOS. Tab then always moves between controls.

Use the arrow keys on a focused slider, with Shift for larger steps or Option for fine adjustments. Press Esc or ⌘Z to cancel a drag on a slider, the tone curve or a colour wheel. After a drag or a change of photo, Left and Right move between photos again. Space opens Loupe or toggles zoom, even on a focused slider.

On first start, choose an appearance below the sample photo. Change it later in **View → Appearance** or **Settings**. **Dark** is the default. **Islands** keeps the panels separate on even grey at every zoom. **Shell** puts the controls on one light, translucent frame. A soft, black and white copy of the photo continues behind it when you zoom in. In **Glow** the photo lights the panels. Each part of a panel takes its light and colour from the part of the photo nearest to it. In Import the light of the selected photos mixes. In all four appearances, the Navigator outlines the area in view when you zoom in to develop a photo. In Grid, Compare, Export and the filmstrip, the current photo has a light grey rim in Dark and Islands, a frosted rim in Shell and a rim tinted by the photo in Glow. Dialogues and popovers use the same appearance. The choice stays on this Mac and leaves photos and exports alone.

F shows the photo full view and F6 to F8 toggle the filmstrip, left and right panels. Option-Tab and Option-Shift-Tab hide panels from anywhere except a text field. Right-click the photo in Loupe or Develop to change the **Background Colour** from Darker Grey. VoiceOver can adjust sliders, colour wheels and tone curves. See the [full shortcut list](docs/lightroom-coverage.md#mac-shortcuts).

### Crop and straighten

Press **R** in Develop. Drag an edge or a corner to resize the frame. Unlock the aspect ratio to crop freely, or hold Shift to reverse the lock for one drag. Press X to swap orientation.

Drag inside the frame to move the photo or outside to turn it. To straighten, click the level or hold ⌘, then draw along the horizon. Use **Angle** for fine adjustments. Double-click to bring back the whole photo.

Return applies the crop and Escape cancels it. Moving to another photo or tool, or quitting, keeps the crop. Export, Copy and Sync use the crop on screen. Crops and angles imported from Lightroom open in the same tool.

### Heal, masks, Glow and Transform

Press ⇧W for **Masks**. At Fit, drag straight away to draw the first linear gradient. Press M for a linear gradient or ⇧M for a radial one. Choose **Subject** to select the foreground on this Mac.

Point at a thumbnail above the sliders to see the mask’s name and the area it covers. Click to select it. With more than six masks, use the arrows to move one at a time or hold to keep going. In short windows the histogram starts folded and the thumbnails stay in view as you scroll. The eye beside the name switches the effect off and on. Use **+** for a new mask. Use **Add**, **Subtract** or **Intersect** to change the area of the current one.

On a RAW photo, Exposure in a mask adds to Exposure in Basic before highlights roll off. On JPEG, HEIC, PNG and TIFF photos, lowering Exposure in either place deepens mid-tones and keeps more colour in bright skies. Small changes leave white clouds bright. Pull the slider further to darken them too. O shows the overlay, ↑ and ↓ move between masks and their parts. Drag a thumbnail or press ⌥↑ or ⌥↓ to change the order. Delete removes the selected part. Sync and Paste leave the destination’s masks alone if the source includes Subject.

**Limit to** narrows the selected mask. For bright clouds above trees, draw a gradient and choose **Brightness**. Raise **From** until the trees drop out. Lower **To** to leave the brightest spots alone.

For **Colour**, click or drag across the photo to sample up to five colours. You can also move the sample point with the arrow keys and press Return. Shift takes bigger steps. Click a swatch to remove it. **Width** sets how close a match has to be. **Off** removes the limit and keeps the mask. Exposure and white balance leave the selection in place.

Choose **Brush** to paint. Adjust Size with `[` and `]`, or hold Shift with those keys to change Feather. Flow sets how much a stroke adds. Turn on Follow edges for a clear boundary such as a skyline. On a RAW photo the brush follows the original edges, even after noise reduction or Heal. Hold Option to erase from the selected brush. Esc discards the current stroke and Undo removes one finished stroke at a time.

Open **Transform** in Develop to straighten a building. Try **Auto** first. If it cannot find clear lines, the photo stays as it was. Choose **Guides** to draw along two to four edges that should be vertical or horizontal. Use **Vertical** and **Horizontal** to fine-tune the result. The crop trims empty corners automatically. Lightroom corrections with a saved result come across when selected. You can reset them in Transform.

When importing Lightroom presets and catalogue edits, flowstate skips Vertical, Horizontal and Aspect. It reads Rotate and offsets in the original photo’s orientation, including mirrored photos. If only the cropped area fits, a catalogue import keeps the framing as a crop. Classic can leave out edges that touch the outside of the photo. flowstate restores them. The import summary names settings that would leave empty corners. flowstate checks Rotate, Scale and offsets together with each photo’s existing edits. Presets, **Try**, **Paste**, **Previous**, **Sync** and **Auto Sync** name the settings left out to avoid zooming in, with up to three filenames and a count of any others. Scale below 100 works when all four corners of the crop fit. When the original is available, a catalogue turn is applied relative to the file’s orientation.

With **Auto Sync** on, ⌘[ and ⌘] turn each selected photo from its own orientation, inside or outside **Crop**. If a turn would zoom in to fill the corners, the photo keeps its turn and crop. **Try** and applying the same preset directly use the same check.

Press **Q** for **Heal**. Click a spot to choose a source automatically or drag to paint. Move either circle to refine the repair. Clone copies the source directly. Use **Show Spots** to find dust, **[** and **]** to resize, **H** to hide markers, and Delete to remove the selected repair. Escape stops a drag. Press Return, **Q** or Escape again to close Heal. Each repair must fit inside 1% of the photo. Copy and Sync leave Heal unchecked by default.

Use **+** beside **Glow** to add Diffusion, Bloom, Halation, Motion or Streak. Combine all five if you like, click the eye to compare each one, or double-click its name to reset it. Motion and Streak also have Direction.

### Share Develop settings

In Develop, **Previous** (⌥⌘V) applies the previous photo’s settings to the current photo, even with several selected. Copy with ⇧⌘C, paste with ⇧⌘V or sync the selection with ⇧⌘S. You choose which settings to include and can save that list as a subset. Copy and Sync start with the changes on this photo except Heal, masks, crop and 90° turns. Choosing Heal or Masks adds new repairs or masks once and keeps existing ones. Auto Sync leaves repairs alone. **Modified** restores that selection. White Balance only transfers between RAW photos or between finished pictures.

**Auto Sync** applies each change to the selection and switches off when you leave Develop. The switch takes effect when you finish a drag or save a crop. Changing collections keeps the crop’s selection. Choosing photos yourself changes it. Temp and Tint move separately. If the other RAW’s As Shot balance is still unknown, that adjustment is skipped. Choosing White Balance in Copy or Sync transfers both values. A glow slider moves only the same glow on each photo, or adds that glow where there is none. Adding or deleting a glow does the same on all of them. Presets, Paste, Sync and Auto Sync skip offline photos and tell you how many they skipped.

With Auto Sync on, each photo keeps its own mask parts. Adding a part puts it last on each matching mask. **Subtract** takes it out of that photo’s selection and **Intersect** keeps only the overlap. Moving or deleting a part affects just that part. Older imports numbered masks from the start of each preset, so they sync only while the masks still match.

Auto Sync changes **From**, **To** or **Width** only on masks using the same kind of limit. The first colour you pick also switches matching masks to **Colour**. A mask already on **Colour** keeps its samples and **Width** and adds the new sample if there’s room. Removing one takes out the same colour, leaving at least one sample on the other photos. Choose **Off** to remove the limit on all matching masks. The status bar names photos that skipped a limit.

**Match Total Exposures** (⌥⇧⌘M) evens out a sequence using shutter speed, aperture and ISO. It skips photos with missing data or whose Exposure would pass ±5, and cannot account for changing light. One Undo restores the whole batch.

### Choose grain

Open **Grain** in Develop and choose **Type**. Try Standard, Speckled or Coarse for neutral grain. Night Colour adds flecks of colour that turn grey in Monochrome.

If Amount is zero, choosing any type except Standard sets it to 25. One Undo takes both changes back. Double-click **Type** to return to Standard and keep Amount, Size and Roughness. Lightroom presets that include grain use Standard.

### Name, size and post-process exports

**Export** (⇧⌘E) uses the current Library selection. In Develop and Loupe, moving between selected photos with ←, → or ⇧P keeps the selection. Marks in Develop and Loupe apply to the current photo. Back in Grid they apply to the whole selection. Click a photo in Library or Develop to select just that one.

An eye marks the current proof and each photo shows its export result. A skip symbol covers a photo if all its files were skipped. **JPEG only** or **RAW only** means that **JPEG + RAW** exported one of the two files. Point at the photo to see why. In Export, use ← and → to check the photos and Tab to reach the settings. **Remove from export** deselects the photo in Library too. Press ⌘Z to bring it back before leaving Export. In a text field, ⌘Z and ⇧⌘Z only undo and redo typing.

A stalled read in Develop lets exports from other drives continue when memory allows. Export can write new files while another drive sleeps. A matching filename can still make it wait. Before replacing a file, flowstate checks every project folder to protect your originals.

When you export a RAW and its virtual copies together as JPEGs or TIFFs, consecutive copies saved as new files can share one read of the RAW if Noise Reduction matches and none has brush strokes.

Export can work on up to three photos at once. It checks how much memory each photo needs, so one large photo needn’t slow down the whole batch. Replacements run one at a time. You can keep scrolling through the filmstrip while a batch exports. When you return to Grid after an edit, missing thumbnails start filling in straight away.

For your first export, flowstate suggests **Exports** beside the project if it can write there. Choose **Change…** for another folder. The folder is created only when you click **Export**. Later exports reuse your last settings and folder if available. Save export settings as a preset. If a name is taken, skip the file, add a number or confirm replacement. Replace protects moved originals, including RAWs with a corrected clock and DNGs with supported metadata changes. If a RAW doesn’t match a project photo or a previous export, Replace leaves it alone. Choose **Number** to keep both files. It checks linked originals again even if the target folder moved after confirmation. For other files, Replace moves the previous file to the Trash or keeps a numbered copy beside the new file. A completed export offers **Show in Finder** on the status line. Open Export to check progress or stop the job. Click a failure on the status line to see the report and retry failed files. The report is available in full view too. Leaving the report dismisses it.

Under Metadata, click Credit to set the photographer, copyright and keywords for a selection. JPEGs and TIFFs include them by default if a selected photo has a credit or copyright.

- **File → Export Again** (⌥⇧⌘E) exports the current selection with the previous folder and settings. The menu shows the count for multiple photos. It keeps your unfinished choices in Export. Replace still asks before overwriting. If there’s no previous folder or it’s unavailable, Export opens so you can choose one.
- Develop, previews and exports use the same profiles. Exports render from the original, so highlights and colour can differ from the preview.
- Set a prefix and starting number, or keep the original names. By default, existing files are skipped.
- Set the long edge. Smaller photos are not enlarged. With **Grain** on, a tight crop can grow to fit the requested size within the original frame. Full size keeps the crop’s own dimensions. Grain looks finer in smaller exports and stays the same size and strength when you crop at a fixed output size.
- Set a size limit in KB. The app lowers quality to as little as 10% to fit. If that is not enough, the photo fails and its dimensions stay the same.
- JPEGs are sRGB. JPEGs and TIFFs leave out location, camera details and Develop settings. They include the capture time shown in Library, including any correction. If the time is unknown, it stays blank.
- From 0.11.0, **Original RAW** and **JPEG + RAW** put the time shown in Library in the RAW copy, even after you change or reset a correction. Each virtual copy carries its own time. Location and embedded edits stay in the file. If the capture time has been removed from the file or flowstate can’t verify the change, it exports an exact copy and names the photo in the summary. If the time already matches, the copy is identical to the original.
- JPEGs put transparent areas on white and keep full colour resolution even with a file size limit. New exports start at 80%. Saved settings and presets keep their quality. Double-click the slider to reset it. Try 70% for smaller files or 92% for fine detail. At 100%, flowstate still uses the Mac’s highest JPEG quality.
- When a RAW and JPEG pair makes one JPEG, Export uses the camera JPEG unless only the RAW has edits. Turning Colour Noise down from 25 to 0 changes a RAW. Hidden effects and settings that leave the picture unchanged don’t count. If you edited both, the filename line says “JPEG (RAW edits skipped)”. Export and Export Again count the photos this affects. Choose Show in Library in the results to find them. Export each file separately to keep both edits. If the camera or capture time differs or is missing from either file, both files become JPEGs. The line below the preview shows the source and filename, including any number added to keep an existing file.
- In **After export**, show the new JPEGs or TIFFs in Finder or open them together in an app you choose. Check its save settings first. It may change those files.

Export counts existing files before you start. Beside the number of files it says roughly how large they will be and how much space is free on the drive. RAW copies have exact sizes. A JPEG’s size depends on the picture, so the estimate gets closer as you browse the photos. If they might not fit, flowstate asks once before it starts. If an export fails, the report opens automatically unless you’re busy editing or answering a dialogue. After **Show in Library**, click **Export incomplete** to return to the report. The summary groups missing files by reason. **Try Again** keeps their names and settings and leaves completed files alone. If you removed a photo and another took its place, flowstate skips the replacement. If you edited either file in a pair since the export failed, flowstate checks again which one to use. **Show in Library** selects the affected photos so you can locate missing originals or change the export settings. Quitting during an export or a copy asks first.

### Keep another edit

Press ⌘' to make a virtual copy. It shares the original file and has its own edits. In Develop, press ⌘N to save a named snapshot. Choose it in Snapshots to apply it, then use ⌘Z to go back. Removing a photo from the project also removes its copies, snapshots and export records. The original file stays in place. Undo restores everything you removed.

### Merge a panorama

Select 2 to 32 overlapping RAWs from one camera and choose **Photo → Merge to Panorama…**, or right-click the selection. The photos can be one row or several, in any order. While flowstate reads the originals, it shows a first look if the previews it has saved are enough for one. Check the finished preview, then click **Merge**. Windows or tiles that all look the same can join in the wrong place.

The panorama is one DNG next to the first photo, named after it with `-Panorama`, and joins the same project. White balance and highlights stay adjustable as in any RAW. It starts without the edits of its photos, but photos you turned by 90° say which way is up. It keeps the capture time that Library shows for the first photo, and of the camera settings only those that all its photos share. The originals don’t change. Undo never deletes the file.

After the merge, the status line names up to three photos that added nothing and counts any others. If a photo doesn’t fit the others, or the result would be too large for this Mac, flowstate names the reason before it merges anything. If you selected two panoramas at once, it says which photos belong together. Every photo needs something in its overlap to match, so a photo of nothing but clear sky can’t join. JPEGs and ProRAW photos can’t be joined, and panoramas in the selection stay out. Turn the camera without moving it: branches, railings and other things close by can break where two photos meet if you stepped to the side. Hold it level too, or a long horizon can bow.

### Lay two photos over each other

Select two photos, or a few to choose from, and choose **Photo → Merge to Double Exposure…**, or right-click the selection. The current photo gives the frame. The first other selected photo in Library order lies over it. Set how much each one counts with the slider, from 90 to 10 to the reverse. Drag the second photo to move it, scroll or pinch to size it, and double-click to fill the frame again. Every pair keeps its place until you close the window.

Choose between two kinds. **Double Exposure** adds the light of both photos, so bright parts win. **Sandwich** works like two negatives in one enlarger: light multiplies, so dark parts stay. It starts about as bright as the double exposure of the same two. Beyond the edge of a small second photo the first one goes on.

| Key | |
| --- | --- |
| **←** **→** | Another photo over the same frame |
| **X** | Swap the two photos |
| **Return** | Merge |
| **Esc** | Close and write nothing |

The two photos may come from different cameras, and each can be a RAW, JPEG, HEIC or TIFF. Only a RAW still has the light as the camera saw it. Any other photo, and an iPhone’s ProRAW, gives back the light it was developed from as closely as its picture allows, and burnt-out parts count half as much again as white, so that they stay bright. The result is one DNG next to the photo that gives the frame, named after both, such as `Couple-Cove.dng`, and joins the same project. It has the size and capture time of the frame photo and starts without edits. Edits of the two photos don’t count, but photos you turned by 90° stay turned. If the result would be too large for this Mac to open, the window says so before you merge. Colour noise is reduced in each photo by the usual amount before they mix, so **Colour Noise** starts at 0 in the result. The originals don’t change.

**Photo → Edit Double Exposure…**, or **Edit Sandwich…**, opens the window again with the kind, amounts and place you left. **Update** writes a new DNG next to the one you have, such as `Couple-Cove-2.dng`, and moves the photo there with your edits, virtual copies and snapshots. If the frame changes from wide to upright, a crop keeps its shape and everything else its place in the frame. The earlier file goes to the Trash once the new one is on the drive and saved in the project. If another project wrote it, another app has changed it or a link leads to it, it stays in the folder and the status line says so. The next export is named after the new file. Undo doesn’t take Update back, but you can open the window and change it again. Both photos have to be in the project.

### Find the edit behind an export

Open the project you exported from. Drop a JPEG or TIFF on the window or choose **File → Find Exported Edit…**. A single exact match opens in Develop and shows the export date, even after a rename. If several edits match, flowstate selects the one with the same filename first.

If the edit has changed, compare the export on the left with the current edit on the right. Choose **Save Snapshot** to keep the exported edit or **Create Virtual Copy** to work on it separately. Neither replaces the current edit. Apply a saved snapshot from **Snapshots** in Develop.

Resized, recompressed or slightly cropped pictures can give several possible matches. Click a thumbnail or use the arrow keys to compare each one with your file. Press Return to open the selected photo or Escape to close. Older exports without a record can only suggest an original by picture, with no export date or saved edit. The search stays on your Mac and never changes the file.

## Projects and backups

On first start choose **New Project…** or drop photos, a folder or a card anywhere in the window. Choose a name and a folder. Press Return to review the photos you dropped in Import. If somebody gave you a project, choose **Open Project…** (⌘O) instead.

If you added photos without naming a project in an earlier version, look for **Photos.flowstate** in `~/Pictures/flowstate`. **Photos Backup.flowstate** is beside it. If the name is taken, flowstate uses **Photos 2**, **Photos 3** and so on.

If the move takes a moment, flowstate shows a message while it makes the backup. A project you open from Finder waits for the move to finish.

If the earlier file is read-only, flowstate leaves it in place. Work in **Photos.flowstate** from then on. If the move stops partway through, open flowstate again to finish it.

Before updating an older project, flowstate saves a dated backup beside it, such as **Shoot before v12 …**. To go back to the version you used before, open a copy of that backup. It won’t include later edits. If a project needs a newer version, update flowstate to open it.

0.18.0 uses rendering version 12. Raising **Shadows** lifts dark foregrounds and keeps more contrast in backlit subjects. **After update** lists photos and virtual copies where Shadows can rise above zero, including masks.

The unreleased format changes use rendering version 13. **After update** lists every ORF and RW2, even when the original is offline. An older build cannot open a project after this update.

0.17.0 uses rendering version 11. **Saturation** keeps skin closer to its original colour in warm light. Photos you’ve already adjusted can look a little different when you open the project. Your slider values stay the same. **After update** lists every DNG and Sony ARW. Without the originals, a project can’t tell which DNGs mark dead pixels or which ARWs need the revised lens correction. It also lists photos with sharpening or Saturation changes and RAWs other than RAF with Noise Reduction, an ISO above 400 or no recorded ISO. Active masks and snapshots count too. Each virtual copy counts separately.

0.13.0, 0.14.0 and 0.15.0 all use rendering version 9. 0.16.0 uses version 10, because clipped highlights get their colour back. Your saved adjustments stay the same. When updating from before 0.16.0, **After update** also lists every RAW except RAF, including offline photos. Some won’t look different. The project can’t always tell which files have a Bayer pattern without opening the originals. [Changes in earlier versions](https://flowstate.rocks/blog/0-11-0/#different)

If the update is interrupted, flowstate reuses the backup only if the project still matches it. The notice returns until you dismiss it. If the notice itself is damaged, the project opens without it. The review follows moved originals and keeps the remaining photos if you remove one. **Show backup in Finder** selects the backup. **Done** or Esc keeps your current view. **Show photos** opens **After update** in the grid. It lists photos that may look different after the update, such as RAW photos with a Follow edges stroke and colour noise reduction or Heal. If you update from 0.4.0 or earlier, that includes photos whose Transform or Distortion used to leave empty edges.

iPhone ProRAW photos and snapshots that used the previous Colour profile can also look different. To see the old colours, open a copy of the backup in your previous version of flowstate.

**Check RAW support** lists RAW photos that may no longer open, based on their camera and file type. These lists last until you close the project or quit flowstate. For offline and unsupported RAW photos, flowstate shows a saved preview with a warning when it can. If an iPhone ProRAW preview still uses the previous Colour profile, you may see only an approximation until the original is back. For an offline JPEG with brush strokes, Loupe can also show the smaller saved picture from Grid. Reconnect the originals to finish updating Temp and Tint. You can still rate, flag and tag a photo that can’t be displayed.

flowstate reopens your last project. If it can’t, you’ll see Projects instead. Click its name at the top left or press ⇧⌘O to see every project as one picture of up to nine of its photos. They are spread over the days of the shoot, and photos that look nearly the same appear once. Picks come first, then photos with the most stars, and rejects stay out. Click a project to open it, use the arrow keys and Return, or type the start of any word in its name. Rest the pointer on a project to see its file path. After you open it in 0.9.0, more of its photos take turns in the picture unless Reduce Motion or Low Power Mode is on. Esc takes you back. During import, export or backup, you can look at the list from Library or Develop but can’t switch projects. Leave the progress or results view in Export before opening Projects.

**New Project…** (⌥⌘N) makes a new `.flowstate` project and **Open Other…** (⌘O) adds one that isn’t on the list. Right-click a project to show it in Finder, back it up or take it off the list. The file stays where it is, and ⌘Z brings the project back until you leave the screen. The list and its pictures stay on this Mac. If a project’s drive isn’t connected, you still see its picture and the name of the drive. Another drive with the same name isn’t taken for it. On FAT and exFAT drives flowstate can’t tell if another project was put in its place under the same name. If you copied a project to a new drive, add it with **Open Other…**.

The project saves your edits as you work. If something else changes the file, saving stops until you reopen it. Your originals stay intact. A panorama or double exposure is saved as a new DNG beside the originals.

Reopening a project on this Mac brings back your photo, folder or collection, filters, sort order and place in the grid. Develop reopens only on the same photo or virtual copy. If it’s gone or hidden, you return to the grid at a nearby photo. Click **Filtered** to clear a search or filter. Restored backups start in the grid.

**File → Back Up Project…** saves edits, ratings and collections, **not your photographs**. **File → Restore Project…** opens a backup as a new project. Opening the backup with ⌘O edits the backup itself. Close a project before moving its file. **Export Project Metadata** writes every photo’s details, even those hidden by filters, and cannot be restored. Keep both files private. They contain file paths and can include camera serial numbers.

### Import another photographer’s card

From 0.6.0, open the project and click **Import photos…** when you insert the card. Import starts on the photos and loads the visible previews first so you can scroll through a large card while it reads. Under **Photographer**, click whoever took them or press Tab and use ↑ and ↓. With Keyboard navigation on, press Tab to reach a name and Space to choose it. The list has everyone in the project, whoever imported last first. If only one person has used this camera in the project, they come first and it says so. Click **Someone new…** to type a name. **From the photo** uses the artist in each photo. In a project without names there is only the field to type in. Click a folder to choose it, or use **Choose files or folders…** and press ⇧⌘G to type a path. Under **Destination**, check the destination, selection size and free space before you click **Import**. If the copies don’t fit, Import says how much space is missing and doesn’t start. Photos already in the folder don’t count. If a photo is already in another folder in the project, Import leaves it unticked and shows which folder it’s in. Tick it if you want it in the new folder too. Afterwards flowstate says how many photos it copied and checked, and what it didn’t copy: photos that are already somewhere else, unselected ones, and videos and other files it can’t import.

A RAW and JPEG with the same name in one folder share a tile and a tick in Import, even if the capitalisation differs. A third file with the same name keeps all three separate. They count as one photo and two files whenever both take part, including in Picked, Try and Export. Select only one and it counts as one photo. If the project has only one, the pair stays ticked. **Add** adds the missing file. **Copy** checks both files at each destination. You can still edit each file separately in Library.

You can use the same card again for another folder. Photos already in the project start without a tick. A stack below each picture names the project. The current photo has a white outline if ticked, or a thin grey outline if left out. Hold the pointer over it to see the file path. Shift-click to copy the last tick or empty square across a range. Click **Select them** to copy them to the new folder as well. From 0.16.0, a photo whose drive isn’t connected is marked **Offline** and starts without a tick too. Tick it to get a copy you can edit now, as a new photo in the project. Many cameras leave out their serial number. Before it unticks a photo, flowstate then compares the first megabyte, the end and two places between with the original. If the drive is away, or a photo doesn’t say when or with which camera it was taken, it reads the whole file on the card. That takes a while with a full card. If any of it differs, the photo stays ticked, unless it’s a DNG and only its metadata has changed. So does a photo with an XMP file on the card while its drive is away. If you copy that one, the project has it twice. A photo stays ticked if its original is gone from a connected drive, if its original or XMP file there has changed, or if flowstate hasn’t checked the original yet. TIFF and PNG files always start with a tick, because an edited one can look the same from the outside. Import still compares contents, so it doesn’t copy identical files twice. If you choose a second copy, photos that the project already has are only copied to the drive that lacks them. Offline ones wait until you tick them. Shift-click ticks or unticks every photo from the last one you clicked. With every photo ticked, click **Select none** to untick them all. Returning to this project from Projects or reopening the window keeps the source, ticks, photographer and destination. Choosing another source starts a new selection.

A new photographer starts in the last folder you copied to and gets a subfolder there. Choose a different folder or untick **Create photographer subfolder** to copy directly into the chosen folder. Your choice stays when you correct the name. The project remembers it for each photographer after a successful copy. If you stop a copy, flowstate says how many finished copies aren’t in the project yet. Import again to add them without copying them twice. flowstate checks them first and counts as it goes. If the drive can’t be verified, choose the destination again.

### Track a shoot folder

From 0.6.0, tick **Track this folder** when adding one local folder in place. If you stop or quit before every photo is added, the rest wait for your review. For cards and USB sticks, use **File → Track Folder…** instead. Click **Review new photos** in Library, check the selection and click **Import**. A photo that is already in the project isn’t offered, even from another folder. Photos you removed stay out too. To bring it back, use **Import…**. After a drive reconnects, the review appears only if there are new photos. The batch appears once every photo has been read. If you stop before then, Add leaves all of them in the list, while Copy keeps the photos it has finished. One Undo removes the reviewed batch from the project and leaves every file in place, including any copies. Right-click the folder and choose **Stop Tracking** to stop checking it.

Browse by folder under **Folders** in the Library, even when a drive is offline. Choose **File → Track Folder…** to watch a folder and its subfolders. New photos wait for your review before import. Finish copying before you import them. Hidden files, links and photos stored only in the cloud are skipped.

### Locate a moved original

You can keep editing and exporting a supported DNG after another app saves metadata. flowstate checks that the picture, colour, crop and orientation still match. It keeps your edits, virtual copies and any changes to the capture time, and rebuilds previews from the RAW. It ignores edits saved by Lightroom. For photos added before this update, let flowstate verify the unchanged original first.

If a drive takes a few seconds to answer, Export, Add, Locate Original and Try tell you which drive they’re waiting for. They carry on when it answers. You can still work on photos on other drives.

Browse offline photos from saved previews. If a drive goes away during an edit, the project keeps the edit. Reconnect the original to see the result, edit again or export. When only an older preview is left, it is marked **Preview out of date**. The **Unavailable** filter shows files that are missing, changed or unreadable. Right-click one and choose **Locate Original…**, or select several and choose **File → Find Originals…**. The search compares file contents, so names can change. If Add stops, photos you rated or edited show **Import unfinished**. Reconnect the drive to finish adding them. If you moved a photo before Add finished reading it, confirm the match by name, size and capture time. Without a capture time, the file’s modification time must match. Your edits stay attached.

Add doesn’t apply Lightroom edits from XMP files or from XMP saved inside a RAW. If flowstate cannot verify that the picture is unchanged after another app updates its metadata, export stops for that photo. Restore the original from a backup, or import the changed file under a new name. To keep your flowstate edits, select the old photo, copy the settings you want with ⇧⌘C, then select the new photo and paste with ⇧⌘V.

## Preview a preset

Rest the pointer on a preset, profile or grain type in Develop. The photo and Navigator show the change. Move away to go back or click to apply it. In the preset list, use ↑ and ↓ to preview, Return to apply and Escape to go back.

Even with Auto Sync on, only the active photo previews the change. Copy, export and History use the settings you’ve applied.

### Try a preset on the selection

From 0.6.0, select photos in Library and click **Try**. In Develop, select more than one photo and click **Try** beside a preset. The Grid shows just those photos. Rest the pointer on a preset or use ↑ and ↓ to see it on all of them, then click it or press Return to keep it in view. **Current** shows your saved edits. A RAW can take a few seconds the first time a preset changes its exposure or colour. From 0.7.0, Try opens the rows you can see in full first. Within those rows it favours the photo under the pointer and the current photo. Until then the photo stays dimmed, with a progress mark. On Macs with at least 24 GB of memory, Try can show the first RAW sooner in a selection of RAWs. From 0.7.0, if a mask changes Exposure, you may see **Quick preview** while the highlights update from the original RAW. If you are in Compare, press G first.

Click a photo to leave it out and click again to include it. **Apply** or ⌘Return checks the originals of the included photos and saves their edits together, and one ⌘Z takes it all back. Esc leaves without saving anything. Offline photos are skipped, as are photos that change while you look. So is a photo that can’t be shown with a preset, until you open Try again. Each one says why. Only the top photo of a closed stack gets the preset, so open the stack first to include the others. Masks in a preset are added to the ones a photo already has.

## Save your own presets

Edit a photo and press ⇧⌘N in Develop. You can also choose **Settings → Save Preset…** or **+** in the Presets panel. Name the preset and choose a folder or type a new one. Changed settings start checked except White Balance, Exposure, Masks, crop and rotation. Tick Masks to take gradients, Brush and Subject into other projects. Heal stays out of presets. Save Preset lists any changes left out. Choose **Include** or **Include changes** to tick them all. Tick any setting to include its current value, even zero. Unchecked settings stay as they are on each photo.

Your folders appear above Lightroom’s. Click the arrow to see what will change. Click the name to apply it to this photo, or to the selection with Auto Sync on. ⌘Z undoes the whole change. Control-click a preset you made to rename it, move it, update it from the current photo or move it to the Trash.

If you replace a preset, press ⌘Z to restore the previous settings. All projects share your presets. To take them to another Mac, copy the contents of `~/Library/Application Support/flowstate/Presets` to the same folder there and choose **Settings → Read Presets Again**.

## Bring presets and catalogues from Lightroom

The app finds your installed Lightroom presets, both XMP and older `.lrtemplate` files. Use + under **Presets** to add others. Click the arrow beside a preset to see its settings. Clicking the preset applies it. Black and white profiles become Monochrome and other profiles become Colour. Presets that use Modern 01 adjust Saturation. Those that use B&W 03 adjust Contrast and the Aqua and Blue sliders in B&W Mix. You can change these settings after applying the preset. Linear and radial gradients from XMP presets are added to existing masks. Other masks and automatic B&W mixes are skipped. [How settings are mapped](docs/lightroom-coverage.md#preset-mapping).

### Import a Lightroom Classic catalogue

**Only Lightroom Classic 16.1 has been verified.** Back up your catalogue and close Lightroom Classic. In the project where you want the photos, choose **File → Import Lightroom Catalogue…** and select the catalogue. Review what will come across before you click Import. flowstate leaves the Lightroom catalogue and original photos alone.

Folders, stars, picks, rejects and ordinary collection memberships come across. Virtual copies keep their names, ratings and edits while sharing the original file. Copies that can’t be matched to an original stay in Lightroom. Photos with the same name in different folders stay separate. Offline photos keep their place. Reconnect the drive to see them and export.

The review counts edits without a photo, photos without a matching original and files whose dimensions or capture time conflict with the Lightroom catalogue. These stay out. If two entries point to the same file on a connected drive, flowstate keeps the later entry. An original already in the project stays in place.

New photos join existing collections with the same name. If several collections in Lightroom share a name, their memberships stay in Lightroom. Supported Develop settings come across, including crop and straighten. Photos may look different with flowstate’s Colour and Monochrome profiles. Unedited photos start as they do with Add. In Develop, open **Presets** to see what was imported, adapted or skipped for the current photo.

Keep your Lightroom catalogue for masks, healing, Lens Blur, unrecognised edits, snapshots, history, stacks, smart collections, collection sets, colour labels, titles, captions, keywords and credits.

Cancel leaves your project unchanged. **Undo Import** removes the new photos and restores earlier settings in one step. Import again to add new photos and bring edits to photos previously imported without them. Photos you’ve edited in flowstate stay as they are, even after Reset.

### Import from the command line

Most people should choose **File → Import Lightroom Catalogue…** instead. This older, experimental script needs the [build tools](#build). It creates a new project and copies collections, ratings, flags, virtual copies and supported edits. Smart collections, masks, profiles and edit history do not transfer. Back up first, close Lightroom Classic and use an originals folder where every filename is unique.

```sh
lightroom=~/Pictures/Lightroom/Shoot.lrcat
originals=~/Pictures/Shoot
project=~/Documents/flowstate/Shoot.flowstate
python3 Scripts/mirror.py "$lightroom" "$originals" "$project" --inspect
python3 Scripts/mirror.py "$lightroom" "$originals" "$project"
```

Use your own three paths. Keep the project outside the originals and the Lightroom catalogue’s folder. `--inspect` only checks for matches. After importing, read `Shoot.report.json` beside the project for failures and skipped settings. Keep both private. [What transfers](docs/lightroom-coverage.md#catalogue-import).

## Roadmap

- **[0.19.0](https://flowstate.rocks/blog/0-19-0/), latest** · 2 January 2027 · Connect an AI client to edit a folder of photos. Export estimates how much space it needs.
- **[0.18.0](https://flowstate.rocks/blog/0-18-0/)** · 2 January 2027 · Twelve films, double exposures, more detail in shadows and more responsive painted masks. Back up your projects first.
- **[0.17.0](https://flowstate.rocks/blog/0-17-0/)** · 1 January 2027 · Finer grain in night photos, panoramas and faster exports while editing. Back up your projects first.
- **[0.16.0](https://flowstate.rocks/blog/0-16-0/)** · 1 January 2027 · More colour in bright skies, less waiting during Copy. Back up your projects first.
- **[0.15.0](https://flowstate.rocks/blog/0-15-0/)** · 31 December 2026 · Faster RAW exports that use less memory.
- **[0.14.0](https://flowstate.rocks/blog/0-14-0/)** · 31 December 2026 · Rate photos during Copy, check focus faster in Loupe and open lossless JPEGs.
- **[0.13.0](https://flowstate.rocks/blog/0-13-0/)** · 31 December 2026 · More Nikon, Canon and Fujifilm RAWs. Fewer coloured specks in fine detail. Back up your projects first.
- **[0.12.0](https://flowstate.rocks/blog/0-12-0/)** · 30 December 2026 · Masks sit above the sliders. Import groups a RAW with its JPEG. Export counts existing files and lets you reopen a failure report.
- **[0.11.2](https://flowstate.rocks/blog/0-11-2/)** · 30 December 2026 · Export, Try and Grid no longer get stuck on large photos with a mask limit. Untouched RAWs no longer show as edited. The window buttons have more room in Islands and Shell.
- **[0.11.1](https://flowstate.rocks/blog/0-11-1/)** · 30 December 2026 · Fixed a rare crash in Shell and Glow. If a preview fails to load, the panels try again.
- **[0.11.0](https://flowstate.rocks/blog/0-11-0/)** · 30 December 2026 · Three new [appearance choices](https://github.com/paulbalaji/flowstate/issues/142) beside Dark. [Limit to](https://github.com/paulbalaji/flowstate/issues/52) keeps a mask to one brightness or colour. [Opening RAWs by format](https://github.com/paulbalaji/flowstate/issues/127) covers DNGs from other cameras and more Sony ARWs, and the [original Sony α7](https://github.com/paulbalaji/flowstate/issues/157) joins the [cameras we’ve checked](#required-raw-cameras). Check the colour on a few photos before editing a whole shoot.
- **[0.10.0](https://flowstate.rocks/blog/0-10-0/)** · 29 December 2026 · Start editing the first photo after Copy while the rest open. [Check fine detail](https://github.com/paulbalaji/flowstate/issues/140) at 100% as you drag Grain or Colour Noise on a RAW. [ProRAW photos from the iPhone 18 Pro](https://github.com/paulbalaji/flowstate/issues/149) start closer to the phone’s picture. Export shows which [drive](https://github.com/paulbalaji/flowstate/issues/144) it’s waiting for.
- **[0.9.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.9.0)** · 29 December 2026 · [One bar](https://github.com/paulbalaji/flowstate/issues/152) for the project, Import, Library, Develop and Export. A project of your choice from the first start. JPEGs keep full colour resolution at every quality. RAWs keep up while you drag Colour under Noise Reduction.
- **[0.8.1](https://github.com/paulbalaji/flowstate/releases/tag/v0.8.1)** · Scrolling or opening Projects while photos load no longer freezes flowstate.
- **[0.8.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.8.0)** · [Less waiting](https://github.com/paulbalaji/flowstate/issues/140) when you open RAWs, zoom, move around at 100%, apply presets, export and add photos. How much depends on the camera and your Mac. Photos look the same as in 0.7.0.
- **[0.7.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.7.0)** · [Find a project by its photos](https://github.com/paulbalaji/flowstate/issues/139). The experimental [Lightroom export](https://github.com/paulbalaji/flowstate/issues/137) was available from 0.7.0 to 0.10.0. Bright skies [keep more detail](https://github.com/paulbalaji/flowstate/issues/145) when you raise Exposure in a mask on a RAW. [Flags and stars](https://github.com/paulbalaji/flowstate/issues/147) no longer crowd each other.
- **[0.6.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.6.0)** · [Stack a burst](https://github.com/paulbalaji/flowstate/issues/48) under one thumbnail or [try a preset](https://github.com/paulbalaji/flowstate/issues/136) on every selected photo. [Import](https://github.com/paulbalaji/flowstate/issues/132) remembers each photographer’s folder. Press B to add photos to a target collection. Strong blue and violet light [no longer turns black](https://github.com/paulbalaji/flowstate/issues/126) in RAWs. Dark skin keeps more colour in many shots at ISO 1600 or above. Previews take up less space.
- **[0.5.2](https://github.com/paulbalaji/flowstate/releases/tag/v0.5.2)** · Edited RAWs show most of their edits while their drive is disconnected.
- **[0.5.1](https://github.com/paulbalaji/flowstate/releases/tag/v0.5.1)** · On macOS 27, keys work while you drag. **Tone Curve** and **Detail** no longer hang beside scroll bars that always show.
- **[0.5.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.5.0)** · [Masks](https://github.com/paulbalaji/flowstate/issues/52), [Heal](https://github.com/paulbalaji/flowstate/issues/22), [Glow](https://github.com/paulbalaji/flowstate/issues/37), [straightening buildings](https://github.com/paulbalaji/flowstate/issues/34), faster culling, [capture time in exports](https://github.com/paulbalaji/flowstate/issues/133), importing a [Lightroom Classic catalogue](https://github.com/paulbalaji/flowstate/issues/53) with supported edits, and opening a few Leica Q3 and EOS R6 Mark III RAWs that 0.4.0 refused.
- **[0.4.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.4.0)** · [Compare](https://github.com/paulbalaji/flowstate/issues/46) two to six photos at 100%, [crop freely and straighten](https://github.com/paulbalaji/flowstate/issues/51), and recover earlier settings with [Find Exported Edit…](https://github.com/paulbalaji/flowstate/issues/124). Save [your own presets](https://github.com/paulbalaji/flowstate/issues/25), try [four types of film grain](https://github.com/paulbalaji/flowstate/issues/128) and open supported RAWs at [any ISO](https://github.com/paulbalaji/flowstate/issues/126).
- **[0.3.1](https://github.com/paulbalaji/flowstate/releases/tag/v0.3.1)** · Opens more RAWs that other apps changed before you imported them, and Nikon ZR photos marked as portrait.
- **[0.3.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.3.0)** · [Colour and Monochrome](https://github.com/paulbalaji/flowstate/issues/74) without Lightroom Classic, a [new interface](https://github.com/paulbalaji/flowstate/issues/122) in neutral greys and [16-bit TIFFs](#export-tiffs). [High ISO comparisons](#required-raw-cameras) show where photos differed from Lightroom.
- **[0.2.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.2.0)** · Silvergrain became flowstate. White balance uses Lightroom’s Temp and Tint numbers.
- **[0.1.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.1.0)** · First release.

### What comes next

- **[Planned next](https://flowstate.rocks/roadmap/#next)** · Measured colour for more cameras, quicker sliders at 100% and fixes for experimental RAWs. [Next cameras](https://flowstate.rocks/roadmap/#cameras)
- **[Later](https://flowstate.rocks/roadmap/)** · One white balance for a group of photos is an idea. Thin lines still break up in [Lens Blur](https://github.com/paulbalaji/flowstate/issues/36). [Removing larger objects](https://github.com/paulbalaji/flowstate/issues/134) is on hold until the fills look right.

Tethering, HDR merging, face search, maps, print, books, slideshows and web galleries are outside the [planned scope](docs/north-star.md).

There is no video support. The [Lightroom comparison](docs/lightroom-coverage.md) covers each workflow in detail.

## Technical documentation

[App structure, data and tests](docs/zig.md) · [Compare with Lightroom](docs/lightroom-rendering.md#compare-with-lightroom-locally) · [Reference tests](docs/reference-rendering.md) · [RAW processing](docs/raw-profiles.md) · [Apple silicon](docs/apple-silicon.md) · [Screenshots and website](docs/screenshots.md)

## Licence

Copyright © 2026 Paul Balaji

flowstate is free software. You can use, change and share it under the [GNU General Public License](LICENSE), version 3 or any later version. It comes without any warranty. Your photos, edits and exports stay yours.

Versions up to 0.12.0 came out under the MIT licence and keep it.

flowstate includes work by others:

- The RW2, ORF and PEF readers use work from [RawSpeed](https://github.com/darktable-org/rawspeed) under the GNU Lesser General Public License, version 2 or later for some files and 2.1 or later for others. The RW2 highlight reserve comes from [LibRaw](https://www.libraw.org/) under version 2.1. [Source and changes](docs/ported.md)
- Colour in clipped highlights is rebuilt with a method adapted from [darktable](https://www.darktable.org/), under the GNU General Public License, version 3 or later. [Source and changes](docs/ported.md)
- Quantisation tables for JPEG export from [jpegli](https://github.com/google/jpegli), under the [BSD 3-Clause licence](docs/jpegli-LICENSE.txt).
- Matching, camera fit and seams for panoramas from [OpenCV](https://github.com/opencv/opencv), under the [Apache License 2.0](docs/opencv-LICENSE.txt). [What was adapted](docs/ported.md)
- Camera colour from [rawtoaces-data](https://github.com/AcademySoftwareFoundation/rawtoaces-data), under the [Apache License 2.0](docs/rawtoaces-LICENSE.txt), and colour-matching functions from the CIE, under CC BY 4.0. [Sources](docs/camera-profiles.md#sources-and-licences)
- Colour film data adapted from Andrea Volpato’s [spektrafilm](https://github.com/andreavolpato/spektrafilm), under [CC BY-SA 4.0](Zig/films/SPEKTRAFILM_LICENSE.txt). [Sources](Zig/films/CREDITS.txt) and [changes](Zig/films/CHANGELOG.txt)

[Issues](https://github.com/paulbalaji/flowstate/issues)
