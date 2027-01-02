# Film profile data

The colour profiles use [spektrafilm](https://github.com/andreavolpato/spektrafilm/tree/3bb2c2d2801ff68b92019cf1dbcbb133d60832bc/src/spektrafilm/data) by Andrea Volpato. The [credits](../Zig/films/CREDITS.txt), [changes](../Zig/films/CHANGELOG.txt) and [licence](../Zig/films/SPEKTRAFILM_LICENSE.txt) travel with the data. Keep those files together when sharing a table.

Each file in `Zig/films` holds the inputs for one film, in little-endian order. The layout follows the external structs in `Zig/film.zig`. A colour negative has a Stock and a Paper, a slide just a Stock. The three faces describe smooth spectra at a fixed brightness. At high saturation a matrix takes over. Push steepens the response of each layer around middle grey. For colour this is an estimate from one negative. The balance is interpolated between whole stops.

A black and white film has a Print followed by its development curves in order of increasing Push. The paper response includes the tint. Classic has two curves, Silver and Frost three, Fast just one. The test samples in `checks.dat` follow the key order, then Push 0, 1 and 2, then the six coordinates in the test. Each is three 32-bit floats.

## Saved edits

A film profile saves its stable key, data version, Strength, Push and Film Grain together. The version covers the calculation as well as the data. A film can be suspended by V and restored with the same settings. With Auto Sync, V suspends or restores each selected photo’s own film. Photos without film switch to Monochrome or back to Colour. Clicking the selected tile leaves the settings and any hidden film alone. Clicking a different tile applies that profile with its starting values to the whole selection. If a photo cannot be edited, the selection stays as it was. Paste, Sync, Previous and snapshots transfer the whole profile, including a suspended film.

A preset with its own film replaces the whole profile. A treatment alone keeps a compatible film and replaces one of the wrong kind, visible or put away. Undo brings it back with all three settings. While V shows Monochrome, a Monochrome preset keeps the hidden film. A Colour preset restores a hidden colour film or selects Colour for a hidden black and white film. Grain in a preset changes the separate Grain panel.

## RAW colour

The print replaces the camera tone curve. The processor and Metal read the same page-aligned table. They estimate missing channels before the camera matrix and recover the exposure gain from the response, including any shadow lift. On ProRAW the film takes the sensor light before the embedded profile. Colour and Monochrome still use the embedded profile.

Strength blends in signed 1/2.2 powers. Colour films blend before tone edits. For black and white, the two sides meet at B&W Mix. Monochrome keeps the camera response and the ProRAW map where present, then uses the edited colours for the mix. The film uses the mix as a filter before the negative. Each side gets its own tone edits, Glow and curves so the first step from zero keeps the same order as Monochrome.

Saturation acts on the blended colour after the curves and before Colour Grading. Black and white films skip Saturation. The paper takes its tint from the blended lightness. Channel curves and local white balance cannot recolour it. Colour Grading can then tone the print. At zero Strength the app skips the table. Film Grain is independent of Strength.

## Grain

On a sensor mosaic, Noise cleans the camera samples before the film sees them. A drag mixes the prepared samples and runs the same film on the result. Where Noise runs after the profile, it still comes before Sharpening and both layers of grain.

Film Grain scales the stock’s own texture. It and the Grain panel use independent patterns, measured on the same ungrained pixel. Add the changes before compressing the tails. Both follow the final crop, including on transparent pictures and offline previews. A brush can still redraw a small region because the film textures do not soften neighbouring pixels.

## Tiles

The fourteen tiles draw from the picture Develop already has in memory. It is reduced once for all of them, to what fills the widest tile at two pixels a point, or to more if the photo is cropped. With Dehaze, also in a mask, it is 512 pixels. Dehaze measures the haze in the picture it gets, and a smaller one moved the colour of a tile further than the closest films are apart. They leave out Film Grain and Grain, which are too fine to see there. A round takes 40 to 80 ms of processor time, with Dehaze about 400. At full Fit size it took 6 seconds, and far more with a brush. Tiles wait until the photo is drawn and nobody has edited it for 400 ms. Until then each keeps its picture, except on another photo. Nothing is drawn while the tiles are folded or scrolled out of sight.

## Finished pictures

JPEG, HEIC and TIFF have already been rendered. Their tables use evenly spaced ProPhoto codes. Each point goes back through the same inverse of Colour used for double exposures before it reaches the negative. The inverse at the 49³ table points comes with the app as `Zig/films/finished.dat`, in half precision. Working it out took 4 seconds of processor time, at every start, as soon as the tiles appeared beside the first JPEG. A test works it out again and compares. After a change to Colour that fails it, `FINISHED_LIGHT=$PWD/Zig/films/finished.dat Scripts/zig.sh test-core` writes the file anew. Preview and export read the same four corners per pixel. Along the zero-green edge, the table extends the blue of Display P3 to avoid interpolating against an impossible bright blue in the shadows. Clipped highlights cannot recover light the file never recorded.

Very deep blue in a finished JPEG can turn violet in a corner when you apply a film.
