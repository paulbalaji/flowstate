# Noise and Colour Noise on RAW photos

[camera-profiles.md](camera-profiles.md) covers the colour. This page covers what the two noise sliders do to the camera’s samples before it.

## Noise

On the original Bayer frame, [interpolation](../Zig/bayer.zig) brings each measured green up to 15% closer to its four diagonal neighbours. This reduces dark specks even at Noise 0. At the highest ISOs, deep shadows look a little darker because less noise lifts their average when values below black are set to zero. The share rises with the noise measured at middle grey. Differences over four standard deviations count less, and at five they don’t count. If any of the five greens is close to clipping, all the light at the centre stays as measured or rebuilt. The cleaned frame skips this step. A listed defect is filled before this step. Its green is treated like any other green, but patches containing a repair are left out of the noise measurement. A generic Bayer DNG without repairs also skips the green adjustment if both frames need a noise estimate from interpolated pixels because the crop has too few usable samples, starts on another Bayer phase, needs reflection or has List 3 corrections.

[clean.zig](../Zig/clean.zig) cleans a Bayer mosaic before the colours are interpolated. It compares 2 × 2 blocks of sites with the blocks around them, weighs each by how alike they are against the measured noise, then gives back detail and slow changes that stand out from it. The two greens are levelled. [Clipped highlights](camera-profiles.md#clipped-highlights) are rebuilt first, from the sites as the sensor counted them, and the light above white is then cleaned like any other. Sparing clipped sites would leave the rim of a lamp rough, because at high ISO single noisy sites are full all over its glow. Zero counts as a defect only where black is above it.

The photo is then decoded a second time from the cleaned mosaic, with the first frame's black, white, noise model and colour noise calibration. An export keeps the unpacked samples of the first frame for it, two bytes per pixel, and so unpacks the file once. A photo on screen doesn't hold them and unpacks its original again when Noise is first used. Only the correction for noise cut off at black stays out, because the cleaned mosaic has next to none. With it, blacks turn green and strong reds orange at very high ISO. The shadow cells stay, because blacks turn purple without them. [clean_mix.zig](../Zig/clean_mix.zig) mixes the two frames per pixel in root light. The untouched share is 100, 51, 35, 18 and 8% at Noise 0, 25, 50, 75 and 100, with straight lines between. Masks add to the amount at each pixel. At 0 every sample stays as decoded. Colour Noise runs on both frames first, Heal and Clone come last.

- **Fit needs it too.** With the filter after the profile, Fit at high ISO visibly differs from a scaled export.
- **At Fit while dragging** three reduced frames stand for every setting. The mean of a mix is a parabola in the share. Metal makes all three band by band in one run, without a full-size frame between. A held Colour Noise slider needs new ones on every step.
- **Without a noise model** the camera's table is scaled by gain, then the photo's own flat blocks. The slider always does something.
- **Texture all over a photo isn't noise.** Sand, leaves or water can leave no plain patch to measure, and read up to 2.3 times too noisy. From ISO 100 to its last measurement the camera's table then holds green at 1.5 times, and red and blue by the same factor. It never goes below the quietest hundredth of the patches, so a photo that's noisier than its ISO keeps what was measured. Cameras without a table have no such limit.
- **Deep shadows get darker at the top ISOs, and that is right.** Interpolation cuts negative noise at zero, which lifts the untouched mean. The cleaned frame has less to cut. Below ISO 10,000 the difference stays under 0.4 L*.
- Files without a mosaic keep the filter after the profile, with its Detail and Contrast.

## Colour Noise

[raw_chroma.zig](../Zig/raw_chroma.zig) estimates colour once on the camera's own samples, in 8 × 8 pixel cells, before the picture is reduced. Each site keeps its own luminance. Below ISO 1600 the default strength follows estimated shot noise.

From ISO 1600 it uses per-channel noise to correct the bias from clipping at black. It restores colour above a threshold set by Smoothness and Amount, two standard errors at their defaults. With one standard error, single noisy cells stayed behind as coloured spots in dark skin. With two there can still be faint olive or purple patches in the darkest skin.

Where read noise is high, patches of similar colour can span several cells. The filter compares brightness and colour up to 48 sensor pixels away, allowing less difference on the dark side of a bright stroke so that fine lettering keeps its colour. It uses the same fade as the black correction below. Check even skin, fine coloured thread and lettering together at 100%.

On the 5D Mark IV, R6 Mark III, α7 IV, GR III and Q3, [raw_shadows.zig](../Zig/raw_shadows.zig) averages signed 16 × 16 blocks. This prevents clipped negatives turning black purple after white balance. Use signed colour near the noise floor where enough samples fell below black. Fade in between half and one linear 8-bit code of read noise. Preserve brightness. Inspect black hair and dark fabric at 100%.

The Leica Q3 marks dead pixels with zero. At its highest ISOs it also cuts noise off there, which hits 9% of all sites in a photo at ISO 100,000. [q3_render.zig](../Zig/q3_render.zig) only repairs a zero when its neighbours are bright or hardly any site around it lies under half of black, because light can only add to black. Repairing them all lifted black, turned it violet and took a third of the colour out of yellow. Each 16 × 16 cell needs one count, even if every row has zeros. Stop once one site in 32 is below half black, excluding markers and sites listed for repair.

A dead pixel below black must not switch off the black correction, and a channel without measurable shot noise must not pull the others along under violet light.

Compare a filtered photo with the raw samples, not with the unfiltered picture. The cut at black and the tone curve shift the average colour of a noisy dark area by about 2 units of a\*b\* on their own, so even a perfect filter could fail that test.
