# flowstate next to Lightroom Classic

What flowstate can do instead of Lightroom, what is missing and how settings carry over. A gap isn't automatically work to do. The [north star](north-star.md) decides that, and [#42](https://github.com/paulbalaji/flowstate/issues/42) holds the priorities. The [long version of this page](https://github.com/paulbalaji/flowstate/blob/8a7493f32a8a9f81c59e7716b7824fdcfc8728b8/docs/lightroom-coverage.md) also compares Lightroom desktop and links Adobe's guides.

Keep Lightroom for a full catalogue migration, imported masks, removing larger objects and print proofing.

## Import and storage

| Task | flowstate | Missing |
|---|---|---|
| Separate jobs | Independent projects. The same originals can be in several | |
| Move a library [#53](https://github.com/paulbalaji/flowstate/issues/53) | [Catalogue import](#catalogue-import) | Masks, history, smart collections |
| Copy a card [#18](https://github.com/paulbalaji/flowstate/issues/18) | Verified copy, optional second copy, a subfolder per photographer | Rename templates |
| Avoid duplicates | Compares whole files on copy | Files that differ only in metadata |
| Follow moved files [#11](https://github.com/paulbalaji/flowstate/issues/11) | Locate one original, a selection or a whole tracked folder | Network drives [#4](https://github.com/paulbalaji/flowstate/issues/4) |
| Work offline [#4](https://github.com/paulbalaji/flowstate/issues/4) | Saved previews up to 2048 px. Export needs the original | A chosen offline set |
| Back up | A verified copy of a project, a JSON export and [edits for Lightroom](#edits-for-lightroom) | Scheduled backups, reading edits from sidecars |

Not planned: tethered shooting.

## Cull and organise

| Task | flowstate | Missing |
|---|---|---|
| Compare | Up to six photos at Fit or 100%, panned together | |
| Mark [#47](https://github.com/paulbalaji/flowstate/issues/47) | Stars and flags. Shift moves on | Colour labels, permanent auto-advance |
| Bursts | Stacks by capture time or by hand | Automatic ranking |
| Collections | Flat collections, one target collection, saved searches | Nested sets, combined rules |
| Metadata | Credit, copyright and keywords per batch, camera clock corrections | IPTC templates |
| Search | Filters by camera, lens and exposure, and statistics | |

Not planned: a map, face groups, search by description.

## Develop and batch-edit

| Task | flowstate | Missing |
|---|---|---|
| Profiles | [Colour and Monochrome](camera-profiles.md) | Adobe and camera profiles |
| Judge exposure | RGB histogram, clipping, before and after | Soft proofing, HDR |
| Colour [#32](https://github.com/paulbalaji/flowstate/issues/32) | Colour Mixer, B&W Mix, grading, calibration, curves | Point Color |
| Crop and Transform [#34](https://github.com/paulbalaji/flowstate/issues/34) | Free and fixed aspects, angle up to 45°, Auto and guides | Typed aspects, other grid overlays |
| Lenses [#34](https://github.com/paulbalaji/flowstate/issues/34) | The corrections in the file, manual distortion and vignetting | Adobe lens profiles, defringe |
| Detail [#33](https://github.com/paulbalaji/flowstate/issues/33) | Sharpening, two kinds of noise reduction, four grains, vignette | Noise reduction with a neural network (waiting for training photos), super resolution |
| Masks [#52](https://github.com/paulbalaji/flowstate/issues/52) | Linear, radial, Brush, Subject | Colour and brightness ranges (Limit to planned for 0.11.0), Sky (planned for 0.12.0), people |
| Repairs [#22](https://github.com/paulbalaji/flowstate/issues/22) | Heal and Clone, each repair up to 1% of the photo | Removing objects [#134](https://github.com/paulbalaji/flowstate/issues/134), on hold |
| Glow [#37](https://github.com/paulbalaji/flowstate/issues/37) | Up to five per photo, one of each style | |
| Batches | Copy, Sync, Auto Sync, Previous, Match Total Exposures | Matching brightness as the light changes [#135](https://github.com/paulbalaji/flowstate/issues/135), no longer planned |
| Versions | Virtual copies, snapshots, history for the session | History after closing |
| Other apps [#58](https://github.com/paulbalaji/flowstate/issues/58) | Finished JPEGs open in JPEGmini Pro | A TIFF there and back |

Not planned: merging HDR or panoramas.

### Preset mapping

[preset.zig](../Zig/preset.zig) has one table with the name and range of each slider, for reading and writing. It reads XMP presets and literal legacy `.lrtemplate` tables, and never runs Lua. The arrow beside a preset lists what it changes, adapts and skips. The less obvious rules:

- **Crop and rotation.** Fit a copied crop to the recipient before checking its turn, Rotate, Scale and offsets together. If the turn needs extra zoom, keep the previous crop exactly as it was.
- **A setting that is left out keeps its value.** Zero resets it. In a catalogue the settings describe the whole photo, so a missing colour noise reduction amount there means zero.
- **Profiles:** black and white becomes Monochrome, everything else Colour. A request for monochrome in the profile's parameters wins. At full strength Modern 01 also adds 16 to Saturation, and B&W 03 adds 40 to Contrast and takes 50 from Aqua and 15 from Blue in B&W Mix. These two were measured on exported public photos. The profile amount scales them.
- **B&W Mix:** the `GrayMixer` numbers transfer, `AutoGrayscaleMix=True` doesn't.
- **White balance:** As Shot uses each photo's own neutral, even if the preset has numbers beside it. Auto is skipped with its numbers. Finished pictures shift relative to 6500 K. White balance never goes from a RAW to a finished picture or back.
- **Colour Grading** wins over a conflicting Split Toning value.
- **Upright:** we use the saved matrix of the selected mode. A matrix for a mode that isn't selected is only a candidate. Applying one moved the picture by 33 px at 1620 px wide.
- **Masks:** linear and radial gradients join the masks that are there. Others are listed and left out.

flowstate's own presets are files in `~/Library/Application Support/flowstate/Presets`. A checked group replaces its values. Settings from a newer version are listed as skipped and kept when the preset is updated.

### Catalogue import

**File → Import Lightroom Catalogue…** reads a private copy of the catalogue with its write-ahead log. Only the layout of Classic 16.1 has been checked. An unknown layout, a catalogue that changes meanwhile or a damaged log frame that hides a commit stops the import.

- If Classic marks a crop with `HasCrop` and records at least one edge, the other edges default to the outside of the photo. Invalid crops are listed as skipped.
- Only settings of process version 15.4 are read. Photos with another version keep their edits in Lightroom.
- Online originals match by file identity. The last entry in the catalogue wins. A file whose size or capture time contradicts the catalogue stays out. One second and whole time zones are allowed.
- A virtual copy needs a direct link to its original.
- An unedited RAW starts with Colour noise reduction at 25 and no sharpening, as with Add.
- The project remembers Lightroom's image IDs. A second import never replaces edits and never brings back a photo that was removed.
- The whole import is one transaction, and Undo Import takes back all of it.

`Scripts/mirror.py` is the older command-line version for a new project. The [README](../README.md#import-from-the-command-line) shows how to run it. Straight crops are rounded to sensor pixels before the photo is turned.

To find a moved original without the app, close the project first. The first command lists files with the same bytes, the second updates the photo and its virtual copies. Neither moves a file.

```sh
Scripts/zig.sh render -- --find-original Shoot.flowstate /old/IMG_01.dng /new
Scripts/zig.sh render -- --relink Shoot.flowstate /old/IMG_01.dng /new/Selects/IMG_01.dng
```

## Export

| Task | flowstate | Missing |
|---|---|---|
| Files | sRGB JPEG, [16-bit TIFF](../README.md#export-tiffs), unchanged RAW, or JPEG with RAW | DNG conversion, PSD |
| Names and size | Long edge, size limit in KB, numbers, saved presets, retry of unfinished files | Width and height limits, name templates |
| Metadata | Credit, copyright and keywords if you want. No EXIF from the source | |
| Print [#55](https://github.com/paulbalaji/flowstate/issues/55) | TIFFs in ProPhoto RGB, Display P3 or sRGB | Output sharpening, watermarks |

A RAW copy keeps all its metadata, including the location. Not planned: publishing services, proof galleries, books and print layouts.

### Edits for Lightroom

**Experimental** ([#137](https://github.com/paulbalaji/flowstate/issues/137)). Original RAW can include settings for process 15.4. A proprietary RAW gets an XMP file with the same name, a DNG carries the XMP inside. The picture data in a DNG stays where it was, and the export stops if anything but the orientation tag changed. It refuses the folder of the original and replaces nothing. Lightroom pairs an XMP file with a RAW by name alone, so a RAW without edits can't take the name of somebody else's XMP either.

| What | In Lightroom |
|---|---|
| Sliders | Whole numbers, except Exposure to 0.01 and Radius to 0.1 |
| Point curves | Rounded to 256 steps |
| Colour, Monochrome | Adobe Standard, in colour or black and white. Adobe Standard v2 on the Leica Q3 |
| Linear and radial gradients | Add and Subtract. An intersection subtracts the inverse, which changes the edge of an inverted linear gradient a little |
| Masks with Brush, Subject, Hue or a group | Left out whole |
| Several glows | The first in the menu's order |
| Grain type | Standard |
| Transform | Rotate, Scale, X and Y travel as a crop. Vertical, Horizontal, Aspect, Auto and Guides stay behind. Mirrored originals stop the export before it writes any files |
| Heal, flags, collections, snapshots, history | Left out |

Classic 16.1 opened copies from all seven cameras. Crops landed within 0.3 px at 3000 px. What we learnt:

- `ConvertToGrayscale` has to be inside the look as well as outside it. Otherwise Monochrome opens in colour.
- A Classic catalogue records the final orientation. For available originals, flowstate subtracts the file’s EXIF turn so the decoder and Develop apply it only once. A change of handedness is reported.
- A partial preset can rely on an existing Scale or reset it under an existing Rotate. Presets and copied settings check the combined sliders on each turned photo before saving. If the corners would be empty, the photo keeps its manual settings and flowstate names the omissions.
- Classic drops the matrix of Guided Upright, and its Vertical and Horizontal moved corners up to 300 px from ours ([#148](https://github.com/paulbalaji/flowstate/issues/148)). These corrections stay behind. Classic measures offsets on the sensor axes. A reflection reverses the angles of both Rotate and Crop.
- A look named Adobe Color without its table changes no pixel, so we write none.
- Classic read `xmpDM:pick` as no flag, so we write none.

A corrected capture time goes into `exif:DateTimeOriginal` and `photoshop:DateCreated`, with a zone only if the camera recorded one. The XMP names its original by a digest, so a time meant for another photo is ignored when the copy comes back. Edits don't come back through Add. Clearing Credit, Copyright or Keywords also removes what another app wrote in a DNG's XMP. Credit in the RAW's own data can't be removed.

[LightroomChecks.swift](../Sources/Checks/LightroomChecks.swift) writes every setting at its ends and between, reads it back as a catalogue would be read and compares. Field names must match [files that Lightroom saved](../Sources/Checks/LightroomSaved.swift). Public DNGs in `.build/samples` go through at every turn. Without them that check is skipped.

## Mac shortcuts

The [shortcuts page](../website/shortcuts/index.html) lists every key. [shortcut.zig](../Zig/shortcut.zig) decides what a key does, [WorkspaceKeys.swift](../Sources/Flowstate/WorkspaceKeys.swift) receives it and [ShortcutChecks.swift](../Sources/Checks/ShortcutChecks.swift) checks it. Remaining work is in [#45](https://github.com/paulbalaji/flowstate/issues/45). Where Lightroom's two apps disagree we follow Classic, so E is Loupe and D is Develop.

Different from Classic on purpose:

- ⌘E and ⌘I also open Export and Import. In Classic they open Photoshop and the photo info.
- F hides the controls but stays in the window.
- ⌘S does nothing. Edits are saved in the project, never beside the original.
- Plus and minus do nothing in Develop until you click the name of a slider. A profile that hides the slider pauses the keys.
- Typing a plus with Shift counts as the larger step. Equal is the small one.
- During a drag, Escape and ⌘Z cancel it and other keys wait until release.
- Clicking the rail jumps, and the drag then moves at 75% of the pointer, or a tenth of that with Shift.

Missing: comma and full stop to pick a slider, 6 to 9 for colour labels, `\` for the filter bar, ⌘D, Home and End, keys for single panels, and keys for a second window.

## Check a panel against a reference

Use a temporary project in flowstate and a test catalogue in Lightroom. Apply the same edits and compare in points at the same panel width. Check the smallest window as well as the default one. A control in the right place says nothing about its output, so compare that with [paired exports](lightroom-rendering.md#compare-with-lightroom-locally). Keep private captures local.
