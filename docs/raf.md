# X-Trans reference

This offline reference does not enable RAF import. [Container and sensor](../Zig/raf.zig) read the [RAF directories](https://libopenraw.pages.freedesktop.org/formats/raf/) and [Fujifilm tags](https://exiftool.sourceforge.net/TagNames/FujiFilm.html). [Stripe decoding](../Zig/raf_stripes.zig) uses the [predictive stream description](https://github.com/storytold/lightcraft/blob/5923be31d6590cbf95c7a1b7d66de3ebd1ac42bd/docs/raf-compression.md) and coding rules documented by LightCraft (MIT). Derive the locations of encoded samples from the recorded filter pattern.

Unpack before cropping. Shift both axes of the 6 × 6 pattern by the crop origin before passing cropped codes to [reconstruction](../Zig/xtrans.zig). Apply rotation afterwards. Keep white balance and the colour profile separate from the returned camera RGB. The sample ceiling is inferred from precision. Only uniform black levels are handled.

Use the full reconstruction as the reference for area reduction. Each output averages the available sites, including partial blocks. This keeps Fit and Grid independent of the block's filter phase. Run `Scripts/zig.sh test` to check measured sites, band boundaries, partial blocks and stripe lengths. Check new layouts against complete sensor arrays including the margins before comparing colour.
