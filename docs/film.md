# Film profile data

The colour profiles use [spektrafilm](https://github.com/andreavolpato/spektrafilm/tree/3bb2c2d2801ff68b92019cf1dbcbb133d60832bc/src/spektrafilm/data) by Andrea Volpato. The [credits](../Zig/films/CREDITS.txt), [changes](../Zig/films/CHANGELOG.txt) and [licence](../Zig/films/SPEKTRAFILM_LICENSE.txt) travel with the data. Keep those files together when sharing a table.

Each file in `Zig/films` holds the inputs for one film, in little-endian order. The layout follows the external structs in `Zig/film.zig`. A colour negative has a Stock and a Paper, a slide just a Stock. The three faces describe smooth spectra at a fixed brightness. At high saturation a matrix takes over. Push steepens the response of each layer around middle grey. For colour this is an estimate from one negative. The balance is interpolated between whole stops.

A black and white film has a Print followed by its development curves in order of increasing Push. The paper response includes the tint. Classic has two curves, Silver and Frost three, Fast just one. The test samples in `checks.dat` follow the key order, then Push 0, 1 and 2, then the six coordinates in the test. Each is three 32-bit floats.

## Saved edits

A film profile saves its stable key, data version, Strength, Push and Film Grain together. The version covers the calculation as well as the data. A film can be suspended by V and restored with the same settings. A saved film replaces the current profile. A preset that asks only for colour or black and white keeps a compatible film. Grain in a preset changes the separate Grain panel.

## RAW colour

The print replaces the camera tone curve. The processor and Metal read the same page-aligned table. They estimate missing channels before the camera matrix and recover the exposure gain from the response, including any shadow lift. A camera with its own embedded starting profile cannot use this path.

B&W Mix changes the light at the table points before the negative, preserving the paper tint. Strength blends the print with a plain response in signed 1/2.2 powers. At zero the app can skip the table and use its regular Colour or Monochrome profile.

## Grain

Film Grain scales the stock’s own texture. It and the Grain panel use independent patterns, measured on the same ungrained pixel. Add the changes before compressing the tails. Both follow the final crop, including on transparent pictures and offline previews. A brush can still redraw a small region because the film textures do not soften neighbouring pixels.
