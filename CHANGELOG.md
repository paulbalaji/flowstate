# Changelog

All notable changes to flowstate are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0.0, any release can change how edits look or upgrade the catalogue.

## [Unreleased]

### Added

- Drop an exported photo on the window or choose File → Find Original to find the original and save its exported edit as a snapshot or virtual copy. Use the arrow keys to compare possible matches with your file.
- The catalogue keeps a private record of each finished export, including the photo, edits and export settings. Opening an older catalogue saves a backup before the update.
- Create virtual copies with ⌘' and save named snapshots with ⌘N in Develop. In Library, ⌘N still creates a project.
- Adobe profiles for more RAW files, including full-size Canon EOS R6 Mark III C-RAW, uncompressed Sony α7 IV and iPhone 18 Pro ProRAW with JPEG XL compression.
- Save, reuse and manage export presets.
- Skip, number or confirm replacement of existing exports. Check the results for the whole batch and open the folder in Finder.
- Set and search credit, copyright and keywords for a selection. Suggestions keep finished keywords. JPEGs and TIFFs include these details by default if a selected photo has a credit or copyright.
- **TIFF** in the Export dialog: 16-bit files with your edits and crop, in ProPhoto RGB, Display P3 or sRGB, one photo or a batch. RAW files need an Adobe profile in Develop. JPEG, HEIC, PNG and TIFF originals work with any profile.

### Changed

- The website now shows both workspaces, three versions of a Glacier National Park photograph and the roadmap.

- Preparing a large export is faster when many folders contain the same filenames.
- Large catalogues open faster. The first search prepares results in the background.
- Develop and export now process JPEG, HEIC, PNG and TIFF photos and RAW files with an Adobe profile in the same way. RAW files with other profiles still use Apple's decoder.
- Small JPEGs export faster in batches. Export can reuse the last RAW prepared in Develop. Export groups fold away, and the button now shows what still needs attention.
- The eyedropper sets the Temp and Tint that make the area you click neutral. If none can, it says why and changes nothing.
- **Auto** exposure and **Auto** white balance give different results. Exposure aims for a mid-tone average, ignores clipped areas and holds back when highlights would clip. White balance goes by the colours that are already close to neutral.
- **Lens Corrections** says which corrections a file carries and which are applied, or why there are none.
- Highlights and Shadows keep flat areas even beside strong edges. Large Shadows lifts preserve more contrast in dark areas.
- Texture, sharpening and noise reduction have revised strengths. Dehaze preserves detail near white without darkening clear scenes as much.
- Positive Clarity brings out detail without shifting the brightness of a plain grey image.

### Removed

- **Sharpest first** and the sharpness score. Import no longer measures sharpness.
- **File → Export Unedited TIFF**. Use **TIFF** in the Export dialog, which keeps your edits. The unedited iPhone ProRAW TIFF has no replacement.

### Fixed

- If an export fails or you cancel it, review every missing file by reason, select the photos in Library or try just those files again.
- When a disk is full, disconnected or read-only, flowstate tells you where the save failed and how to fix it. Ratings and edits keep their last saved values.
- You can now export photos, copy them from a card and back up your catalogue to exFAT and FAT32 drives. You can also replace existing exports on those drives and on Mac OS Extended drives.
- Removing a photo clears its copies, snapshots and export history. Undo restores them in order, even after you import the same photo again.
- Replacing an export keeps the previous file in place until the new one is ready and the catalogue can save its details.
- Export keeps missing originals’ filenames free, checks files again before replacement and ignores unavailable originals elsewhere.
- Retrying a copy after a failed save now adds the photo even if the drive changed the spelling of its filename.
- Select All is unavailable until the first search finishes. Importing photos keeps the search active.
- You can track two folders whose names use different spellings of the same Unicode character.
- Selecting or editing one photo no longer affects another whose filename uses a different spelling of the same Unicode character.
- Colour Mixer adjustments preserve more shadow detail and reduce unwanted brightness shifts when you lower saturation in presets.
- Strong negative Clarity keeps neighbouring dark tones in order against a bright background.
- Strong Dehaze now fades smoothly into white.
- Stopping an export still lists the files written and replaced. Large RAW and JPEG pairs export one at a time when only the RAW has edits.
- Replacing an export keeps the previous file in the Trash or, if unavailable, beside the new file with a number.
- Export numbers saved presets with matching names and prevents new duplicates.
- Background searches no longer redirect credit, collection, capture time, export or Find Originals actions to different photos.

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
