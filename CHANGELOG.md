# Changelog

All notable changes to flowstate are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0.0, any release can change how edits look or upgrade the catalogue.

## [Unreleased]

### Added

- **Second copy** in Import checks a second drive independently and tells you which destination failed.
- Drop an exported photo on the window or choose File → Find Original to find the original and save its exported edit as a snapshot or virtual copy. Use the arrow keys to compare possible matches with your file.
- The catalogue keeps a private record of each finished export, including the photo, edits and export settings.
- Create virtual copies with ⌘' and save named snapshots with ⌘N in Develop. In Library, ⌘N still creates a project.
- Preview presets, profiles and grain types on the photo and in Navigator before you click. In Presets, use ↑ and ↓ to preview, Return to apply or Escape to go back.
- Save chosen Develop settings as presets, organise them in folders and reuse them in any catalogue. Use the + beside Presets to save or add one. Choose Rotate (Transform) separately from Crop & 90° Turns when saving, copying or syncing.
- Save, reuse and manage export presets.
- Skip, number or confirm replacement of existing exports. Check the results for the whole batch and open the folder in Finder.
- Set and search credit, copyright and keywords for a selection. Suggestions keep finished keywords. JPEGs and TIFFs include these details by default if a selected photo has a credit or copyright.

- Choose Standard, Speckled, Coarse, Soft Colour or Night Colour in Grain. The two colour types stay neutral in Monochrome.
- Check focus at 100% or 200% in Loupe and Develop. Click to zoom, drag to pan and keep the same area in view as you step through photos.
- Support for full-size Canon EOS R6 Mark III C-RAW, uncompressed Sony α7 IV and iPhone 18 Pro ProRAW with JPEG XL compression.
- **Colour** and **Monochrome** for supported RAW files and JPEG, HEIC, PNG and TIFF photos, with no Lightroom installation needed. Imported presets show the adapted profile and skipped settings.
- Temp in Kelvin and Tint for RAW photos.
- **TIFF** in the Export dialog: 16-bit files with your edits and crop, in ProPhoto RGB, Display P3 or sRGB, one photo or a batch.
- Press C in Library to compare two to six photos. Check focus at 100% and pan together or press K to move one photo. Use Left and Right to change the candidate and Return to put it first.
- Presets are a list in folders. Each one shows what it changes, adapts and skips on the current photo.
- All photos, Picked, Rejected, Duplicates and collections show how many photos they hold.
- A Library menu for collections, folders and shooting statistics.
- Hold the eye on a Develop panel to see the photo without that panel. Only panels that change the photo have one.

### Changed

- Import returns to Add when you switch from a card to a folder, unless you chose Copy for folders.
- **Add** lists photos straight away. You can rate and edit while the details load, without copying originals.
- When two card folders use the same name, Copy adds a number and keeps the RAW, JPEG and XMP sidecar together.
- The import report distinguishes missing copies from photos that were copied but could not be opened.
- Copy checks every selected original before opening the photos. Even a photo that cannot be opened is copied, with the reason shown in the report.
- RAW photos export faster, and Develop stays responsive during JPEG and TIFF exports.

