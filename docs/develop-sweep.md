# Check Develop controls together

[develop_sweep.py](../Scripts/develop_sweep.py) checks [global controls](../Zig/develop_sweep.zig) singly and in pairs. It skips masks and tries one Glow and one middle knot per curve. Set up the [comparison environment](lightroom-rendering.md#compare-with-lightroom-locally) first. The quick run needs no Adobe files.

```sh
py=.build/metrics-env/bin/python
"$py" Scripts/develop_sweep.py > .build/sweep.jsonl
"$py" -m unittest Scripts.test_develop_sweep
"$py" Scripts/develop_sweep.py --full --edge 128 "$jpeg" "$prepared" > .build/pairs.jsonl
"$py" Scripts/develop_sweep.py "$raw" --dcp "$dcp" --profiles "$profiles" \
    --edge 96 --full > .build/raw-pairs.jsonl
```

Inputs are JPEGs, ProPhoto RGB16 TIFFs, linear ProPhoto NumPy arrays of height × width × 3, or an original RAW with its Adobe Standard profile and a folder with Adobe Color and Adobe Monochrome. Without an input it uses a grey ramp and a hue chart. `--full` tries four combinations per pair, adjusting invalid curve splits. The default samples as many pairs as controls. Both add 200 random edits from a fixed seed.

For RAW, compare preview with export using Adobe profiles. The Metal check uses the app's profiles on both sides.

## Read the result

Each JSON line is one picture with one set of edits. The summary goes to stderr. Exit code 1 means at least one flag.

| Flag | Limit |
|---|---|
| Preview against the export, reduced by area | Mean ΔE00 below 1, p95 below 3 |
| `metal` | Largest difference from the Zig preview, 0.00015 in linear ProPhoto |
| Jump | A mean step in square-root RGB above 0.002 and greater than three times each adjacent step |

Clipping, black borders and a crop that rounds to the next pixel can all look like a jump. Check at full size before you call it a defect. `--edge` shrinks the input, so a small run says nothing about full size. Negative channels and values above white are fine before encoding.

Split a long run with `--start` and `--count`, but keep neighbouring settings in one batch or a jump goes unseen. A reduced RAW reuses earlier stages, so repeat a cache fault from the start of the sequence.

## Compare chosen edits with Lightroom

`--recipes path.json` runs named edits. Supply both reference TIFFs or neither. Scoring them requires the original RAW, `--dcp` and `--profiles`, without `--edge` or `--bench`.

```json
{
  "daylight": {
    "edits": {"exposure_ev": 0.25, "contrast": 12, "texture": 8, "vibrance": 18, "saturation": -6, "sharpen": 35},
    "reference": "first.tif",
    "repeat": "second.tif"
  }
}
```

Apply the edits in the [reference catalogue](reference-rendering.md#reuse-the-silvergrain-catalogue) and export twice. The TIFFs must match exactly. The candidate must meet the [full-frame targets](reference-rendering.md#targets).

## Time the engine

`--bench` times the Zig stages after the input is prepared, without scoring. It doesn't measure the time from a slider to the screen. For RGB, `peak_bytes` counts the picture and the largest scratch memory. For RAW, `peak_resident_bytes` is the whole process, sampled every 2 ms. The two don't compare. Run it on an idle Mac, and a full sweep alone.
