# Changelog

All notable changes to flowstate are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0.0, any release can change how edits look or upgrade the catalogue.

## [Unreleased]

### Added

- Check focus at 100% or 200% in Loupe and Develop. Click to zoom, drag to pan and keep the same area in view as you step through photos.
- Support for full-size Canon EOS R6 Mark III C-RAW, uncompressed Sony α7 IV and iPhone 18 Pro ProRAW with JPEG XL compression.
- **Colour** and **Monochrome** for every photo, with no Lightroom installation needed. Imported presets show the adapted profile and skipped settings.
- Temp in Kelvin and Tint for RAW photos.
- **TIFF** in the Export dialog: 16-bit files with your edits and crop, in ProPhoto RGB, Display P3 or sRGB, one photo or a batch.

### Changed

- Large RAW photos are ready to edit sooner at 100% zoom.
- At 100%, Highlights, Shadows, Texture, Clarity, Dehaze, sharpening and noise reduction respond faster on RAW photos and can stay sharp as you drag. If you see a softer preview, fine detail fades in when you release the slider, unless Reduce Motion is on.
- At 100% and 200%, panning brings the next area into focus sooner. Loading filmstrip thumbnails no longer holds up the first slider drag.
- Sliders respond faster in Develop. The photo, Navigator, histogram and clipping warnings share the same preview.
- The website now shows both workspaces, three versions of a Glacier National Park photograph and the roadmap.
- Opening an older catalogue saves a backup beside it. If edited photos may look different, you can review them together in the grid. Open the updated catalogue with this version or later.
- Grain looks finer in smaller previews and exports. Cropping keeps the same grain size and strength at a given output size. Existing edits with grain can look different.
- Large catalogues open faster. The first search prepares results in the background.
- Presets that use Modern 01 now adjust Saturation. B&W 03 adjusts Contrast and B&W Mix. You can change those sliders after applying the preset.
- Develop, previews and export use the same profiles. Older edits can look different. RAW support is limited to [these cameras and file types](https://github.com/paulbalaji/flowstate/blob/main/README.md#required-raw-cameras).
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

- Lens Profile in Copy and Sync. Automatic corrections stay on, and you can still copy manual adjustments.
- **Sharpest first** and the sharpness score. Import no longer measures sharpness.
- **File → Export Unedited TIFF**. Use **TIFF** in the Export dialog, which keeps your edits. The unedited iPhone ProRAW TIFF has no replacement.
- Adobe profiles in Develop and the need for Lightroom Classic. Choose Colour or Monochrome instead.

### Fixed

- Develop keeps the thumbnail visible while a photo opens, shows the last edit after a drag or Undo, and waits for the right photo before you can crop or sample white balance.
- Leica Q3 photos with odd-sized digital zoom crops and more high ISO photos from the Leica Q3 and Canon EOS R6 Mark III now open. This includes ISO 100000 on the Q3.
- Full-size Canon EOS 5D Mark IV photos converted to lossless DNG can now open.
- More Nikon ZR, Sony α7 IV and Ricoh GR III photos open, including those with missing lens corrections. Lens Corrections shows which corrections were applied.
- High Efficiency Nikon files and Canon multiple exposures now say why they cannot open.
- You can now export photos, copy them from a card and back up your catalogue to exFAT and FAT32 drives.
- Sync and Paste keep each photo’s white balance when copying between RAW and finished photos. Other settings still transfer.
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