- Tab and Shift-Tab move between controls. Use the arrows to adjust a focused slider. Hold Option with Tab or Shift-Tab to hide the side panels or all panels.
- An empty library shows where the first photos will go. Photos waiting for export dim in the filmstrip and carry an arrow until written. A photo that failed, or was still waiting when you cancelled, keeps a **Not exported** mark until the next export.
- The first time you open a photo directly from the grid in Develop, it brightens over a fifth of a second. Reduce Motion turns this off.
- A new wordmark, clearer numbers and file names, and a photograph of Howe Ridge in About flowstate.
- A darker, flatter look in neutral greys. Changed sliders stand out, and a mark under each one shows its default.
- The area around the photo starts in Darker Grey. A background you have already chosen stays.
- The left panel is tidier. The Library has photos, folders, collections and filters. Develop has only the navigator, presets, history and collections.
- A click on a preset changes the current photo, or the whole selection with Auto Sync on. Control-click a preset to apply it to every selected photo.
- Shooting statistics open from the symbol beside Sort.
- Every slider in Develop is longer and starts and ends on the same line.
- Grain has its own Develop panel under Colour Grading. Sharpening and Noise Reduction show one amount each, and a click on the name opens the rest.
- Compare marks both pictures, Before and After, on the photos themselves. Its symbol shows whether they will stand side by side or above each other.
- Photos in the filmstrip keep their brightness in Develop. Narrow grid frames show 5★ instead of five stars.
- Import says that Add leaves your files where they are and writes no second file. It goes back to Add when you move from a card to a folder, unless you chose Copy for a folder yourself.
- Import starts on Copy for every memory card and USB stick, also when you review a tracked folder. Choose Add there and it says that your photos stay on the card. When it is done, it says whether the photos were added where they are or copied, and to which folder.
- Import, Export, Find Originals and the other dialogues share one layout. Paths show where they end, and empty views say what to do in one line.
- Metadata folds. It starts closed in Develop. While you crop, only the crop controls show. Your open panels and the chosen Curve, Mixer and Grading tabs are still there afterwards.
- The website now shows both workspaces, three versions of a Glacier National Park photograph and the roadmap.
- Opening an older catalogue shows progress while flowstate saves a dated backup beside it. The update lists RAW photos that may look different or no longer open. Show the backup in Finder, continue where you were or review affected photos in the grid until you close the catalogue. To go back, open the backup with your previous version of flowstate.
- Large RAW photos are ready to edit sooner at 100% zoom. Sliders respond faster on high ISO photos and after cropping or straightening.
- At 100%, Highlights, Shadows, Texture, Clarity, Dehaze, sharpening and noise reduction respond faster on RAW photos and can stay sharp as you drag. If you see a softer preview, fine detail fades in when you release the slider, unless Reduce Motion is on.
- At 100% and 200%, panning brings the next area into focus sooner. Loading filmstrip thumbnails no longer holds up the first slider drag.
- Sliders respond faster in Develop. The photo, Navigator, histogram and clipping warnings share the same preview.
- Grain looks finer in smaller previews and exports. Cropping keeps the same grain size and strength at a given output size. Existing edits with grain can look different.
- Large catalogues open faster. The first search prepares results in the background.
- Presets that use Modern 01 now adjust Saturation. B&W 03 adjusts Contrast and B&W Mix. You can change those sliders after applying the preset.
- Develop, previews and exports use the same profiles. Exports render from the original, so highlights and colour can differ from the preview. Older edits can look different. RAW support is limited to [these cameras and file types](https://github.com/paulbalaji/flowstate/blob/main/README.md#required-raw-cameras).
- Lens corrections are automatic.
- The eyedropper sets the Temp and Tint that make the area you click neutral. If none can, it says why and changes nothing.
- **Auto** exposure and **Auto** white balance give different results. Exposure aims for a mid-tone average, ignores clipped areas and holds back when highlights would clip. White balance goes by the colours that are already close to neutral.
- **Lens Corrections** says which corrections a file carries and which are applied, or why there are none.
- Small adjustments to Whites preserve more detail in bright areas of JPEG, HEIC, PNG and TIFF photos.
- Highlights and Shadows keep flat areas even beside strong edges. Large Shadows lifts preserve more contrast in dark areas.
- Texture, sharpening and noise reduction have revised strengths. Dehaze preserves more detail in dark branches against bright skies and adds less haze to strong colours at negative settings.
- Positive Clarity brings out detail without shifting the brightness of a plain grey image.
- Raising Vibrance adds colour more gently at low settings and builds up towards +100. Lowering it keeps more colour in vivid areas, even at −100. Vibrance now acts before the Colour Mixer and curves.
- The Colour Mixer targets yellows and neighbouring colours more precisely.

### Removed

- Automatic subject labels during import. Searches and smart collections still match filenames, collections and photo details.
- RAW support for cameras outside the [seven listed models](https://github.com/paulbalaji/flowstate/blob/main/README.md#required-raw-cameras). These photos stay in your catalogue. You can still rate and flag them and see saved previews marked out of date.
- Standard, Vivid and Soft in Develop. Earlier edits now use Colour.
- Lens Profile in Copy and Sync. Automatic corrections stay on, and you can still copy manual adjustments.
- **Sharpest first** and the sharpness score. Import no longer measures sharpness.
- **File → Export Unedited TIFF**. Use **TIFF** in the Export dialog, which keeps your edits. The unedited iPhone ProRAW TIFF has no replacement.
- Adobe profiles in Develop and the need for Lightroom Classic. Choose Colour or Monochrome instead.

### Fixed

- Large photos use less memory at 100% and release editing buffers when you return to Grid.
- A persistent display failure now shows an error instead of retrying indefinitely.
- Returning to Grid from Compare releases the full-size photo.
- The histogram and Secondary Display follow preset, profile and grain previews.
- Transparent PNG and TIFF photos show Preview only when full-size detail is unavailable.
- Fit shows the same grain scale as a 2048 px export after a tight crop.
- Linked Compare keeps your alignment when one photo reaches the edge.
- Grain keeps the same spacing and softness when you export a crop and the whole photo at the same long edge.
- Loupe, Compare and Develop show a labelled preview when a drive goes offline after Add.
- Grid and the filmstrip mark camera previews and replace them with your RAW colours when ready.

- Import checks both destinations against the card, including when reviewing a tracked folder. It counts each verified copy once on retry.
- Add resumes reading photos you edited before an interruption when you reopen the catalogue. If a photo moved first, you can confirm its new location.
- Copy checks that the file you receive is the one it verified. It recognises separate volumes on the same drive, skips identical copies on retry and clears unfinished transfers.
- Cancelling Add removes unfinished photos. Edits made while details load survive reopening a completed import.
- If an export fails or you cancel it, review every missing file by reason, select the photos in Library or try just those files again.
- When a disk is full, disconnected or read-only, flowstate tells you where the save failed and how to fix it. Ratings and edits keep their last saved values.
- You can now export photos, copy them from a card and back up your catalogue to exFAT and FAT32 drives. You can also replace existing exports on those drives and on Mac OS Extended drives.
- Removing a photo clears its copies, snapshots and export history. Undo restores them in order, even after you import the same photo again.
- Replacing an export keeps the previous file in place until the new one is ready and the catalogue can save its details.
- Export keeps missing originals’ filenames free, checks files again before replacement and ignores unavailable originals elsewhere.
- Stopping an export still lists the files written and replaced. Large RAW and JPEG pairs export one at a time when only the RAW has edits.
- Replacing an export keeps the previous file in the Trash or, if unavailable, beside the new file with a number.
- Export numbers saved presets with matching names and prevents new duplicates.
- Background searches no longer redirect credit, collection, capture time, export or Find Originals actions to different photos.
- Changing photos closes the Profile and White Balance menus. A late choice can no longer change the next photo.
- Undoing a rating or flag after reconnecting a drive keeps the photo’s white balance.
- Offline copies keep their own colour or black and white preview.
- The review after an update includes RAW photos with sharpening or noise reduction switched off and their JPEG companions. Exporting a pair may now use the JPEG instead.
- You can drag Colour noise reduction all the way to zero with the panel folded. RAW Temp shows settings up to 50,000 K. Keyboard adjustments use the limits of the current photo.
- Sync keeps the white balance of photos waiting for their originals, even if the drive reconnects while Sync is open.
- Presets that ask for automatic white balance no longer copy Temp and Tint from the original photo. Press ⇧⌘U to set white balance for the current photo.
- A preset with sharpening and noise reduction at zero no longer switches a paired JPEG export to the RAW.
- Export keeps virtual copies separate from the original RAW and JPEG pair.
- RAW thumbnails show a synced white balance even before you open the photo in Develop.
- Auto no longer applies to photos selected while it is working or discards a slider adjustment you started in the meantime.
- Import and export now flag incomplete JPEGs that could appear to open with part of the photo missing.
- Keyboard adjustments to Temp and Tint keep working when you switch between RAW and JPEG, HEIC, PNG or TIFF photos.
- Canon EOS R6 Mark III photos open a little brighter while keeping detail in highlights. Lossless DNG conversions now match the brightness of the original CR3.
- Develop keeps the thumbnail visible while a photo opens, shows the last edit after a drag or Undo, and waits for the right photo before you can crop or sample white balance.
- Presets with clipped red, green or blue curves no longer add a colour cast in the midtones when imported.
- Leica Q3 photos with odd-sized digital zoom crops and more high ISO photos from the Leica Q3 and Canon EOS R6 Mark III now open. This includes ISO 100000 on the Q3.
- Full-size Canon EOS 5D Mark IV photos converted to lossless DNG can now open.
- More Nikon ZR, Sony α7 IV and Ricoh GR III photos open, including those with missing lens corrections. Lens Corrections shows which corrections were applied.
- iPhone Bayer photos keep their other corrections when an optional lens correction is unavailable. If a required correction is unavailable, flowstate explains why the photo cannot open.
- High Efficiency Nikon files and Canon multiple exposures now say why they cannot open.
- You can now export photos, copy them from a card and back up your catalogue to exFAT and FAT32 drives. You can also replace existing exports on those drives and on Mac OS Extended drives.
- Sync and Paste skip white balance if an older RAW adjustment still needs its offline original.
- Sync and Paste keep each photo’s white balance when copying between RAW and JPEG, HEIC, PNG or TIFF photos. Other settings still transfer.
- A black and white profile imported on its own can now switch a photo to Monochrome.
- Older RAW Temp and Tint adjustments now start from each photo’s As Shot values. Offline photos wait until the original is back.
- Develop more closely matches the brightness of exported photos from both Canons, the Leica Q3, Ricoh GR III and Sony α7 IV in noisy shadows. Differences can remain with strong edits.
- Grid and filmstrip previews use the same Exposure and Whites adjustments for RAW photos as Develop.
- Offline photos keep their earlier previews, marked out of date. Editing one photo keeps the saved previews of copies in other projects.
- Batch edits skip RAW photos that can’t be shown. You can still flag, rate and tag them.
- Grain no longer forms a woven pattern in dark areas.
- Retrying a copy after a failed save now adds the photo even if the drive changed the spelling of its filename.
- Select All is unavailable until the first search finishes. Importing photos keeps the search active.
- You can track two folders whose names use different spellings of the same Unicode character.
- Selecting or editing one photo no longer affects another whose filename uses a different spelling of the same Unicode character.
- Preparing a large export is faster when many folders contain the same filenames.
- Colour Mixer adjustments preserve more shadow detail and reduce unwanted brightness shifts when you lower saturation in presets.
- Ricoh GR III photos now open with more ISO settings, including those above 65535.
- A damaged or incomplete RAW file now says so even when a Canon CR3 ends just before the picture data.
- Strong negative Clarity keeps neighbouring dark tones in order against a bright background.
- Strong Dehaze now fades smoothly into white.
- Resized exports no longer gain an extra row or column along the short edge.
- Raising Exposure on a JPEG, HEIC, PNG or TIFF keeps more sky colour and highlight detail. Auto uses the same adjustment.
- A number typed into a slider goes to the photo you typed it for, also when you click another photo before Return, and with Auto Sync on.
- A dialogue changes the photos it was opened with, even if the selection changes behind it. **Show Photos in Subfolders** waits until it closes.
- The Photographer filter shows with one photographer when other photos have none.
- Slider tracks and the reject mark on a selected photo are easier to see. VoiceOver can use the eye on a panel.
- You can keep typing in Search when the results change without flagging or rating photos.
- Press Esc to cancel a drag on a slider, the tone curve or a colour wheel. If the photo changes or you switch apps, the drag stops without saving, even with Auto Sync on. Clicking the handle without moving it keeps the arrow keys on the slider.
- After dragging a slider or switching photos, Left and Right move between photos again. Space zooms even when a slider has focus.
- During export, filmstrip numbers and ratings stay bright. For a RAW and JPEG pair, the photo used for export dims.
- Profile notices and badges respect Reduce Transparency.

## [0.2.0] - 2026-12-27

### Added

- Adobe Color and Adobe Monochrome in Develop, for [certain files](https://github.com/paulbalaji/flowstate/blob/main/README.md#required-raw-cameras) from all seven cameras, both Canons included. They need Lightroom Classic installed. Previews, thumbnails and JPEGs use the profile and your edits.
- Temp and Tint in Kelvin with Lightroom's numbers, for photos with an Adobe profile.

### Changed

- **Silvergrain is now called flowstate.** It starts with a new catalogue. The old one stays where it was, and Silvergrain 0.1.0 can still open it.
- A new icon: the tone curve as an ƒ.
- Develop draws JPEG, HEIC, PNG and TIFF photos, and RAW files with an Adobe profile, with its own engine. RAW files with other profiles still use Apple's decoder.
- While an original is offline, its photo can show an older preview, marked as out of date.
- **Enable Profile Corrections** has no effect with the new Adobe profiles, so it is greyed out there. It still works for RAW files with other profiles.
- A photo that needs more memory than your Mac has shows an error instead of opening.
- The pointer shows what a drag will do on sliders, curves, colour wheels and the crop frame.

### Removed

- **Match Lightroom** in Export. Choose **Adobe Color** under Profile in Develop instead. You see the result before you export, and your edits are kept. Three things no longer come with it:
  - Lightroom's default sharpening and colour noise reduction. For a similar start, set **Sharpening → Amount** to 40 and **Manual Noise Reduction → Colour** to 25 in Develop.
  - Distortion and vignetting correction with an Adobe profile, for the R6 Mark III and α7 IV.
  - The profile inside iPhone ProRAW files in JPEGs. **File → Export Unedited ProRAW TIFF** still uses it.

### Fixed

- Back Up Catalogue warns you if another file has taken the place of the open catalogue.
- Copy waits for the drive to save the photo and its place in the folder before reporting success.
- If a save fails during Undo or Redo, you can try the same action again.
- Auto Sync switches off when you leave Develop, so Reset in Loupe affects only the photo on screen.
- Copy no longer skips a photo just because it is on another card or in another folder.
- An import you cancel, or one that loses its card, still lists the photos that failed.
- A damaged or incomplete RAW file with an Adobe profile now says so instead of being reported as unsupported.

### Known limitations

- On very noisy Leica Q3 photos, above ISO 5000, the exported JPEG is a little brighter than what you see in Develop, mostly in the shadows. It shows most with Sharpening or strong edits. We measured up to 3.4 of 255 brightness levels with ordinary edits, 4.2 with Sharpening and 8.5 with every control near its maximum.

## [0.1.0] - 2026-12-26

First release, for Apple Silicon Macs with macOS 14 or later.

### Added

- Import with checked copies, memory card detection and tracked folders.
- Library with ratings, flags, filters, collections, smart collections and a folder tree.
- Develop with tone, colour, curves, colour grading, detail, effects, crop and transform. Edits are reversible and originals are never changed.
- Copy, paste, sync and Auto Sync for Develop settings, with one Undo for the whole batch.
- Lightroom presets in XMP and `.lrtemplate` format. Settings that can't be applied are listed before you use one.
- Export of JPEGs, original RAWs or both, with a long edge and a file size limit.
- Match Lightroom JPEGs and unedited 16-bit TIFFs that come close to Lightroom's starting point, for [certain files](https://github.com/paulbalaji/flowstate/blob/v0.1.0/README.md#required-raw-cameras) from seven cameras. Most need Lightroom Classic installed.
- Separate projects, and backup and restore of the catalogue.

[unreleased]: https://github.com/paulbalaji/flowstate/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/paulbalaji/flowstate/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/paulbalaji/flowstate/releases/tag/v0.1.0
