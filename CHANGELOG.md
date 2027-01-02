# Changelog

All notable changes to flowstate are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0.0, any release can change how edits look or upgrade a project.

## [Unreleased]

## [0.20.0] - 2027-01-02

[See what changed in 0.20.0](https://flowstate.rocks/blog/0-20-0/)

### Added

- More Panasonic RW2, Olympus and OM System ORF, and Pentax PEF files can open experimentally. The Panasonic GH5S uses V5 compression, which flowstate cannot read yet.

### Changed

- Olympus ORF colour uses the camera matrix when available. Green checkerboard patterns are less visible in ORF photos, and Panasonic V4 RW2 photos show fewer isolated dark dots. Reds under warm light can look brown on some Olympus cameras, and on the E-PL1 more than in 0.19.0.
- Projects move to rendering version 13 after flowstate saves a dated backup beside the project. 0.19.0 and earlier can’t open the updated project. **After update** lists every ORF and RW2, including offline originals.

### Fixed

- Drawing film previews in **Develop** adds less processor work. In the earlier open-panel test, the first JPEG took 0.87 s of processor time, down from 5.16 s in 0.19.0. With the Profile panel folded, the first JPEG and RAW use about the same processor time as in 0.17.0. Three JPEG steps use 30% less processor time and three RAW steps use 12% more processor time.
- The fourteen film tiles share one smaller copy of the photo, or a larger one with Dehaze, and use the colour table that comes with the app. They appear together, leave out **Grain** and are skipped when out of sight. In a 20-photo test they arrived after a median 0.54 s per step, down from 0.64 s, and in 0.43 s after holding the arrow key, down from 0.97 s.
- The first export of a 32-megapixel JPEG with a film took 0.72 s, down from 1.15 s in 0.19.0. With the table ready, exporting a JPEG with a film takes about 15% less processor time in the earlier export test.
- Export no longer shows an old size for a moment when you change a setting and change it back.
- **JPEG + RAW** reports a JPEG without a RAW when a same-named RAW has a different camera or capture time and both files have that information.
- An unexpected Panasonic V6 RAW layout is reported as unsupported. Big-endian Olympus RAW files get the same size check as other RAW files, and extreme differences between their green samples are handled safely.
- **Profile** warns when flowstate skips Panasonic lens correction or opens a RAW with damaged rows. Add and Develop give a specific reason when a RAW cannot open.

## [0.19.0] - 2027-01-02

[See what changed in 0.19.0](https://flowstate.rocks/blog/0-19-0/)

### Added

- Connect an AI client to a folder you choose over MCP to preview and export photos, edit with the Develop controls, and optionally save presets.
- The installed app includes the `flowstate` command for reading closed projects, trying edits, saving presets and exporting photos. The edit guide uses the same numbers as the Develop sliders. Copy a complete edit record with `--record`.
- Before you start, Export shows roughly how large the files will be and how much space the drive has. If they might not fit, flowstate asks once.

### Fixed

- Export keeps same-named RAW and JPEG files separate when either file has no camera or capture time.
- System sleep no longer counts towards Quit’s wait for unfinished work and unsaved edits.
- In **Loupe**, the photo stays on screen while V, Undo or another edit draws the next picture. It used to disappear for a moment with large RAWs.
- **Before** no longer squeezes the photo for an instant.
- A click on a photo that has just opened zooms in straight away, even before the picture is there.

## [0.18.0] - 2027-01-02

[See what changed in 0.18.0](https://flowstate.rocks/blog/0-18-0/)

### Added

- Lay two photos over each other like two exposures on one frame of film, or like two negatives in one enlarger, with **Photo → Merge to Double Exposure…**. Choose how much each one counts, move and size the second photo, and edit the result like any other RAW. **Edit Double Exposure…** or **Edit Sandwich…** opens the two again, and **Update** writes a new file and moves your edits there.
- Check focus, sharpening, noise and grain at 100% while the whole photo stays in view. In Develop press **N** and click a spot on the photo.
- Preview twelve films on your own photo, including iPhone ProRAW, in **Basic → Profile**. Adjust Strength, Push and Film Grain, save the film in a preset or apply a matching preset on top. With Auto Sync, V hides or restores each photo’s own film and switches the rest between Monochrome and Colour. Clicking a different tile gives every selected photo the same starting settings. A Monochrome preset without a film of its own keeps a hidden film ready for V to bring back.
- On a Mac that is new to flowstate, the first window shows a sample photo and asks for an appearance. Click **Dark**, **Islands**, **Shell** or **Glow** and the window changes at once. Dark is already chosen, so Return still starts a new project.
- Open RAW files over 100 megapixels when memory allows. Import explains when a photo is too large to edit on this Mac.
- More Panasonic RW2, Olympus and OM System ORF, and Pentax PEF photos can open experimentally. The supported list covers eight cameras. In a test of 25 previously unseen photos per format, 24 RW2, 21 ORF and 8 PEF opened. Colour is estimated and can differ from the camera JPEG. Some Olympus skies come out violet. Photos from some Panasonic compacts show dark corners, because their lens correction isn’t applied yet. **Profile** warns when a file opens with damaged rows.

### Changed

- Exporting RAW photos with **Noise** is faster.
- **Merge to Panorama…** uses less memory while lining up large RAW selections for the preview.
- The close-up in the Navigator replaces the fixed preview in Detail and follows the slider as you drag, including on JPEGs. Click anywhere on the photo to choose what to inspect. Double-click to return to the focus area or centre. Press **Esc** while dragging to see the original slider value again at once. Restoring a replaced original brings back its focus point. **Z** zooms in on the spot shown.
- Raising **Shadows** reveals more of the foreground in dark RAW photos and keeps more contrast in backlit subjects.
- Projects move to rendering version 12 after a dated backup is saved beside the project. **After update** lists photos and virtual copies where **Shadows** can rise above zero, including inside masks. flowstate 0.17.0 and earlier can’t open the updated project.
- At Fit, the photo starts updating as soon as you move a Develop slider.
- At Fit, painted masks follow the slider as you drag, including on 60-megapixel photos.
- Large JPEGs open faster in Develop and use less memory to show the photo and histogram.

### Fixed

- A RAW photo looks the same at **Fit** the first time you open it and after you restart flowstate, and **Subject** finds the same mask. Single pixels used to come out slightly lighter or darker, most visibly with strong Exposure and Shadows.
- RAWs stay editable after Undo, Redo, applying a snapshot or finishing a slider drag that started before the original was read. Paste can use white balance copied before the read while the original’s frame is still in memory.
- **Locate Original** and double exposure **Update** keep a held Exposure adjustment when the RAW’s As Shot white balance finishes loading during the drag.
- Putting your Mac to sleep during a save no longer counts towards the three seconds before editing pauses.
- **Merge to Panorama…** names up to three photos that added nothing and counts any others.
- DNGs with many overlapping areas of faulty pixels open faster. Listed pixels stay out of noise measurements even when no neighbour can replace them.
- Very noisy RAW photos can keep an editable preview too, so returning to Fit can skip reading the original again.
- **Check Originals** no longer takes up several gigabytes of memory with a folder of large RAWs.
- Black and white films no longer jump in brightness when you move **Strength** up from zero after adjusting B&W Mix and tone.
- **Profile** says when only the first exposure in a multi-shot DNG is used.
- Import no longer reports unsupported 16-bit Fujifilm RAF files as damaged.
- If the list of your projects can’t be read at start, flowstate keeps it in its folder instead of saving a new one over it.

## [0.17.0] - 2027-01-01

[See what changed in 0.17.0](https://flowstate.rocks/blog/0-17-0/)

### Added

- Join overlapping RAWs from one row or several with **Photo → Merge to Panorama…**. The result is one DNG next to the first photo that you can edit like any other RAW. It keeps the colours rebuilt in clipped highlights.
- Open larger uncompressed, tiled linear DNGs when memory allows.

### Changed

- **Shooting Statistics** shows its four numbers large, with the word beside each. In every row, the outline stands for all photos and the filled part for the picked ones.
- **Shooting Statistics** counts a RAW and its JPEG as one photo in one row. It’s picked if either file is, and camera, lens and settings come from the RAW.
- Dialogues are as large as what’s in them and leave out empty space. When something in an open dialogue changes, its top edge and the control you clicked stay where they are.
- The export report shows how many photos were exported, skipped and failed side by side, with one small mark per photo for up to 18. If a photo’s RAW and JPEG are exported separately, all numbers count files. File names come before the reason, except in long lists.
- When an import, **Copy** or export has finished, its numbers stand out in the status line.
- A view without photos says how many it looked through, such as **0 of 12 photos are rejected** or **0 of 12 photos match “harbour”**, and names the filters.
- The first window shows the flowstate mark and name above **New Project…**.
- Under the histogram, focal length, aperture, shutter and ISO are easier to tell from their units.
- **Saturation** keeps skin closer to its original colour in warm light, across the photo or inside a mask. Photos you’ve already adjusted can look a little different when you open the project. Your slider values stay the same.
- Projects move to rendering version 11. **After update** lists every DNG and Sony ARW. It also lists photos with sharpening or Saturation changes and RAWs other than RAF with Noise Reduction, an ISO above 400 or no recorded ISO. Masks and snapshots count too. Each photo appears once. If you’re updating from before 0.16.0, it also lists every RAW except RAF because a project can’t tell which photos have clipped highlights.
- Export can work on several photos at once even when a batch includes a large RAW. It allows extra memory for JPEGs with edits such as Texture and Sharpening.
- A batch exports faster while you drag sliders. Scrolling through Grid or the filmstrip no longer keeps a waiting export from starting. Thumbnails get priority as soon as you return to Grid.
- Noisy Bayer RAW photos, usually taken at high ISO, show fewer dark specks in smooth areas even with **Noise Reduction** at 0. At the highest ISOs, very dark areas look slightly deeper. Fine fabric and fur can look slightly softer.
- **Noise Reduction** and **Noise** in masks leave finer grain and fewer blotches, and keep more texture in fur, foliage and fabric. They now work on what the sensor recorded, before flowstate works out colour. At the same value they clean more than before. With **Colour** at 0, **Amount** now takes out colour noise too, so those edits change most. RAF, ProRAW, linear DNG, smaller RAWs, JPEG, HEIC, PNG and TIFF photos keep the earlier noise reduction.
- At the highest ISOs of the Leica Q3, such as 100,000, yellow and green keep more of their colour, and blacks get darker and less violet. flowstate used to take part of the noise for dead pixels and put brighter ones in their place.
- With a 16 GB limit and Noise at 0, exporting 20 RAWs from six cameras took 2.21 s instead of 4.45 s. While dragging Exposure on another photo, the same batch took 6.36 s instead of 19.5 s. Peak memory for the batch on its own rose from 730 MB to 1,378 MB.
- With Noise at 50, exporting 20 full-size JPEGs from 60 MP Leica Q3 RAWs took 8.59 s instead of 3.99 s on a Mac with 48 GB, 8.56 s instead of 6.40 s with a 16 GB limit and 12.1 s instead of 6.50 s with an 8 GB limit.
- With Noise at 50, exporting a single 60 MP Leica Q3 photo at ISO 100,000 took 701 ms instead of 387 ms.
- On that photo, the first move from Noise 0 to 40 at Fit took 417 ms instead of 4.79 ms. Peak memory for that first change, including opening the photo, rose from 517 MB to 903 MB. While dragging Noise, the peak rose from 583 MB to 878 MB.
- At Fit on the same photo, the 95th percentile for drawing a change to Noise rose from 3.9 to 5.6 ms, and from 3.3 to 6.2 ms in a mask. With Noise at 50, the same measure for Colour rose from 19.1 to 44.7 ms.
- Very dark areas at high ISO can get darker once you use Noise Reduction, because noise no longer lifts them.
- Dark greens can look less strong than before with Noise Reduction. flowstate drew them too strong on some cameras, such as the Canon EOS 90D.
- Sharpening brings out less noise in skin, skies and walls and leaves a fainter rim along sharp edges. Photos with sharpening can look different at the same Amount.
- **Detail** and **Contrast** no longer show under Noise Reduction for RAW photos that use the new one. Their values stay in your photos, presets and copied settings.
- The first time you use Noise on a photo, flowstate reads the original again. If its drive is away, the photo stays on screen and a label says that Noise is approximate or still the earlier one. If the photo can’t follow while you hold the slider, the slider goes back to the last value you saw. A quick release keeps the new value, and the label says **Showing the earlier Noise** until the drive is back.
- With the filmstrip open, Grid finishes showing edited RAW photos sooner after **Sync** or applying a preset.
- JPEG, HEIC, PNG and TIFF photos open faster in **Develop** and use less memory while they do.

### Fixed

- Typing a filename prefix as soon as Export opens no longer loses the cursor after the first letter.
- VoiceOver no longer repeats “folder” in **Find Originals**.
- **Undo** and **Redo** put the white balance eyedropper away before your next click.
- With Auto Sync off, you can finish typing a number if another selected photo moves out of the folder during **Locate Original**.
- Opening a project while a drive disappears no longer shows an error. The photos say Offline.
- At Fit, JPEGs, HEICs, PNGs and TIFFs now show sharpening applied before the photo is reduced, as on export.
- Fixed dark or coloured dots in clear skies at 100% in DNGs that mark dead pixels, even when a whole corner of the sensor is black. Merge existing panoramas again to see the fix. Leica Q3 photos also open when the camera lists a whole block of dead pixels or the list is damaged.
- You can close **Shooting Statistics** as soon as it opens, even while it counts photos.
- A long folder name no longer cuts off the number beside it in **Shooting Statistics** or before you replace existing files.
- An open menu marks one choice and no longer draws lines around all of them.
- Some Sony ARWs, including photos from the original α7, show less colour fringing along high-contrast edges. flowstate now uses the shorter correction table recorded by the camera.
- Sony ARWs open even when the colour fringing correction would read past the edge of the photo. **Develop** skips it and shows a warning.
- **Lens Corrections** now reports when flowstate corrected colour fringing in a Canon EOS R6 Mark III CR3. A neutral table no longer counts as a correction.
- **Check Originals**, **Locate** and **Try Again** recognise DNGs over 256 MB after a change to their metadata.
- The info overlay ends without an empty line on photos that have no camera settings.
- Reopening **Import** straight after **Copy** leaves the photos just verified unticked, even while the project is still being checked.
- Fine colours in Grid and the filmstrip no longer fade with repeated visits. Undo can restore a saved preview still in memory even with the drive disconnected.
- When another file replaces a RAW, Grid and Develop stop rereading it and tell you when an edit was skipped. When the original returns, you can edit it again without reopening it. The next saved edit clears the warning. **Locate Original** still keeps an edit in progress.
- At **Fit**, JPEG and TIFF previews follow the slider, Escape and Undo while the drive is slow to answer.
- If saving pauses editing, flowstate tells you when to try **Undo** or **Redo** again, including in full view.

## [0.16.0] - 2027-01-01

[See what changed in 0.16.0](https://flowstate.rocks/blog/0-16-0/)

### Changed

- Lamps, sunsets and bright skies keep more colour in most RAW photos when one or two colours clip. This works on Bayer RAWs with a recorded white balance. It skips DNGs that already have all three colours at each pixel and any file where flowstate had to guess the white balance. Before, those areas turned grey or pink, most visibly with a lower **Exposure** or **Highlights**. Where all three are clipped, the photo stays white at **As Shot**. Another white balance tints it like the area around it.
- Projects move to rendering version 10. **After update** lists every RAW except RAF, because a project can’t tell which photos have clipped highlights. Your adjustments stay the same.
- **Copy** finishes sooner because RAWs start with their camera preview. On a 48 GB Mac, copying 100 RAWs took 5 seconds instead of 11. With a 16 GB limit it took 7 seconds instead of 17. The last full preview took longer, from 11 to 20 seconds at 48 GB and from 17 to 31 seconds with the 16 GB limit. Total processor time through the last preview rose by 13% and 17% respectively. You can rate, edit, export or import again in the meantime. If you quit, open another project or disconnect the drive, reading goes on when you’re back. If a RAW can’t be read, the report names it, its thumbnail keeps a warning and the photo keeps its rating.
- Checking a card against a connected drive takes longer when the project has no camera serial numbers. Recognising 1,000 photos took 2.38 seconds instead of 1.87 on the 48 GB Mac.
- On a RAW with a gradient mask, **Texture** at 100% draws 2.1x faster as you drag it, or 1.2x faster with sharpening on.
- At 100%, dragging **Vignette** draws the enlarged preview 4.2x to 4.4x faster on a RAW with a gradient mask, Texture, Clarity, Dehaze, noise reduction and Glow.
- At Fit, the three **Colour Noise** sliders took about 1 ms longer per step on a 60 MP Leica Q3 RAW at ISO 100,000. On the 48 GB Mac, 95% of draws while dragging **Amount** finished within 17.5 ms, up from 16.4 ms.

### Fixed

- Blown lamps, skies and windows no longer turn pink in photos from many Canon EOS cameras at certain ISOs, such as ISO 2,500 on the 5D Mark IV or ISO 100 on the 760D.
- When yesterday’s photos are still on the card but their drive isn’t connected, **Import** marks them **Offline** and leaves them unticked. Before, copying the card again added them to the project a second time. If the drive is away and the camera leaves out its serial number, Import reads the whole file first, so another photo with the same name and time keeps its tick. So does a photo with an XMP file on the card.
- Copying a card again no longer adds a second entry for a RAW or JPEG that the project already has on a connected drive, even if the other file of the pair has changed or is missing there.
- **Import** says **Up to** when it can’t tell how many photos it will copy, for example because the camera leaves out its serial number or an original in the project has changed. Before, it could leave such a photo out of the estimate and copy it anyway. Every number stays an estimate until **Copy** has compared the files.
- **Locate Original** saves an open crop, slider adjustment or stroke before reconnecting the photo, even if another file has taken the original’s place. Undo removes the edit and keeps the new path.
- Reconnecting a photo leaves a number you’re typing on another photo open if both stay selected. Turning on Auto Sync before saving a crop includes the reconnected photo.
- In Develop, editing shortcuts leave all selected photos unchanged when the photo on screen is offline.
- Grid retries a failed JPEG preview on the next check and again if the file changes.
- On a RAW photo with a repair, each click with the eyedropper no longer leaves 34 MB of memory in use until you quit.

## [0.15.0] - 2026-12-31

[See what changed in 0.15.0](https://flowstate.rocks/blog/0-15-0/)

### Changed

- Export starts writing sooner after you press Return.
- Full-size RAW exports with masks, Glow, Grain, Heal or straightening finish sooner and need less memory.
- One RAW with Texture, Clarity, Dehaze and noise reduction exports sooner. A batch takes about half the processor time, but on a 48 GB Mac with Develop open 19 of them took 3.53 seconds instead of 3.15.
- Opening the report while a photo exports needs more memory. For one RAW from a Ricoh GR III, the peak rose by 9%.
- An export stops sooner when you press **Stop**.
- Sharpened RAW photos settle faster as you pan at 100% or 200%.

### Fixed

- After **Stop**, only photos an export didn’t finish say **Not exported**. Before, some finished ones did too.
- **Stop** after the last file no longer says an export, **Copy** or **Add** was cancelled.
- **Stop** says **Stopping…** until the job has ended, then reports what it finished. Before, it could blame a drive that was fine while a large photo was still opening, and leave out the report.
- If you click **Stop** while a job waits for a drive that doesn’t answer, the message says how many photos are done, **Copy** lists the ones it checked, and the rest of an export says **Not exported**.
- A photo added at the path of one you removed no longer inherits its **Not exported** mark.
- If you stop **Copy** to two drives between the two copies of a photo, the report says it’s only on one drive.
- An export report shows its photo again after **Check Originals** accepts a DNG with a new rating.

## [0.14.0] - 2026-12-31

[See what changed in 0.14.0](https://flowstate.rocks/blog/0-14-0/)

### Added

- In Compare and Develop, the first zoom to **100%** can start at the focus area recorded in a Canon EOS CR2 or CR3. Click the photo to choose your own spot.

### Changed

- Rate and edit the first checked photo while **Copy** continues. More photos appear in **Grid** as they’re checked.
- On Macs with at least 16 GB of memory, **Copy** opens RAWs sooner on the internal drive, even on cards with JPEGs too.
- JPEGs appear sooner in **Grid** when you add a folder.
- Save RAW previews faster when the preview cache is full.
- Export JPEGs faster below 100% quality, especially with a file size limit.
- Pan faster at **100%** after straightening a photo.
- Full-size RAW exports start writing sooner.
- Develop maps colours faster.
- Edited RAWs appear sooner in **Grid** on Macs with 16 GB of memory.
- Step through photos faster at **100%** and **200%** in Loupe on Macs with at least 16 GB of memory.
- Exporting two RAWs as JPEGs uses less memory.

### Fixed

- If you stop **Copy** or a drive disconnects, the report counts saved photos and lists checked copies still waiting to be added.
- Retrying **Copy** with the drives swapped or just the backup keeps your edits. If you stopped halfway through adding a RAW and JPEG pair, flowstate keeps them together when the original folder and filename are available.
- Import opens JPEGs with lossless coding, including files without a smaller preview.
- **Try Again** in Export keeps a DNG after **Check Originals** accepts a change to its metadata.
- **Try Again** and **Show in Library** skip a different photo that has taken a removed photo’s place, even after **Locate Original**.

## [0.13.0] - 2026-12-31

[See what changed in 0.13.0](https://flowstate.rocks/blog/0-13-0/)

**Back up each project before updating.** Your edits stay as you saved them, but some RAW photos look slightly different. Choose **Show photos** to review them in **After update**. To go back to 0.12.0, open a copy of the dated **before v9** backup. It won’t include later edits.

### Added

- Import, edit and export Fujifilm X-Trans RAF photos.
- Open more Nikon NEFs and Canon CR2s and CR3s, including some smaller mRAW and sRAW photos and EOS 90D C-RAWs.
- Check **Profile** in Develop to see when flowstate estimated white balance or skipped a lens correction.

### Changed

- flowstate is now under the [GNU General Public License](LICENSE), version 3 or later, so it can build on other free photo software and stays free itself. Versions up to 0.12.0 keep the MIT licence.
- At 100%, fine branches, wire mesh and woven cloth show fewer coloured specks in Bayer RAWs.
- Checking the colour of nearby pixels takes longer. On an M5 Pro, preparing a Sony α7 IV RAW went from 94 to 102 ms and a Leica Q3 RAW from 118 to 126 ms. At ISO 100,000 the Q3 went from 137 to 146 ms.
- After we let go of Exposure, the photo at Fit took 176 ms to sharpen, up from 163 ms. Including the move to the next photo, the wait went from 185 to 198 ms.
- Redrawing six edited RAWs in Grid took 931 ms, down from 1,027 ms. Opening a RAW at Fit and exporting JPEGs took about as long as before.
- Bright blue skies look less violet in Nikon photos. More Canon photos use the lens corrections in the file, reducing red and cyan fringes near the edges of some CR3s.

### Fixed

- Develop no longer shows an older edit over the latest one when you uncover the window.
- Shadows look less purple in Leica Q3 photos with missing ISO. Develop leaves out the ISO number when it can’t read it or two readings disagree.
- More RAWs open after another app saves changes to the file. Some Fujifilm photos that opened sideways or with the wrong white balance now open correctly.
- Import catches damaged RAWs that could look green, washed out or wrongly cropped. Develop only suggests a file is damaged if a check found a problem.
- Bright colours no longer turn dark in some reduced Canon CR2s.
- A RAW and JPEG count as one photo even if the names differ in case. Try counts skipped files separately.
- If you edited just the RAW, Export uses it for the JPEG, even if all you did was turn Colour Noise off. A hidden effect on the camera JPEG no longer changes that choice.
- If you edited both files, Export and Export Again count the photos that will use the JPEG and skip the RAW edits. Choose **Show in Library** in the results to find them.
- If you change either file after a failed export, **Try Again** uses the latest edits to choose between the RAW and the JPEG.
- **Try Again** follows photos you reconnect and skips photos you’ve removed from the project.
- The line below the Export preview shows which file gets each name. Removing a file updates the count and names.
- In a small window, the full Limit to menu in Masks and the note about what’s saved with each JPEG in Export stay in view.
- In Detail, the Colour slider stays visible at zero when Noise Reduction is folded.


## [0.12.0] - 2026-12-30

[See what changed in 0.12.0](https://flowstate.rocks/blog/0-12-0/)

### Changed

- **Masks** sit in a row above their sliders, leaving the photo clear. The smallest window shows five whole sliders. Point at a thumbnail to see the area it covers. At **Fit**, drag on the photo to draw your first linear gradient.
- On Macs with at least 24 GB of memory, **Copy** can open up to three files at once from the internal drive, or four with 36 GB or more. This uses more memory. In our test with 92 RAWs and one JPEG, the first photo took about as long to open in Develop and the last took about half the time.
- **Import** and **Library** count a RAW and JPEG pair as one photo and two files. One tick selects both in Import. If the project already has one file, **Add** brings in the other.
- Photos in **Import** and **Try** grow to fill each row, with more room for filenames.
- **Import** shows **Choose files or folders…** once and names the drive you’re waiting for.
- **Second copy** warns you if you choose the same drive as the source or the first copy.
- **Export** suggests an **Exports** folder beside the project the first time. It creates the folder when you click **Export**.
- **Export** counts existing files before you start. If a file fails, the report opens when you’re free and you can return to it after **Show in Library**.
- The **Colour Noise** sliders are faster on RAW photos at **Fit** and **100%**.
- Develop prepares Leica Q3 RAWs faster at very high ISO.
- At **Fit**, Develop can keep opening a RAW while you drag a slider. When you adjust a painted mask with **Follow edges** on, it can reuse the open RAW.
- Grid and the filmstrip select photos as soon as you press the mouse button. You can hold a ⌘-click or drag several selected photos into a collection.
- **Fit**, **100%**, **200%**, **Heal** and **Clone** highlight the current choice.
- When you update a project, you can see the backup date.

### Fixed

- Switching on **Follow edges** after painting no longer crashes flowstate on the next stroke or when you reopen **Masks**.
- The mask overlay and pins stay visible while the full preview loads.
- In **Glow**, Develop headings have as much room as in **Dark**.
- In a narrow Library window, **Before** and both panel buttons stay visible in Loupe, even with **Try** in the toolbar.
- **Import** checks the space needed on each drive again when you connect or disconnect a drive.
- **Import** recognises matching undated photos on both drives and reports a second copy only when both drives received photos.
- After opening a file over 128 MiB on its own, **Add** can resume opening several files at a time from the internal drive.
- **Add** reserves enough memory to open a DNG or ARW when it needs the full photo to find its size.

## [0.11.2] - 2026-12-30

[See what changed in 0.11.2](https://flowstate.rocks/blog/0-11-2/)

### Fixed

- Export, Try and Grid could get stuck on large photos with **Masks** open and **Limit to** set on an 8 GB Mac, or if another drive stopped responding on an 8 or 16 GB Mac.
- Grid and the filmstrip no longer show the edited symbol on untouched RAW photos.
- In **Islands** and **Shell**, the window buttons now have as much room on the left as above them, and **Islands** has a straight title bar.
- On macOS 15 and 26, double-clicking the top bar could zoom the window and immediately put it back.

## [0.11.1] - 2026-12-30

[See what changed in 0.11.1](https://flowstate.rocks/blog/0-11-1/)

### Fixed

- In **Shell** and **Glow**, flowstate no longer quits if macOS can’t prepare the light around the photo.
- If the preview fails to load once, the panels try again without waiting for you to select another photo.

## [0.11.0] - 2026-12-30

**Back up each project before updating.** This update saves one dated **before v8** backup beside the project. Older versions can open a copy of that backup. It won’t include later edits.

[See what changed in 0.11.0](https://flowstate.rocks/blog/0-11-0/)

### Added

- Three new appearances in **View → Appearance** and **Settings**. **Islands** keeps the panels apart. **Shell** puts the controls on one continuous frame. In **Glow** the photo lights the panels. **Dark** stays the default. Photos and exports don’t change.
- **Limit to** narrows a Brush, linear gradient, radial gradient or Subject mask by brightness or colour. Set two brightness limits or sample up to five colours on the photo. Choose **Off** to keep the mask without the limit.
- Open Bayer and linear DNGs from more cameras. Metadata says when we haven’t checked the camera.
- Open compressed RAWs from the original Sony α7, including APS-C crops. Its colour is provisional. ARWs from more Sony cameras open with estimated colour.
- Develop tells you when it estimated colour or exposure.

### Changed

- The Navigator outlines the part you see when you zoom in to develop a photo. In Grid, Compare, Export and the filmstrip, the current photo has a rim that matches the appearance.
- Import shows larger ticks and a stack for photos already in the project. Export marks the current proof with an eye, shows each result and puts a skip symbol over skipped photos.
- Drag the Masks panel near a corner of the photo area to snap it into place.
- In Sharpening, **Masking** is now called **Edge mask**.
- You can keep editing and undo changes while the project saves. After half a second, **Saving…** shows how many changes are waiting. Editing pauses at eight changes or three seconds, whichever comes first. You can still browse and zoom. If a save fails, **Try Again** saves the changes in order.
- Ricoh GR III RAWs open faster in Develop.
- Releasing a slider and moving to the next photo redraw less of the window.
- Lowering Exposure in Basic or a mask deepens mid-tones and keeps more colour in bright skies on JPEG, HEIC, PNG and TIFF photos.
- With Colour under Noise Reduction on, RAWs taken at very high ISO show fewer coloured patches on skin and cloth. Black hair and clothing look less purple. At Fit, the preview takes longer to update as you drag the Colour noise reduction sliders because it also corrects colour casts in deep shadows. On a 60 MP RAW, the slowest steps took 21.6 ms, up from 15.8 ms.
- iPhone ProRAW photos edited before 0.10.0 now use the new Colour profile and will look different. Your adjustments and snapshots stay as you set them. Open a copy of the backup with your previous version of flowstate to see the old colours.
- **After update** lists photos and virtual copies that may look different, even when their drive is away. For RAWs with Colour Noise on, it uses ISO 6,400 as a guide.
- **Auto** white balance reads the whole photo, even after you crop or straighten it. Existing edits keep their Temp and Tint.
- RAW copies carry the time you corrected in **Adjust Capture Time…**. Your originals don’t change. Export names any copies it left unchanged because the time was missing or couldn’t be updated.
- Export can save new files while another drive in the same project sleeps. You can cancel while flowstate checks the destination.
- Full-size RAW exports can use less memory while you edit at Fit.
- Lightroom presets and catalogues can hold Transform settings that would move the wrong edge or leave empty corners in flowstate. These are now named and left out. Existing edits keep their framing.

### Removed

- **Include edits for Lightroom** in Export. 0.10.0 is the last version that writes these edits. Copies you exported earlier stay as they are. To take a finished photo into any editor, export a 16-bit TIFF. You can still import a Lightroom Classic catalogue.

### Fixed

- Labels in Library and Develop fit even in the smallest window.
- Import and Export no longer say a missing original has changed.
- When you save an export preset, you can type its name straight away. Escape cancels just the name.
- Import estimates copies for each drive from file names, sizes and camera details. **Up to** marks photos without a capture time. Copy checks the files and available space before writing.
- **Copy** can restore a missing original from the card to its old folder and keep your edits. It also recognises undated JPEGs and tells you when it restores an XMP file.
- VoiceOver gives slider values to the same precision as the number beside each slider.
- Import shows the destination folder below **Second copy…**.
- The message after Add clears on your next click or key.
- **Track Folder** picks up photos added just as tracking starts.
- Export groups skipped files by reason. An existing filename no longer means the photo was exported before.
- **JPEG + RAW** no longer counts a JPEG as missing its RAW when you export both from the same folder.
- **Show in Library** scrolls to the photo that failed to export.
- The export report opens on the first click when you come back to flowstate.
- Bright blue skies in Sony α7 IV RAWs keep their cyan and may look a little lighter in Develop and export. **After update** lists all RAWs from this camera.
- Bright white signs and lamps in RAWs show fewer pink specks.
- Lightroom catalogue imports follow the orientation of turned and mirrored photos, including their crops and offsets. They keep turns made in Classic when the original is available.
- Saved presets and copied settings keep each photo’s framing when a change to Rotate, Scale or offsets would zoom in to fill the corners. Scale below 100 works when all four corners of the crop fit.
- With **Auto Sync**, turning a selection turns each photo by the same amount or tells you which settings were left out.
- **Replace** protects moved originals even if you stopped Add after rating a photo, and linked originals if their folder moves after you confirm the export. If flowstate can’t identify a RAW, it leaves the file in place and suggests **Number**.
- You can type as soon as a name or folder field opens. The name of a mask stays with its photo when you switch photos or masks. A quick Backspace after Return edits the name instead of deleting the mask.
- An error keeps your selection and any letter you’re composing. Tab moves between its buttons, Space presses one and ⌘C copies the message.
- A damaged or incomplete RAW no longer makes a supported camera appear unsupported.

## [0.10.0] - 2026-12-29

**Back up each project before updating.** Choose **File → Back Up Project…** in 0.9.0 and back up your original photos separately. Once 0.10.0 updates a project, 0.9.0 can’t open it. Before the update, 0.10.0 automatically saves a dated **before v7** backup in the same folder as the project. To go back, open a copy of that backup in 0.9.0. It won’t include later edits.

[See what changed in 0.10.0](https://flowstate.rocks/blog/0-10-0/)

### Changed

- ProRAW photos from the iPhone 18 Pro start closer to the phone’s picture. Bright areas keep more detail when you raise Exposure. Edited photos and snapshots keep their colours. Auto tone, Auto white balance and the eyedropper use those colours too. If Profile says **(earlier)**, choose **Colour** for the new starting point with your edits, or **Reset** to start again.
- After **Copy** checks the files, Grid selects the first new photo as it opens. Start editing while the rest open. Import keeps multiple selections, selections you make during import and the photos shown in Export.
- With **Second copy**, flowstate can write to the second drive while checking the first. It still reads back every file on both drives.
- **Add** shows and checks the first photo while reading the dates of the rest. Earlier shots join the end of Grid until you sort by **Capture time** again or switch collections. On Macs with at least 16 GB of memory, Add can read several photos at once from the internal drive even when some are already in the project.
- On Macs with at least 24 GB of memory, **Copy** can open two checked RAWs at once from the internal drive. While you drag a slider, it waits for both to finish before opening another.
- Grid fills sooner with JPEGs and HEICs. It limits how many originals it reads ahead. Other photos can appear while one loads slowly. Switching between JPEG and JPEG + RAW keeps the preview on screen when both show the same photo.
- Large JPEGs open faster at Fit. Macs with Metal can also use the graphics chip for HEICs, PNGs and TIFFs, except for 16-bit files without an alpha channel.
- After a batch exposure change, Grid finishes high ISO RAWs sooner and uses less processor time, but peak memory rises because Macs with at least 24 GB of memory can work on several full-size photos at once. When the preview folder fills up, Grid makes room for several small previews together.
- In Loupe at 100%, flowstate checks the original while it opens the camera’s preview.
- At 100% or 200% on a lightly edited RAW, you can judge Grain and Colour Noise as you drag. Noise Reduction also keeps fine detail at 200% once the area is ready.
- At both zoom levels, linear and radial gradients keep fine detail as you adjust Exposure, colour, Texture or Sharpness, unless another edit needs the whole photo. With Brush or Subject, you see an enlarged preview until you release the slider.
- At 100% or 200%, dragging a slider takes priority over loading the filmstrip. On Macs with under 16 GB of memory, the first change to Colour under Noise Reduction can reuse the RAW you just opened.
- Changing a mask’s adjustments keeps its thumbnail. Each thumbnail redraws only its own brush strokes.
- With Follow edges off, the first Brush stroke appears sooner. Painting over a gradient keeps the parts of the mask that haven’t changed. When you move a Heal pin on a RAW, flowstate can reuse repairs clear of that pin and its source. Show Spots reuses the same preview as you drag Threshold.
- At Fit, an open RAW can reuse a saved brush stroke as you adjust the photo. With masks off, flowstate can skip the strokes when it draws the full photo.
- Large RAWs with light edits and no masks can use the graphics chip during export. Develop can update the picture while an export is running.
- Exporting RAWs with their virtual copies was faster in our JPEG test. When you save new JPEGs or TIFFs, consecutive copies can share one read of the RAW if Colour under Noise Reduction matches and none has brush strokes.
- When you export an edited JPEG at full size, flowstate can reuse the memory that holds the original picture.

### Fixed

- In 0.9.0, **Replace** could send an original to the Trash if you’d moved it in Finder and then exported to its new location. In 0.10.0, **Replace** skips a moved or linked original if its contents still match the project.
- Press Esc after an error to keep typing in Search, names, credits or keywords. The keys no longer rate or flag the photo.
- Updating a project keeps your selected photo and target collection. The notice returns after a restart until you dismiss it.
- **After update** follows moved originals and includes ProRAW photos identified later. Removing a photo no longer stops the project reopening.
- When a JPEG is offline, Loupe can show the Grid preview with your brush strokes or explain how to see them.
- At Fit, let go of Sharpening on a RAW to see the detail you’ll get in the export.
- During Add, a photo you open at Fit no longer waits behind a busy export.
- If a drive disconnects during Add, flowstate reports the missing photos together and retries failed reads when the drive returns.
- Ejecting a drive ends waits for photos opened through a symbolic link or before you renamed the drive.
- While Show Spots waits for a drive, you can still open and export other photos.
- If a project update stops partway through, flowstate reuses the backup on the next attempt if it still matches the project.
- Export checks every project folder, so it waits even for drives with no photos selected. When a photo is slow to load, Export, Add, Locate Original and Try now name the drive and let other photos load while they wait. Projects marks previews that don’t yet show your edits.
- Edits such as Paste, Sync, Auto Sync and presets no longer freeze the window while a drive looks for originals. flowstate keeps your edits and shows one count of missing originals across drives. Undo or reconnect the originals to clear it. In Try, Apply checks only the originals you included. Esc leaves without applying.
- Reopening Import straight after Add leaves the photos you just added unticked. If you rate a photo and stop Add immediately, it keeps the capture date so you can locate the original after moving it.
- When you quit during Copy, the warning counts only photos still to import. Once Copy checks the files, Grid keeps opening them even if you eject a card mounted inside another drive.
- Copy reports an XMP file that changed on the card after flowstate found a matching copy elsewhere.
- Canon EOS 5D Mark IV Dual Pixel RAWs at ISO 102400 open without a false warning that the file is damaged. Dark areas can still look purple.
- flowstate reports unsupported JPEG XL bit depths in iPhone RAWs instead of showing the wrong brightness.
- Offline iPhone 18 Pro RAWs show their saved edits, including in Projects. For unedited photos, the camera thumbnail replaces a black preview from 0.8.1.
- With Follow edges on, a RAW brush stroke stays where you painted it when you let go and export. Choose **After update** to review earlier strokes that can look different with colour noise reduction or Heal.
- If Show Spots can’t load a preview, the old spots disappear. Moving Threshold tries again.
- Checking another photo’s white balance keeps the open RAW available at 100%, even offline.
- Develop stays responsive while Grid opens RAWs on a slow drive. Returning to Grid ends the pause between slider movements. Grid, import and export keep working while you drag a slider or paint a mask.
- Crop uses the Auto Sync switch when you save. Changing collections or clicking **Try Again** keeps the photos you chose.
- Repeating a rating or flag, or leaving Crop by marking a photo, no longer adds an empty Undo step.
- Apertures in photo information, filters and statistics now read ƒ/1.8 instead of ƒ/1.79986. Apertures below ƒ/1 keep up to two decimal places.
- Resuming an interrupted move from 0.9.0 can pick up the Photos project without making a second copy. Projects you removed stay off the list.
- Before replacing a DNG, flowstate warns you about Lightroom edits saved inside it. A note saying there was no crop no longer triggers the warning.

## [0.9.0] - 2026-12-29

### Changed

- Start with **New Project…** or drop photos, a folder or a card on Projects. Choose where to save the project. Your originals stay in place.
- Earlier photos you added without naming a project are in **Photos.flowstate** in `~/Pictures/flowstate`, with **Photos Backup.flowstate** beside it. You’ll see a message if the move takes a moment. If the name is taken, look for **Photos 2**. If flowstate can’t write to Pictures, both files go in your home folder.
- You can go back to 0.7.0, 0.8.0 or 0.8.1: it opens **Photos** with your latest edits, so leave the backup alone.
- Click the project name or press ⇧⌘O to see all projects. Rest the pointer on one to see more of its photos. The largest stays put. Nothing moves with Reduce Motion or Low Power Mode on.
- Switch between Import, Library, Develop and Export in one bar. Import and Export keep unfinished choices. Drag the space between the buttons to move the window. F5 no longer hides the bar.
- Import loads visible photos first. Tab to a photographer and press Space to choose them. Select none clears the ticks without leaving Import.
- In Develop and Loupe, use ← and → to move through selected photos without losing the selection. B adds just the current photo to the target collection. Back in Grid, marks apply to the whole selection.
- In Develop, dragging the Colour slider under Noise Reduction updates the RAW preview faster at Fit.
- Export follows your Library selection. Use ← and → to check the photos, Tab to reach the settings and Return to export. File naming shows an example and the bottom line counts the files. Removing a photo in Export deselects it in Library too. Press ⌘Z before leaving Export to bring it back.
- JPEGs keep full colour resolution at every quality. New exports start at 80%. Saved settings and presets keep their quality. At 92%, files can be larger than before. Display P3 and sRGB TIFFs keep more precise colours. TIFF exports use less memory and release more of it when they finish.
- Watch progress under Export while you edit. Open finished JPEGs and TIFFs together in Finder or another app. Export Again remembers the app. Unread failures stay on the status line.

### Fixed

- iPhone 18 Pro RAWs saved with JPEG XL no longer turn nearly black after import or in exports as they did in 0.8.1. flowstate redraws previews for all RAWs from this phone once.
- If you restore an earlier project while flowstate is moving it, the restored file stays safe.
- If the project can’t be saved, flowstate asks before quitting without saving. Try Again saves the latest change on the photos you edited, even after switching collections.
- In Develop, ⌘[ and ⌘] turn all selected photos with Auto Sync on, even when Crop is closed.
- Auto Sync keeps Tint when you change Temp and keeps Temp when you change Tint. Changing just the crop angle or frame keeps the other setting. Copy All leaves each photo’s own lens correction in place.
- The status line shows how many photos skipped White Balance even when a mask warning is present.
- Auto Sync keeps the other photos’ own mask parts. Deleting an imported mask no longer removes a different mask from another preset.
- Opening Export while Add is still reading a photo no longer says the original changed.
- Flags keep the same colour across thumbnail sizes, even if the preview takes time to load. At 100%, the flag follows the part of the photo behind it. Grid, the filmstrip and filters remember Command and Shift clicks even when the Mac is busy. If a filter hides every selected photo, Export no longer picks a different one.
- Transparent areas stay white in JPEG exports larger than 4,096 pixels. If the keywords don’t fit in IPTC, the JPEG keeps them in XMP.

## [0.8.1] - 2026-12-28

### Fixed

- Scrolling or opening Projects while photos load no longer freezes flowstate.

### Known issues

- On Macs with 8 GB of memory, dragging **Colour Noise** just after you open a RAW can still be slower than in 0.7.0. A fix is planned for 0.9.0.

## [0.8.0] - 2026-12-28

Photos and exports look the same as in 0.7.0. We compared RAWs from all seven cameras. The project format hasn’t changed, so you can go back to 0.7.0 without a backup.

The times below are medians on an M5 Pro with 48 GB of memory. Expect less from a smaller or older Mac. [All measurements](https://flowstate.rocks/blog/0-8-0/#numbers)

### Changed

- **Open:** RAWs appear sooner the first time you open them. A Leica Q3 RAW takes 215 ms instead of 545, an iPhone 18 Pro RAW 150 instead of 176. In Develop, finer detail in high ISO RAWs fades in after the photo.
- **Step through:** 20 RAWs in Develop take 1.9 s instead of 9.6 once flowstate has prepared them. Both times include about 1 s of pauses. The extra previews use at most 5 GB or 10% of free space, whichever is smaller.
- **Zoom:** 100% is sharp after 193 ms instead of 604. Develop gets it ready while you pause at Fit.
- **Move around at 100%:** nearby detail takes 11 ms instead of 587 on Macs with at least 16 GB of memory, also with a gradient. With 24 GB, this can work across the photo and with Brush and Subject masks.
- **Edit:** the photo you’re editing goes first while flowstate adds and exports others. The longest wait after moving Exposure was 11 ms instead of 1.1 s.
- **Grid:** 50 photos finish 6.7 s after a preset instead of 29.8 s. After a restart, edited photos appear finished. Trying a preset on 12 RAWs takes 1.7 s instead of 5.3.
- **Export:** 20 photos take 4.4 s instead of 12.9. flowstate exports up to three at once when memory allows. Large Display P3 TIFFs use less memory.
- **Add:** 100 RAWs from the internal drive take 1.6 s instead of 5.6. Reading several at once needs at least 16 GB of memory.
- **Masks:** the overlay redraws faster as you paint on large photos. Follow Edges and switching between brushes respond faster when the full RAW is open.
- **Large projects:** ratings, single edits, Compare and flagging with Shift respond faster.

### Fixed

- A double-click on a photo opens Loupe even when the Mac is busy.
- If the graphics chip can’t finish a RAW, flowstate asks you to try again.
- A drive that’s slow to move a replaced file to the Trash no longer holds up the next export after you stop one.
- Stopping Add while a large JPEG opens no longer reports a drive failure.
- A project’s picture shows a preset as soon as you’ve seen it in Grid.
- Grid can show a saved JPEG with its brush strokes while its drive is away.
- Missing brush strokes in one project no longer hide them in another.

### Known issues

- **flowstate can freeze:** this can happen when you scroll or open Projects while photos are still loading, most likely while adding. 0.7.0 doesn’t have this problem. Fixed in 0.8.1.
- **Colour Noise on Macs with 8 GB:** just after you open a RAW, dragging this slider can be slower than in 0.7.0. We ran an M5 Pro with the limits flowstate uses for 8 GB. After the first step, the median went from 132 to 392 ms with a Leica Q3 RAW, and from 86 to 269 ms with a Canon EOS R6 Mark III RAW. A fix is planned for 0.9.0.

## [0.7.0] - 2026-12-28

### Before you update

- Export any versions you want to keep. A project with photos that 0.7.0 has opened no longer opens in 0.6.0 or earlier. flowstate first saves a dated backup beside it, with **before v6** in its name. Click **Show backup in Finder** in the message after the update to see it. To go back, open a copy of that backup in [flowstate 0.6.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.6.0). It won’t include edits made since the update.
- The backup of the Default catalogue is called **Catalogue before v6 …** and is in a hidden folder. To find it later, click the project’s name at the top left, right-click **Default catalogue** and choose **Show in Finder**. Or choose **Go → Go to Folder…** in Finder and enter `~/Library/Application Support/flowstate`.
- The new screen starts with the Default catalogue and the projects you opened recently. If one is missing, such as one on a drive that wasn’t connected, open it once with **File → Open Project…**. After that it stays on the list.

### Added

- See all your projects on one screen, each as a picture of its own photos. Click the project’s name at the top left or press ⇧⌘O. The photos are spread over the shoot. Photos that look nearly the same appear once. Picks come first and rejects stay out. Click a project to open it, or type the start of a word in its name and press Return.
- Right-click a project to show it in Finder, back it up or take it off the list. The project file stays where it is.
- Experimental: take edits to Lightroom Classic. In Export, choose **Original RAW** and tick **Include edits for Lightroom**. Copies get an XMP file with stars, credit, keywords, crop, gradients and the Develop settings both apps have. DNG copies carry them inside. A list shows what was left out. Colours look close, not identical, because the profiles differ. Transform, picks and rejects don’t come along.

### Changed

- flowstate starts with the project you had open last. If its drive isn’t connected or it didn’t finish opening last time, flowstate says so instead of opening it. It used to start with the Default catalogue every time.
- A new installation starts without a Default catalogue. Yours stays where it is and opens like any other project.
- The new screen replaces the menu on the project’s name, **Open Recent** and **Return to Default Catalogue**. The other commands from that menu are in the File menu.
- When you try a preset, the rows you can see in full load first, even after you scroll.
- Automatic lens corrections run faster on Leica Q3, Nikon ZR, Canon EOS R6 Mark III and Sony α7 IV RAW photos.
- Flags, stars and other marks no longer crowd each other in the filmstrip, Grid, Compare and Try. The flag is at the top left of the photo, light or dark to suit what is under it. The stack count is at the bottom left and warnings are at the top right. Stars are below the photo, one for each. A rejected photo is dimmed but its X isn’t.
- The status bar says which photo you are on, such as **42 of 800 photos**. The filmstrip no longer numbers its photos and Grid no longer marks cropped ones. The tooltip in the filmstrip still says both.
- After an export, photos that failed or weren’t finished have a yellow mark, so they don’t look like photos that are still waiting.
- The buttons in **Replace existing files?** look like those in the other dialogues.

### Fixed

- After an update, photos whose drive isn’t connected keep their last saved picture, with your turns, crop and other edits. Some RAW photos used to lie on their side, and some photos said **Preview unavailable** although a picture was saved. JPEGs with a brush are included, and a JPEG that couldn’t load without its drive loads once it’s back.
- The photo and Navigator stay visible when you move a slider while the original is loading or the window is covered.
- A double-click on the count of a stack opens and closes the stack. It used to open the photo in Loupe as well.
- Undo and Redo also take back the message about the change. “Applied City to 8 photos” used to stay on screen after ⌘Z.
- When you press B without a target collection, flowstate asks you to set one. The message now goes as soon as you have.
- When you try a preset that changes Exposure in a mask, **Quick preview** tells you when the highlights are still updating from the original RAW. The photo updates automatically.
- Raising or lowering Exposure in a mask on a RAW photo can change how bright skies and windows look. Previews are drawn again. Choose **After update** to review photos with saved masks that change Exposure.
- **After update** lists only the photos that look different. It used to list every edited JPEG, HEIC, PNG and TIFF. If you update from 0.4.0 or earlier, it now also lists RAW photos that Transform or Distortion crops differently.
- Presets and Lightroom catalogues with a Temp above 10,000 keep it on RAW photos. It used to be skipped.
- An exported RAW can no longer end up beside another photo’s XMP file, which Lightroom would have applied to it. flowstate skips it and says why, or adds a number.

## [0.6.0] - 2026-12-28

### Added

- Try a preset on every selected photo in Grid before you apply it. Click **Try**, choose a preset and click any photo to leave it out. ⌘Return applies it to the rest, Esc leaves everything as it was and one Undo takes the whole change back.
- Set a target collection and press B to add selected photos from any folder.
- Stack bursts after import or with ⌘G. Frames you import later can join the stack. For photos you added before this version, select the burst and press ⌘G. Open a stack with S or compare its shots with C. Pick one and reject the rest with ⌘Return, keeping earlier picks and star ratings.
- Tick **Track this folder** when adding a folder to review new photos as they arrive, including in subfolders. If you stop or quit while photos are being added, the rest wait for your review. One Undo returns a reviewed batch to the list without deleting any files. Photos you have already copied or removed from the catalogue aren’t offered again.
- Import remembers each photographer’s destination and subfolder choice in the project.
- Pick the photographer from a list of everyone in the project, with one click or ↑ and ↓. Whoever imported last comes first. If only one person in the project has used the camera, their name moves up and says so. Nobody is chosen for you.

### Changed

- Import selects a connected card and shows the destination, selection size and free space together. It doesn’t start a copy that won’t fit. Click a folder to use it.
- When a card comes back for another folder, Import leaves out the photos that the project already has. They say where they are, such as **Already in DROP 1**, and start without a tick. **Select them** ticks them all. A photo stays ticked if its drive is away, or if its original or XMP file there has changed. TIFF and PNG files always start with a tick, and Import leaves out identical ones while it copies.
- With a second copy, photos that the project already has are only copied to the drive that lacks them.
- Shift-click in Import ticks or unticks every photo from the last one you clicked.
- Eject a card from the list of sources in Import.
- Stop during a copy says how many finished copies aren’t in the catalogue yet. The next import adds them without copying again, and counts them while it checks them.
- Quitting while photos are being added asks first, as it does while they are being copied.
- Import counts the photos while it scans a folder, and says how many were already there after a copy.
- When an import stops or photos fail, you see one line for each reason instead of one for each photo.
- If a card is disconnected after copying has finished, the import goes on with the copies.
- Import says how many videos and other files it leaves out, before and after a copy.
- Each XMP file is copied right after its photo. If you stop, a photo without its XMP file counts as not copied.
- Previews take up less space. An edit replaces the preview it drew before instead of leaving it on disk.

### Fixed

- On macOS 15 and 26, you can type the name as soon as Save Preset opens. You had to click the field first.
- On macOS 15, shortcuts reach the photo again after you close Import. They used to end up in Search.
- Dark skin in many RAW photos from ISO 1600 up keeps more of its natural colour instead of turning purple or grey, and freckles, blush and lips fade less.
- In Masking, ↑ and ↓ now move a slider after you click its name. They used to choose another mask.
- Some Leica Q3 photos no longer fail to open with “Could not read this photo’s white balance.” It could happen in daylight or under coloured lamps, at any ISO. Very blue light could stop photos from the other cameras in the same way.
- Lens no longer shows the previous photo’s text while it reads the next one.
- Lens no longer asks you to connect the original of a RAW over 256 MB. flowstate can’t open files that large.
- Heal picks its source from the original RAW again. In 0.5.2 it could use a saved preview and sometimes chose a worse match.
- flowstate opens its window at every start. If you closed the window before quitting and macOS is set to keep windows, it used to start without one.
- Strong blue and violet light, as from stage lamps and LED signs, no longer turns black in RAW photos, at any ISO. It can still look darker than in the camera’s JPEG. Previews of all RAW photos are drawn again once, as you scroll to or open them.
- At high ISO, Loupe could keep a slightly noisier preview than the photo shows in Develop, if the grid drew it first.

## [0.5.2] - 2026-12-27

### Fixed

- An edited RAW photo whose drive is disconnected shows a preview with most of its edits again, marked **Preview out of date**, instead of **Preview unavailable**. Exposure, white balance, noise reduction and repairs come back with the drive.
- In rare cases, flowstate quit when a drive with RAW photos went away at the wrong moment: while opening a photo with **Profile** showing in the Lens panel, while copying to that drive, or while using **Locate Original…** for a photo that was never fully added.
- On macOS 15, a file on a damaged card that claimed an impossible size could make flowstate quit in Import. It now has no thumbnail.

## [0.5.1] - 2026-12-27

### Fixed

- On macOS 27, Esc and ⌘Z now cancel a drag on a slider, the tone curve or a colour wheel, and ⌘Q saves it and quits. In 0.5.0, keys did nothing until you let go.
- On macOS 27, keys work as soon as you press in the photo with Crop, Heal, a brush or a gradient. In 0.5.0, they did nothing for about half a second.
- With scroll bars that always show, as with a mouse, **Tone Curve** and **Detail** no longer make flowstate hang at certain heights of a tall window. In 0.5.0, one processor core stayed busy and sliders stopped responding.
- When you type a number and then drag another slider, ⌘Z undoes one at a time.
- In Heal, switching apps while you hold **Threshold** brings back its earlier value.

## [0.5.0] - 2026-12-27

### Before you update

- In 0.4.0, choose **File → Back Up Catalogue…** and back up your originals separately. Export any versions you want to keep.
- Opening a catalogue in 0.5.0 updates it, and 0.4.0 can’t open it afterwards. flowstate first saves a dated backup beside it. To go back, open a copy of that backup in [flowstate 0.4.0](https://github.com/paulbalaji/flowstate/releases/tag/v0.4.0). It won’t include edits made since the update.
- Photos with **Distortion** above 0 now crop in slightly, where 0.4.0 left empty edges. Rotate, offsets and Scale below 100 in **Transform** can also crop differently. Check these photos yourself, because **After update** doesn’t list RAW photos for this change.
- If you skipped 0.4.0, read [its notes](#040---2026-12-27) too.

### Added

- Masks with linear and radial gradients. Draw them on the photo, add, subtract or intersect them, and give each mask its own sliders. Open Masking with ⇧W, or start a gradient with M or ⇧M. The list floats over the photo, where you can move it or fold it into a strip.
- Paint masks with Brush. Change Size, Feather and Flow, follow clear edges or hold Option to erase. Undo removes one stroke at a time.
- Linear and radial gradient masks in Lightroom XMP presets now apply, next to the masks already on the photo. The preset panel names any mask it cannot draw yet.
- Select the subject in one click on your Mac. The selection follows crops, rotation and export. Sync and Paste skip masks when the source includes Subject.
- Press Q in Develop to heal or clone small spots. Paint over dust, adjust the source or use Show Spots to find marks. A repair stays in place when you crop, turn, straighten or use Transform.
- Straighten buildings in Develop with **Transform → Auto** or draw two to four guides. Adjust Vertical and Horizontal by hand. The crop trims empty corners. Lightroom imports now use the selected Upright correction when the result is saved.
- Import Lightroom virtual copies with their own names, ratings and edits. Reconnecting the original brings its copies back too.
- Choose **File → Import Lightroom Catalogue…** to review and add folders, stars, flags and ordinary collections from Lightroom Classic 16.1. Originals stay in place. Undo the whole import in one step.
- Bring supported Lightroom edits across, including crop and straighten. Unedited RAWs start with Colour noise reduction at 25, just as they do with Add. In Develop, open Presets to see what changed or stayed in Lightroom. Import again to pick up missing edits without replacing your own.
- Combine up to five glows in Develop: Diffusion, Bloom, Halation, Motion and Streak. Each has its own controls and can be switched off without losing its settings. Presets, Copy and Sync include them. Auto Sync changes only the same glow on each photo.
- On the website, a Features page shows Compare, masks, Heal, Glow, grain, presets and the Lightroom import on real photos.

### Changed

- An unfinished repair is kept when you go to another photo, tool or project, or quit, as a crop already is.
- Compare finished photos while Add continues. Export reuses your last settings and folder when available.
- JPEGs and TIFFs now include the capture time shown in Library, including any correction. Photos without a capture time stay undated.
- At 100%, a cropped, turned or transformed RAW photo now stays sharp while you drag Exposure, white balance, curves, colour, Texture, Sharpening, lens, Transform or vignette sliders. With Highlights, Shadows, Clarity, Dehaze, noise reduction or grain in use, most of these still show a softer picture until you let go, with or without a crop.
- Auto tells you when the photo is already balanced. Empty folder lists disappear and counts use the singular for one item.
- Copy and Sync start with changed settings except Heal, Masking and Crop & Rotation. Tick Heal or Masking to add repairs or masks once without replacing existing work. Auto Sync leaves repairs alone.
- On large selections, it’s faster to apply stars, flags and presets, paste or sync settings, and undo these changes.
- Large catalogues and projects open faster, especially with many folders and collections.
- The grid responds faster to stars and flags after scrolling through a large catalogue.
- Transform still honours saved Rotate, Aspect, Scale and Offset values. It shows these values only when used and removes their sliders.
- Add saves thumbnails and larger previews in the background so Grid scrolls faster. Loupe uses less memory at 100%, prepares nearby photos as you browse and says **Camera preview** when it shows the camera’s colours.
- The first search in a small catalogue shows results without briefly clearing the grid. Clearing the search is faster too.
- On the website, releases, the roadmap and the install steps now have their own pages.
- Choosing another photo while you hold a slider keeps the adjustment as its own Undo step. Switching to another app still cancels it.

### Fixed

- Quitting while photos export or copy from a card asks first and says how many are left. If you quit anyway, finished photos stay and flowstate takes up to ten seconds to remove the half-written one. After a crash, the next export to the same folder clears half-written files, except on network drives. An empty hidden file can stay behind. Closing the window no longer cancels an export or import.
- **Help → flowstate Help** opens the guide on GitHub.
- A number you typed into a slider is kept when you quit before pressing Return.
- Undo after Paste, Sync, a preset, Auto or Reset keeps the edit you were making. Undo again to remove that edit.
- If a drive disconnects while you are editing, the catalogue keeps the adjustment you started.
- Leica Q3 photos taken at high ISO no longer fail to open as damaged when a few dead pixels sit at the edge of the sensor.
- A few original CR3 photos from the EOS R6 Mark III no longer fail to open as unsupported.
- Healed and cloned spots stay repaired while you paint a mask.
- Pasting or syncing the same Heal spots again no longer adds them twice.
- Undo while you drag a crop, a mask or a repair cancels just that drag. Releasing the pointer keeps other edits that arrived while you were drawing. On macOS 27, keys do nothing until you let go of a slider, the tone curve or a colour wheel. Undo then takes back the whole drag.
- Moving on, saving settings or exporting keeps the last stroke even while its preview is still drawing.
- Export, Copy, Sync and Save Preset use the settings you see when you confirm, even if Subject finishes after the dialogue opens.
- Snapshots and recovered exports keep painted and Subject masks. Personal presets carry them between catalogues. If a mask is missing, its name appears and the other adjustments still apply.
- Older catalogues remember which way up a photo goes once Develop or Export has checked the original.
- Pasting a crop no longer skips photos just after reconnecting them or moving their folder. Export uses the known orientation when choosing between a RAW and its JPEG.
- Export tells you to start again if a drive returns without a usable destination folder.
- A single click in the filmstrip or grid selects the photo immediately. Double-clicking in the grid still opens Loupe.
- On macOS 15, a click on a slider’s name chooses it for + and − again, and a double-click resets it.
- Quick clicks on different sliders no longer reset one of them. ⌘Q works while you type a number.
- VoiceOver in Compare skips photos and loading messages outside the visible selection.
- Lightroom catalogue imports no longer report a skipped correction when Upright was off.
- Lightroom import counts edits without a photo and photos without a matching original. It warns about damaged catalogues and skips mismatched and duplicate files.
- Lightroom presets and catalogue imports keep the original tone curve between the first and last points.

## [0.4.0] - 2026-12-27

### Before you update

- In 0.3.1, choose **File → Back Up Catalogue…** and back up your originals separately. Export any versions you want to keep.
- RAW photos can look different if they have grain, changes to Highlights, Shadows, Whites or Blacks, or a crop together with Transform. Choose **After update** to see which ones. Edited JPEGs, HEICs, PNGs and TIFFs with a crop and Transform can change too.
- When 0.4.0 updates your catalogue, it saves a dated backup beside it. To go back, open a copy of that backup in [flowstate 0.3.1](https://github.com/paulbalaji/flowstate/releases/tag/v0.3.1). It won’t include edits made since the update.

### Added

- Press **C** in Library to compare two to six photos side by side and pan them together at 100%.
- Press **R** to crop freely, turn the photo or draw along the horizon to straighten it.
- Drop a JPEG or TIFF on the window or choose **File → Find Exported Edit…** to recover the settings saved with that export in your catalogue.
- Press ⌘' to make a virtual copy with its own edits and no second file.
- Save your own presets and preview presets, profiles and grain before applying them.
- Choose Standard, Speckled, Coarse or Night Colour for film grain.
- Reopen a project at the same photo with your filters, sort order and place in the grid.
- Choose **Second copy…** during import to check each copy against the card.
- Save export presets, repeat the last export settings with **Export Again** or retry just the unfinished files.

### Changed

- Supported RAW files from all seven cameras open at any ISO, even when the camera didn’t record it.
- RAW photos open and export faster, and tight crops show more detail at Fit when you finish dragging.
- New RAW photos start with **Noise Reduction → Colour** at 25 while existing photos keep their settings.
- A crop now stays in place when you use Transform, as in Lightroom.
- VoiceOver can adjust Develop sliders, colour wheels and tone curves, and the controls are easier to see.
- Press ⌘N for a collection in Library or a snapshot in Develop, and ⌥⌘N for a new project.

### Removed

- Import no longer adds automatic subject labels.

### Fixed

- Keep editing and exporting a supported DNG after a metadata change if flowstate can verify that the picture is unchanged.
- Transparent areas in HEIC, PNG and TIFF photos stay white in previews.
- **Add** flags incomplete progressive JPEGs before you try to export them.
- When you import, export or reconnect photos, flowstate recognises unchanged files even if an exFAT or FAT32 drive rounds the file times.
- If flowstate can’t tell whether you reconnected the same drive, it asks you to start the export again.
- If a full, disconnected or read-only drive stops you saving a rating or edit, flowstate names the drive and keeps the last saved values.
- An interrupted catalogue update leaves the previous catalogue intact.
- Develop waits for the original before accepting edits you can’t see on an offline preview.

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

[unreleased]: https://github.com/paulbalaji/flowstate/compare/v0.19.0...HEAD
[0.20.0]: https://github.com/paulbalaji/flowstate/compare/v0.19.0...v0.20.0
[0.19.0]: https://github.com/paulbalaji/flowstate/compare/v0.18.0...v0.19.0
[0.18.0]: https://github.com/paulbalaji/flowstate/compare/v0.17.0...v0.18.0
[0.17.0]: https://github.com/paulbalaji/flowstate/compare/v0.16.0...v0.17.0
[0.16.0]: https://github.com/paulbalaji/flowstate/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/paulbalaji/flowstate/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/paulbalaji/flowstate/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/paulbalaji/flowstate/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/paulbalaji/flowstate/compare/v0.11.2...v0.12.0
[0.11.2]: https://github.com/paulbalaji/flowstate/compare/v0.11.1...v0.11.2
[0.11.1]: https://github.com/paulbalaji/flowstate/compare/v0.11.0...v0.11.1
[0.11.0]: https://github.com/paulbalaji/flowstate/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/paulbalaji/flowstate/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/paulbalaji/flowstate/compare/v0.8.1...v0.9.0
[0.8.1]: https://github.com/paulbalaji/flowstate/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/paulbalaji/flowstate/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/paulbalaji/flowstate/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/paulbalaji/flowstate/compare/v0.5.2...v0.6.0
[0.5.2]: https://github.com/paulbalaji/flowstate/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/paulbalaji/flowstate/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/paulbalaji/flowstate/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/paulbalaji/flowstate/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/paulbalaji/flowstate/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/paulbalaji/flowstate/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/paulbalaji/flowstate/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/paulbalaji/flowstate/releases/tag/v0.1.0
