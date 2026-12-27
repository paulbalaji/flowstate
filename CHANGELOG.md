# Changelog

All notable changes to flowstate are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0.0, any release can change how edits look or upgrade the catalogue.

## [Unreleased]

### Added

- Masks with linear and radial gradients. Draw them on the photo, add, subtract or intersect them, and give each mask its own sliders. Open Masking with ⇧W, or start a gradient with M or ⇧M. The list floats over the photo, where you can move it or fold it into a strip.
- Paint masks with Brush. Change Size, Feather and Flow, follow clear edges or hold Option to erase. Undo removes one stroke at a time.
- Linear and radial gradient masks in Lightroom XMP presets now apply, next to the masks already on the photo. The preset panel names any mask it cannot draw yet.
- Select the subject in one click on your Mac. The selection follows crops, rotation and export. Sync and Paste skip masks when the source includes Subject.
- Reopen a project on this Mac at the same photo in Library or Develop, with your folder or collection, filters, sort order and place in the grid. If the photo is gone or hidden, the grid opens at a nearby photo.
- Straighten buildings in Develop with **Transform → Auto** or draw two to four guides. Adjust Vertical and Horizontal by hand. The crop trims empty corners. Lightroom imports now use the selected Upright correction when the result is saved.
- Import Lightroom virtual copies with their own names, ratings and edits. Reconnecting the original brings its copies back too.
- Choose **File → Import Lightroom Catalogue…** to review and add folders, stars, flags and ordinary collections from Lightroom Classic 16.1. Originals stay in place. Undo the whole import in one step.
- Bring supported Lightroom edits across, including crop and straighten. Unedited RAWs start with Colour noise reduction at 25, just as they do with Add. In Develop, open Presets to see what changed or stayed in Lightroom. Import again to pick up missing edits without replacing your own.
- Choose **Second copy** in Import to check two destinations independently against the card. The report tells you which copy failed.
- Drop an exported photo on the window or choose File → Find Exported Edit to open the original and save the exported edit as a snapshot or virtual copy. If several exports match, flowstate selects the one with the same filename first. Use the arrow keys to compare possible matches. The catalogue stores export details privately.
- Create virtual copies with ⌘' and save named snapshots with ⌘N in Develop. In Library, ⌘N creates a collection from the selection. New Project moves to ⌥⌘N.
- Preview presets, profiles and grain types on the photo and in Navigator before you click. In Presets, use ↑ and ↓ to preview, Return to apply or Escape to go back.
- Press ⇧⌘N in Develop or use the + beside Presets to save chosen settings as a preset. Choose a folder or type a new folder name to organise presets across catalogues. Undo restores the previous settings if you replace a preset. Choose Rotate (Transform) separately from Crop & 90° Turns when saving, copying or syncing.
- Save export settings as presets. **Export Again** (⌥⇧⌘E) uses the previous folder and settings for the current selection. Successful exports offer **Show in Finder** without a dialogue.
- Export reopens with your last settings and folder if available. Choose Number to keep both files, skip existing names or confirm replacement. Replace asks each time and keeps the previous file in the Trash or, if unavailable, beside the new file with a number.
- After a failed or cancelled export, see what was written, replaced or skipped. If a catalogue record could not be saved, the finished file stays out of retries. Select the missing photos in Library or try just those files again.
- Set and search credit, copyright and keywords for a selection. JPEGs and TIFFs include these details by default if a selected photo has a credit or copyright.
- Choose Standard, Speckled, Coarse or Night Colour in Grain. Night Colour stays neutral in Monochrome.
- Check focus at 100% or 200% in Loupe and Develop. Click to zoom, drag to pan and keep the same area in view as you step through photos.
- Press C in Library to compare two to six photos. Check focus at 100% and pan together or press K to move one photo. During Add you can compare finished photos. Use Up and Down to select a photo for flags and stars. Use Left and Right to step through photos and Return to put the outlined one first.
- Free crop. Drag a corner or an edge, drag inside the frame to move the photo and outside it to turn the photo. The lock keeps the shape.
- An Angle slider and a straighten tool in Crop. Draw a line along the horizon and the photo turns to match.
- Crops and angles imported from Lightroom open in the crop tool, where you can change them.

