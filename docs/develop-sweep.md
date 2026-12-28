# Check Develop controls together

[develop_sweep.py](../Scripts/develop_sweep.py) tries every control at its ends, around zero and in pairs. It compares the preview, the Metal preview and the export, and looks for jumps, seams and reversals. Set up the [comparison environment](lightroom-rendering.md#compare-with-lightroom-locally) first. The quick run needs no Adobe files.

```sh
py=.build/metrics-env/bin/python
"$py" Scripts/develop_sweep.py > .build/sweep.jsonl
"$py" -m unittest Scripts.test_develop_sweep
"$py" Scripts/develop_sweep.py --full --edge 128 "$jpeg" "$prepared" > .build/pairs.jsonl
"$py" Scripts/develop_sweep.py "$raw" --dcp "$dcp" --profiles "$profiles" \
    --edge 96 --full > .build/raw-pairs.jsonl
```

Inputs are JPEGs, ProPhoto RGB16 TIFFs, linear ProPhoto NumPy arrays of height × width × 3, or an original RAW with its Adobe Standard profile and a folder with Adobe Color and Adobe Monochrome. Without an input it uses a grey ramp and a hue chart. `--full` tries every pair at all four corners. The default tries about one pair per control. Both add 200 random dense edits from a fixed seed.

## Read the result

Each JSON line is one picture with one set of edits. The summary goes to stderr. Exit code 1 means at least one flag.

| Flag | Limit |
|---|---|
| Preview against the export, reduced by area | Mean ΔE00 below 1, p95 below 3 |
| `metal` | Largest difference from the Zig preview, 0.00015 in linear ProPhoto |
| Jump | A step above 0.002 that is also three times both neighbours |

Clipping, black borders and a crop that rounds to the next pixel can all look like a jump. Check at full size before you call it a defect. `--edge` shrinks the input, so a small run says nothing about full size. Negative channels and values above white are fine before encoding.

Split a long run with `--start` and `--count`, but keep neighbouring settings in one batch or a jump goes unseen. A reduced RAW reuses earlier stages, so repeat a cache fault from the start of the sequence.

## Compare chosen edits with Lightroom

`--recipes path.json` runs named edits. The two TIFF paths are optional and must hold the same pixels.

```json
{
  "daylight": {
    "edits": {"exposure_ev": 0.25, "contrast": 12, "texture": 8, "vibrance": 18, "saturation": -6, "sharpen": 35},
    "reference": "first.tif",
    "repeat": "second.tif"
  }
}
```

Capture them with the [reference catalogue](reference-rendering.md#reuse-the-silvergrain-catalogue) and check the settings that Lightroom reports. A pass also needs nine matching tiles at zero offset and an SSIM above 0.99.

## Time the engine

`--bench` times the Zig stages after the input is prepared, without scoring. It doesn't measure the time from a slider to the screen. For RGB, `peak_bytes` counts the picture and the largest scratch memory. For RAW, `peak_resident_bytes` is the whole process, sampled every 2 ms. The two don't compare. Run it on an idle Mac, and a full sweep alone.
