# Changelog

All notable changes to flowstate are listed here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html). Before 1.0.0, any release can change how edits look or upgrade the catalogue.

## [Unreleased]

### Added

- Presets are a list in folders. Each one shows what it changes, adapts and skips on the current photo.
- All photos, Picked, Rejected, Duplicates and collections show how many photos they hold.
- A Library menu for collections, folders and shooting statistics.
- Hold the eye on a Develop panel to see the photo without that panel. Only panels that change the photo have one.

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
- The website now shows both workspaces, three versions of a Glacier National Park photograph and the roadmap.

### Removed

- **Sharpest first** in the Sort menu and the sharpness number under Metadata.

### Fixed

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