### Changed

- JPEGs and TIFFs now include the capture time shown in Library, including any correction. Photos without a capture time stay undated.
- The website roadmap now shows one change from each release, from flagging a pick to opening a portrait the right way up.

- The crop menu lists each shape once: Original, 1:1, 4:5, 2:3, 16:9 and Custom. Press X to switch between landscape and portrait.
- An unfinished crop is kept when you go to another photo, tool or project, or quit. Only Escape and Cancel discard it. Export, Copy and Sync use the crop on screen.
- At 100%, a cropped, turned or transformed RAW photo now stays sharp while you drag Exposure, white balance, curves, colour, Texture, Sharpening, lens, Transform or vignette sliders. With Highlights, Shadows, Clarity, Dehaze, noise reduction or grain in use, most of these still show a softer picture until you let go, with or without a crop.
- A crop now stays in place when you use Transform, as in Lightroom. Photos that have both an angled or imported crop and Transform settings will look different.
- Auto tells you when the photo is already balanced. Empty folder lists disappear and counts use the singular for one item.
- Copy and Sync now start with just the settings you changed on this photo. Tick Masking or Crop & Rotation to include local edits or framing.
- When your Mac runs low on memory, flowstate releases cached previews while keeping the current photo open.
- On large selections, it’s faster to apply stars, flags and presets, paste or sync settings, and undo these changes.
- Large catalogues and projects open faster, especially with many folders and collections.
- The grid responds faster to stars and flags after scrolling through a large catalogue.
- Transform still honours saved Rotate, Aspect, Scale and Offset values. It shows these values only when used and removes their sliders.
- The grid shows how many photos are selected, even when only one is selected. The Export button calls out a single selection among several photos. Copy, Paste and Sync confirm what they did.
- Save Preset lists changes left out of your preset. Include them in one click. Saving your first preset keeps the presets you were browsing in view.
- Import and Export make it clearer how to use the current folder. An empty catalogue shows an Import button without blank thumbnails. After export, the status line only lists skips and failures when they happen.
- New RAW photos start with **Noise Reduction → Colour** at 25 to reduce coloured speckle while keeping fine grain. Reset restores 25. Existing photos keep their noise settings.
- Add saves thumbnails and larger previews in the background so Grid scrolls faster. Loupe uses less memory at 100%, prepares nearby photos as you browse and says **Camera preview** when it shows the camera’s colours.
- Develop shows the full saved preview if it already includes all your edits. At Fit, it fades into the finished photo in one step. Moving a slider updates the saved preview straight away when it matches your profile and settings. At 100%, fine detail follows.
- On RAW photos, Highlights and Shadows adapt to the range of light in the scene. Whites and Blacks use the full photo, even after cropping.
- Grid and the filmstrip mark camera previews until your RAW colours are ready. Loupe, Compare and Develop can show a saved preview when a drive is offline.
- **Add** lists photos straight away, even on slow drives. You can rate and edit while the details load, without copying originals. If you stop Add or disconnect a card, photos you rated or edited keep their place. Reopen the catalogue or reconnect the card to finish adding them.
- When two card folders use the same name, Copy adds a number and keeps the RAW, JPEG and XMP sidecar together. Retrying skips identical copies and clears unfinished transfers.
- Copy verifies every selected original before opening the photos. Even a photo that cannot be opened is copied. The report distinguishes missing files from photos that could not be opened.
- During import and export, Undo and Redo wait before adding or removing photos and virtual copies. You can still undo edits, stars and flags.
- Removing a photo clears its copies, snapshots and export history. Undo restores them in order, even after you import the same photo again.
- RAW photos export faster, and Develop stays responsive during JPEG and TIFF exports.
- RAW photos open faster, especially on the Leica Q3, Nikon ZR and Sony α7 IV.
- Large RAW photos use less memory at 100% zoom and release full-size previews when you return to Grid. Panning brings the next area into focus sooner at 100% and 200%.
- At 100%, Highlights, Shadows, Texture, Clarity, Dehaze, sharpening and noise reduction respond faster on RAW photos, including at high ISO and after cropping or straightening. If you see a softer preview, fine detail fades in when you release the slider, unless Reduce Motion is on.
- The histogram and Secondary Display follow preset, profile and grain previews.
- Grain looks finer in smaller previews and exports. Grain spacing follows the long edge of the finished photo, even after cropping. Existing edits with grain can look different.

