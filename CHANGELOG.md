# Changelog

All notable changes to Silvergrain are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0.0, any release can change how edits look or upgrade the catalogue.

## [Unreleased]

### Changed

- Highlights and Shadows keep flat areas even beside strong edges. Large Shadows lifts preserve more contrast in dark areas.
- Texture, Dehaze, sharpening and noise reduction now respond more like Lightroom across different photos. Strong Dehaze keeps blue skies cleaner.
- Positive Clarity brings out detail without shifting the brightness of a plain grey image.
- The pointer shows what a drag will do on sliders, curves, colour wheels and the crop frame.

### Fixed

- Strong negative Clarity keeps neighbouring dark tones in order against a bright background.
- Strong Dehaze now fades smoothly into white.

## [0.1.0] - 2026-12-26

First release, for Apple Silicon Macs with macOS 14 or later.

### Added

- Import with checked copies, memory card detection and tracked folders.
- Library with ratings, flags, filters, collections, smart collections and a folder tree.
- Develop with tone, colour, curves, colour grading, detail, effects, crop and transform. Edits are reversible and originals are never changed.
- Copy, paste, sync and Auto Sync for Develop settings, with one Undo for the whole batch.
- Lightroom presets in XMP and `.lrtemplate` format. Settings that can't be applied are listed before you use one.
- Export of JPEGs, original RAWs or both, with a long edge and a file size limit.
- Match Lightroom JPEGs and unedited 16-bit TIFFs that come close to Lightroom's starting point, for [certain files](https://github.com/paulbalaji/silvergrain/blob/v0.1.0/README.md#required-raw-cameras) from seven cameras. Most need Lightroom Classic installed.
- Separate projects, and backup and restore of the catalogue.

[unreleased]: https://github.com/paulbalaji/silvergrain/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/paulbalaji/silvergrain/releases/tag/v0.1.0
