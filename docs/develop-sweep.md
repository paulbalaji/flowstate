# Check Develop controls together

Run from the repository root with the [comparison environment](reference-rendering.md)
and Zig 0.17.1. The quick run needs no Adobe files.

```sh
py=.build/metrics-env/bin/python
"$py" Scripts/develop_sweep.py > .build/sweep.jsonl
"$py" -m unittest Scripts.test_develop_sweep
```

Each JSON line identifies a picture, a case and its settings in slider units.
The summary goes to stderr. Exit 1 means at least one flag. Inspect the JSON
even when the command exits 1. The two default inputs are a grey ramp and
a hue chart. The last two ramp cases exercise multiple worker strips. A reported
jump names the interval between settings and the three step sizes in root
RGB. The sweep flags a step above 0.002 and three times both neighbours.
Clipping, black borders and a crop rounding to a new pixel can all cause
jumps. Check at delivery size before treating these as defects.

```sh
"$py" Scripts/develop_sweep.py --full --edge 128 "$jpeg" "$prepared" > .build/pairs.jsonl
"$py" Scripts/develop_sweep.py "$raw" --dcp "$dcp" --profiles "$profiles" \
    --edge 96 --full > .build/raw-pairs.jsonl
```

Prepared inputs are linear ProPhoto H×W×3 NumPy arrays, ProPhoto RGB16 TIFFs
or JPEGs (untagged means sRGB). RAW takes the original file, its matching
Adobe Standard camera profile and the local folder containing Adobe Color
and Adobe Monochrome XMPs. Only cameras accepted by `sg_raw_prepare` can
exercise exposure, temperature, tint and profile selection. The RGB tests
start at `develop.apply`. Neither path uses Apple RAW.

The quick run covers each scalar, including Calibration, black and white
treatment, all three vignette styles, each mixer channel, grading wheel
and the middle knot on the composite and three channel curves. The optional
preset profile stays null. It tries
endpoints, ±50 when in range and small steps around neutral. It activates
parents such as sharpening for radius. Crop edges stay on their side of
centre, split points stay ordered and quarter turns are discrete. Sensor
orientation comes from the input. The quick run selects one pair per
control on average. `--full` covers every pair at all four corners. Both
run 200 dense edits from seed 74, alternating colour and monochrome. Use
`--start` and `--count` to partition a run. Include all adjacent settings
in one batch to test jumps. Reduced RAW frames can reuse intermediate
results across edits. To reproduce a cache-dependent difference, keep the
case order and rerun from the start of the sequence.

The sweep compares every preview pixel to the clipped export reduced by
area in linear light. It reports mean and p95 D50 ΔE00. The limits are
strictly below 1 and 3. The preview defaults to a 2048 px long edge, or
half size for smaller pictures. `--edge` reduces the source before both
renders, so a small-grid result cannot establish native-size parity.
Seams and reversals are checked on smooth charts. The ramp check exempts
intentional tints, spatial effects and border-generating transforms as
appropriate. It detects interior flat runs bounded by visible steps.
Negative channels and values above white are valid before encoding.

The same recipes also run through `sg_preview_render` on the same reduced
input as the Zig preview. This requires Metal and a preview long edge of
at most 4096 px. The sweep reuses one preview per picture.
RAW comparisons use built-in Colour or Monochrome on both paths, while
the separate Lightroom comparison uses the supplied Adobe profiles.
`metal_max` is the largest absolute channel difference in linear ProPhoto
after gamut mapping the Zig output and decoding the Metal RGB16 result. Above
0.00015 the sweep flags `metal` and reports `metal_mean` and `metal_p95`
in ΔE00. The separate `preview` flag compares Zig to its scaled export.
Benchmarks and the two extra strip checks run only in Zig.

For a full-size confirmation, omit `--edge` on real inputs. Supply
`--recipes path.json` to select named cases. Use the following shape, with
the two TIFF paths present only for a native RAW comparison.

```json
{
  "daylight": {
    "edits": {"exposure_ev": 0.25, "contrast": 12, "texture": 8, "vibrance": 18, "saturation": -6, "sharpen": 35},
    "reference": "first.tif",
    "repeat": "second.tif"
  }
}
```

Use the [reference catalogue](reference-rendering.md#reuse-the-silvergrain-catalogue).
Verify the requested settings against Lightroom readback. Both references
must be identical in RGB16. Each native candidate also needs nine reliable
zero-offset registration tiles and linear Y SSIM above 0.99. All pixels
count, including unregistered regions. A registration failure prevents a
pass. Keep original photos, profiles, recipes, captures and logs private.

For timings run `--bench` on prepared RGB under the quiet queue. Use
`--recipes` or short ranges to stay within each reservation. Run full
sweeps and scoring batches in the heavy queue.

```sh
"$slot" quiet "$py" Scripts/develop_sweep.py "$prepared" --bench --full \
    --start 0 --count 10 > .build/bench.jsonl
```

The two samples per edit cover the native and preview input dimensions in
the log. They measure the in-place Zig stages after input preparation,
excluding the copy, scoring and file I/O. Peak bytes count the working
picture plus maximum live scratch allocations. This excludes thread stacks,
allocator padding, the harness and camera preparation. Compare times only
at like dimensions. A single measurement identifies candidates for repeated
timing. It does not establish slider-to-screen latency.

With an original RAW, `--bench` measures the prepared camera render through
delivery, including output allocation. RAW owns its scratch buffers, so this
mode reports `peak_resident_bytes` for the whole process sampled every 2 ms,
including both prepared frames. Brief peaks can be missed. Keep this figure
separate from `peak_bytes` on RGB. Preparation, file I/O and scoring are
outside the timing. Use edits without reference paths when timing.