### Removed

- Automatic subject labels during import. Searches and smart collections still match filenames, collections and photo details.

### Fixed

- Replace checks for new links to originals before overwriting and stops if it cannot read a folder of originals.
- Rating photos during export no longer stalls replacement of existing files in large catalogues.
- After you type a number and leave it, the next key goes to the photo straight away. Space could get lost for up to half a second.
- Tab and Shift-Tab reach every slider in the panel in order, also on macOS 14 and 15. Two quick presses move two sliders, even straight after a click on a name.
- RAW previews keep small changes to white balance and B&W Mix when noise reduction is off.
- Remove and Find Originals ask you to check again if the catalogue changes before you confirm. You can remove a virtual copy left without its original.
- Find Exported Edit updates **Now** when you undo or redo an edit.
- Trying an export again protects originals added, restored or reconnected since the first attempt, even when their filenames differ in case or accents.
- Undo restores the original credit after you edit a photo while Add is still running.
- Undo restores a photo with thousands of virtual copies without a long pause.
- Clearing a shared keyword such as Café removes it from every selected photo, however the accent was typed.
- Stop Tracking and Locate Folder act on the chosen folder even when two names look identical.
- **Before** keeps showing the original on both displays while you browse presets, profiles and grain types.
- Typing a filename prefix in Export stays responsive with thousands of photos selected.
- Keep editing and exporting supported DNGs after another app saves metadata, when flowstate can verify the picture is unchanged.
- Develop waits for the original before accepting edits you can’t see on a saved preview. Presets, Paste and Sync skip offline photos and show how many they skipped.
- VoiceOver can adjust Develop sliders, colour wheels and tone curve values. Focus rings, warnings over bright photos, fields and small photo captions are easier to see.
- Transparent areas in PNG and TIFF photos stay white in previews, including after exposure changes. When the original is offline, flowstate marks previews that cannot show the edits. TIFF exports keep their transparency.
- Fine detail in JPEG, HEIC, PNG and TIFF photos keeps its brightness when a large photo fits the window. Before, Compare and saved previews use the same resizing as export.
- JPEG photos up to 2048 pixels on the long edge keep their colours in Develop and saved previews.
- Photos smaller than 64 pixels on both sides now open at 100% with noise reduction applied.
- Develop reports persistent display failures. Transparent PNG and TIFF photos now show full detail at 100% and 200%.
- Tight crops now show the detail available in the original at Fit once you stop dragging.
- On the Leica Q3 and Ricoh GR III, colour noise reduction changes more gradually between high ISO settings.
- Lightroom catalogue imports no longer report a skipped correction when Upright was off.
- Lightroom import counts edits without a photo and photos without a matching original. It warns about damaged catalogues and skips mismatched and duplicate files.
- Lightroom presets and catalogue imports keep the original tone curve between the first and last points.
- Develop reports persistent display failures and marks transparent PNG and TIFF photos as previews when full-size detail is unavailable.
- The grid toolbar fits the smallest window. In narrow windows, open Shooting Statistics from the Library menu.
- When every file is skipped, Export says nothing was exported.
- VoiceOver identifies selected grid photos, star ratings and snapshot actions. Saving a snapshot shows when you are editing a virtual copy.
- Import, export, post-processing and reconnecting originals now recognise unchanged files when a card or drive rounds the modification time.
- Export stops if its folder is moved or replaced. If the previous file cannot go to the Trash, the result shows its new name.
- You can stop opening a project on an unresponsive drive. Moving a preset to the Trash no longer holds up editing.
- A slow card or drive no longer stops you editing or cancelling during import, export or reconnection.
- Edits and exports in Compare stay on the highlighted photo when an import finishes. Develop and Loupe open that photo even if its new rating hides it from the grid.
- Stopping Add no longer blocks Undo. If you rated several photos together, Undo still restores the ratings of those you kept.
- Once Add has read the capture time, Locate Original recognises a moved photo without reopening the catalogue.
- Undo restores Develop History when you remove a photo or virtual copy.
- If you move to another photo while importing, the next flag or rating stays on the photo you chose.
- An interrupted catalogue update leaves the previous catalogue intact. Retrying reuses the backup if it still matches.
- Offline photos keep their saved previews and earlier edits across catalogue updates. Older previews are marked out of date.
- After an update, you can paste settings across a RAW shoot without waiting for the drive or scrolling through the photos. flowstate reports how many photos it skipped and why.
- **After update** includes RAW photos from 0.3.0 with grain or changes to Highlights, Shadows, Whites or Blacks.
- When a disk is full, disconnected or read-only, flowstate tells you where the save failed and how to fix it. Ratings and edits keep their last saved values.
- Export protects originals, including photos restored to the catalogue after you confirmed a replacement. It keeps missing originals’ filenames free.
- Background searches no longer redirect actions to different photos.
- Supported RAW photos now open even if the ISO is missing or unreadable. The ISO 8000 limit on Canon EOS 5D Mark IV CR2 files is gone.
- Develop keeps the thumbnail visible while a photo opens, shows the last edit after a drag or Undo, and waits for the right photo before you can crop or sample white balance.
- Fit updates when you stop moving a slider to match noisy shadows more closely to the export, including on Canon EOS 5D Mark IV photos converted to DNG.
- Grain no longer forms a woven pattern in dark areas.

