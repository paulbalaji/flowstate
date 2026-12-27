# Changelog

All notable changes to flowstate are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0.0, any release can change how edits look or upgrade the catalogue.

## [Unreleased]

### Added

- Support for full-size Canon EOS R6 Mark III C-RAW, uncompressed Sony α7 IV and iPhone 18 Pro ProRAW with JPEG XL compression.
- **Colour** and **Monochrome** for every photo, with no Lightroom installation needed. Imported presets show the adapted profile and skipped settings.
- Temp in Kelvin and Tint for RAW photos.
- **TIFF** in the Export dialog: 16-bit files with your edits and crop, in ProPhoto RGB, Display P3 or sRGB, one photo or a batch.

### Changed

- Presets that use Modern 01 now adjust Saturation. B&W 03 adjusts Contrast and B&W Mix. You can change those sliders after applying the preset.
- **Silvergrain is now called flowstate.** It starts with a new catalogue. The old one stays where it was, and Silvergrain 0.1.0 can still open it.
- Develop, previews and export use the same profiles. Older edits can look different. RAW support is limited to [these cameras and file types](https://github.com/paulbalaji/flowstate/blob/main/README.md#required-raw-cameras).
- While an original is offline, its photo can show an older preview, marked as out of date.
- Lens corrections are automatic.
- A photo that needs more memory than your Mac has shows an error instead of opening.
- The eyedropper sets the Temp and Tint that make the area you click neutral. If none can, it says why and changes nothing.
- **Auto** exposure and **Auto** white balance give different results. Exposure aims for a mid-tone average, ignores clipped areas and holds back when highlights would clip. White balance goes by the colours that are already close to neutral.
- **Lens Corrections** says which corrections a file carries and which are applied, or why there are none.
- Highlights and Shadows keep flat areas even beside strong edges. Large Shadows lifts preserve more contrast in dark areas.
- Texture, sharpening and noise reduction have revised strengths. Dehaze preserves detail near white without darkening clear scenes as much.
- Positive Clarity brings out detail without shifting the brightness of a plain grey image.
- The pointer shows what a drag will do on sliders, curves, colour wheels and the crop frame.

### Removed

- **File → Export Unedited TIFF**. Use **TIFF** in the Export dialog, which keeps your edits. The unedited iPhone ProRAW TIFF has no replacement.
- **Match Lightroom** in Export. Choose Colour or Monochrome in Develop before you export.

### Fixed

- Colour Mixer adjustments preserve more shadow detail and reduce unwanted brightness shifts when you lower saturation in presets.
- Some Ricoh GR III DNGs at ISO 100 and 400 were incorrectly reported as unsupported.
- A damaged or incomplete RAW file now says so instead of being reported as unsupported.
- Strong negative Clarity keeps neighbouring dark tones in order against a bright background.
- Strong Dehaze now fades smoothly into white.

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

[unreleased]: https://github.com/paulbalaji/flowstate/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/paulbalaji/flowstate/releases/tag/v0.1.0
