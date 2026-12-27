# Changelog

All notable changes to Silvergrain are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0.0, any release can change how edits look or upgrade the catalogue.

## [Unreleased]

### Added

- Free crop. Drag a corner or an edge, drag inside the frame to move the photo and outside it to turn the photo. The lock keeps the shape.
- An Angle slider and a straighten tool in Crop. Draw a line along the horizon and the photo turns to match.
- Crops and angles imported from Lightroom open in the crop tool, where you can change them.

### Changed

- The crop menu lists each shape once: Original, 1:1, 4:5, 2:3, 16:9 and Custom. Press X to switch between landscape and portrait.
- Going to another photo or tool keeps an unfinished crop. Only Escape and Cancel discard it.
- A crop now stays in place when you use Transform, as in Lightroom. Photos that have both an angled or imported crop and Transform settings will look different.
- The pointer shows what a drag will do on sliders, curves, colour wheels and the crop frame.
- A darker, flatter look in neutral greys. Changed sliders stand out, and a mark under each one shows its default.
- The area around the photo starts in Darker Grey. A background you have already chosen stays.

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