## [0.3.1] - 2026-12-27

### Fixed

- You can import Ricoh GR III DNGs and iPhone 18 Pro ProRAW photos after Lightroom or another app has saved ratings, keywords or copyright details in them.
- You can import Canon EOS 5D Mark IV CR2s and supported Canon DNG conversions after another app has rewritten their metadata or replaced a preview.
- Nikon ZR photos marked as portrait no longer fail to open. flowstate follows the orientation saved in the file, including rotations made in other apps. This was checked on rotated copies of landscape photos, not yet on a portrait photo straight from the camera.
- Retrying an import can recover a complete copy when the destination drive rounds the file’s modification time.
- On macOS 15, a click on a slider’s number could send what you typed to the photo as a star rating. The number now always gets it.

## [0.3.0] - 2026-12-27

### Before you update

- In 0.2.0, choose **File → Back Up Catalogue…** and back up your originals separately. Older edits can look different. Export any versions you want to keep.
- Check the [seven cameras and file types](https://github.com/paulbalaji/flowstate/blob/v0.3.0/README.md#required-raw-cameras). **RAWs from other cameras no longer open.**
- When 0.3.0 updates your catalogue, it saves a dated backup beside it. To go back, open a copy of that backup in [flowstate 0.2.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.2.0). It won’t include edits made since the update.

### Added

- Support for full-size Canon EOS R6 Mark III C-RAW, uncompressed Sony α7 IV and iPhone 18 Pro ProRAW with JPEG XL compression.
- Edit supported RAWs, JPEGs, HEICs, PNGs and TIFFs without Lightroom Classic. Press V to switch between **Colour** and **Monochrome**.
- Set RAW Temp in Kelvin and adjust Tint.
- Export one photo or a batch as 16-bit **TIFFs** in ProPhoto RGB, Display P3 or sRGB, with your edits and crop intact.
- Presets sit in folders. Each shows what it changes, which profile it adapts and what it skips on the current photo.
- All photos, Picked, Rejected, Duplicates and collections show how many photos they hold.
- A Library menu for collections, folders and shooting statistics.
- Hold the eye on a Develop panel to see the photo without its adjustments.

### Changed

- Tab still hides the side panels, and Shift-Tab all panels, while the photo or grid has the keyboard. From a slider or button they move between controls, and the arrows adjust a focused slider. With **Keyboard navigation** on in macOS, Tab always moves between controls, and Option-Tab and Option-Shift-Tab hide the panels.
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
- The website now shows both workspaces, three versions of Grinnell Glacier with the Colour and Monochrome profiles, and the roadmap.
- You can follow the progress of a catalogue update. Choose **Show backup in Finder** to find the backup or **Show photos** to review photos that may look different or no longer open. The review stays available until you close the catalogue.
- Large catalogues open faster. The first search prepares results in the background.
- Presets that use Modern 01 now adjust Saturation. B&W 03 adjusts Contrast and B&W Mix. You can change those sliders after applying the preset.
- Develop, previews and exports use the same profiles. Exports start from the original, so highlights and colour can differ from the preview.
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

- RAW support outside the seven cameras. You can still rate, flag and tag these photos in your catalogue. Saved previews are marked out of date.
- Adobe profiles, Standard, Vivid and Soft in Develop. Earlier black and white edits open in Monochrome and the rest in Colour.
- Lens Profile in Copy and Sync. Automatic corrections stay on, and you can still copy manual adjustments.
- **Sharpest first** and the sharpness score. Import no longer measures sharpness.
- **File → Export Unedited TIFF**. Use **TIFF** in the Export dialog, which keeps your edits. The unedited iPhone ProRAW TIFF has no replacement.

### Fixed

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
- Presets with clipped red, green or blue curves no longer add a colour cast in the midtones when imported.
- Leica Q3 photos with odd-sized digital zoom crops and more high ISO photos from the Leica Q3 and Canon EOS R6 Mark III now open. This includes ISO 100000 on the Q3.
- Full-size Canon EOS 5D Mark IV photos converted to lossless DNG can now open.
- More Nikon ZR, Sony α7 IV and Ricoh GR III photos open, including those with missing lens corrections. Lens Corrections shows which corrections were applied.
- iPhone Bayer photos keep their other corrections when an optional lens correction is unavailable. If a required correction is unavailable, flowstate explains why the photo cannot open.
- High Efficiency Nikon files and Canon multiple exposures now say why they cannot open.
- You can now export photos, copy them from a card and back up your catalogue to exFAT and FAT32 drives.
- Sync and Paste skip white balance if an older RAW adjustment still needs its offline original.
- Sync and Paste keep each photo’s white balance when copying between RAW and JPEG, HEIC, PNG or TIFF photos. Other settings still transfer.
- A black and white profile imported on its own can now switch a photo to Monochrome.
- Older RAW Temp and Tint adjustments now start from each photo’s As Shot values. Offline photos wait until the original is back.
- On both Canons, the Leica Q3, Ricoh GR III and Sony α7 IV, noisy shadows in Develop are closer in brightness to exports. Strong edits can still differ. [High ISO comparisons with Lightroom](https://github.com/paulbalaji/flowstate/blob/v0.3.0/README.md#required-raw-cameras)
- Grid and filmstrip previews use the same Exposure and Whites adjustments for RAW photos as Develop.
- Offline photos keep their earlier previews, marked out of date. Editing one photo keeps the saved previews of copies in other projects.
- Batch edits skip RAW photos that can’t be shown. You can still flag, rate and tag them.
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
- On macOS 15, a quick click after dragging a slider or colour wheel no longer resets it.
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

[unreleased]: https://github.com/paulbalaji/flowstate/compare/v0.3.1...HEAD
[0.3.1]: https://github.com/paulbalaji/flowstate/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/paulbalaji/flowstate/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/paulbalaji/flowstate/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/paulbalaji/flowstate/releases/tag/v0.1.0
