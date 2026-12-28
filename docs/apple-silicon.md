# Apple silicon for flowstate

**Try smaller Bayer jobs first. Keep the picture in shared memory when using Metal.** Both changes can speed up the existing stages without touching their maths. Delivery is the next candidate. Use one implementation for each stage and keep the same pixels on every Mac.

This study addresses [#119](https://github.com/paulbalaji/flowstate/issues/119). The [chip table](apple-silicon-chips.md) lists every Mac chip from M1 to M6 with sources.

## Decisions for [#74](https://github.com/paulbalaji/flowstate/issues/74)

| Rank | Change | M5 Pro evidence | Extra storage avoided | Upkeep and pixel risk |
|---|---|---|---|---|
| 1 | Give Bayer rows to the existing strip scheduler | 1.28× and 1.40× at 63 vs 8 dispatch jobs | No extra picture | Small. Preserve colour pass boundaries. Both hashes matched. |
| 2 | Let Zig and Metal share buffers | One warm full-size RGBA16 copy cost 3.01 to 3.14 ms | 192 MB per duplicate output | Small native bridge. Lifetime and stride errors can corrupt frames. |
| 3 | If already using Metal, finish ProPhoto delivery there | Saved 5.33 to 6.18 ms per full-size frame | No duplicate on readback with shared output | Small kernel. Exact on these inputs. Recheck dark tones on older GPUs. |
| 4 | If staying on CPU, batch the delivery lookup | 2.12× and 2.13× full size with Accelerate | No extra picture | Two 12 KiB scratch arrays per worker. Check the last table index. |

These gains overlap. Choose one way to do delivery. Faster JPEG encoding lost quality, and the simple GPU demosaic changed interpolated samples. Neither is a replacement. No product behaviour changed.

## What ran

flowstate `ee210ec`, Zig 0.17.1 safe, macOS 27.3, Apple M5 Pro, 48 GiB. Local `sysctl hw` reported 5 Super cores and 10 Performance cores. The Metal device reported unified memory. Only this Mac was timed, in exclusive benchmark slots with other queued builds paused. Times are wall-clock medians after warm-up unless marked GPU. MB and GB are decimal.

Two previously studied [Photography Blog GR III samples](https://www.photographyblog.com/reviews/ricoh_gr_iii_review), 29 and 43. The DNG tests used the original 14-bit lossless strip (6,112 × 4,064 sites) and active area (6,020 × 4,024). Later stages used fixed ProPhoto RGB16 TIFFs from those scenes, delivered at 6,000 × 4,000 or resized to 2,048 × 1,366. The timings isolate each stage. No Lightroom parity or model-wide camera check was run. No tuning, exclusions or unseen frames. The full core sweep and the Display P3 tag check used scene 29. Other bodies, modes, worst-case edits and an actual display were outside this test.

## Compiler target

**Keep the M1 target.** The CPU names below are compiler options on the same M5 Pro. Zig 0.17.1 lists `apple_m1` through `apple_m5` in `zig targets`. Its `std/Target/aarch64.zig` enables `.sme2` on M4 and `.sme2p1` on M5. The engine objects had identical `__TEXT,__text` sections for M1, M2 and M3. M4 and M5 emitted different code.

I built the same engine with measurement entry points, changing only the CPU model. Two batches reversed the target order. Each cell is the median of ten warm runs. Decode excludes parsing. Reconstruction includes clipping, interpolation and restoring measured sites. JPEG is the unchanged ImageIO control at 0.92. Both Develop and JPEG use independent fixed preview inputs.

| Scene | Target | Decode ms | Reconstruct ms | Develop ms | JPEG ms |
|---|---|---:|---:|---:|---:|
| 29 | apple_m1 | 117.50 | 88.40 | 38.29 | 8.91 |
| 29 | apple_m2 | 118.07 | 88.19 | 37.70 | 9.29 |
| 29 | apple_m3 | 115.81 | 88.98 | 38.04 | 8.85 |
| 29 | apple_m4 | 118.24 | 89.32 | 38.29 | 9.31 |
| 29 | apple_m5 | 117.54 | 89.47 | 37.38 | 9.00 |
| 43 | apple_m1 | 115.84 | 97.51 | 37.22 | 10.17 |
| 43 | apple_m2 | 117.14 | 98.95 | 37.50 | 10.16 |
| 43 | apple_m3 | 116.99 | 98.06 | 37.70 | 10.19 |
| 43 | apple_m4 | 116.72 | 98.07 | 37.66 | 10.17 |
| 43 | apple_m5 | 116.59 | 98.37 | 38.23 | 10.18 |

SHA-256 matched across all targets and both batches per scene for the unpacked sensor, active RGB16, linear input, edited f32 and JPEG bytes. M5 improved Develop by about 0.9 ms on 29 and lost 1.0 ms on 43. There is no consistent case for multiple builds. Use one build even on SME-capable Macs.

Every target missed the 35 ms Develop budget on both scenes. The mix used contrast +25, whites +15, blacks −12, shadows +35, highlights −45, darks +10, orange saturation +16, vibrance +17, saturation +6, highlight grading (45°, 8, +1), texture +20, clarity +40, dehaze +7, luminance 10, chroma 15, sharpening 35, vignette −12 and grain 10. It excludes delivery, geometry and screen updates.

## Cores and memory traffic

The current Bayer implementation divides each pass between the caller and seven threads. For a controlled test I replaced only the work division and kept the gap of one row between colour workers. Finish those rows after the join. Neighbouring workers can otherwise read a pixel while another worker writes it. The following comparison uses the same dispatch callback for every column, including eight jobs. Seven runs per cell. The eight-job column is a scheduling control. The original implementation is timed in the compiler table above.

| Scene | 8 jobs ms | 32 jobs ms | 63 jobs ms | 126 jobs ms |
|---|---:|---:|---:|---:|
| 29 | 93.61 | 75.31 | 73.23 | 73.48 |
| 43 | 106.89 | 80.09 | 76.24 | 78.33 |

All four splits matched the original active RGB16 on both frames. Use the existing `develop.strips` helper in `bayer.runPass` and aim for roughly 64 rows here. Retest the other Bayer variants, especially those sharing direction estimates.

A separate pool of persistent workers varied concurrency, taking row ranges dynamically. Workers and jobs are different quantities. Worker counts were requested, with core placement left to macOS. These are user-initiated runs on scene 29. Three repeats for reconstruction, seven at preview and five at full size. Copy, delivery and Clarity used about 32 rows per job, reconstruction 64.

| Stage | 1 worker ms | 5 workers ms | 8 workers ms | 15 workers ms | 20 workers ms |
|---|---:|---:|---:|---:|---:|
| Reconstruction | 365.87 | 109.80 | 85.22 | 64.03 | 62.27 |
| Preview delivery | 8.57 | 2.00 | 1.38 | 0.93 | 0.94 |
| Preview Clarity +40 | 16.92 | 4.17 | 3.27 | 2.29 | 2.42 |
| Full RGB copy | 4.88 | 2.64 | 2.18 | 2.32 | 2.34 |
| Full delivery | 70.52 | 17.74 | 11.25 | 7.07 | 6.99 |
| Full Clarity +40 | 218.82 | 56.36 | 37.42 | 24.36 | 25.10 |

- Let all cores take work. Extra workers beyond 15 gave little benefit. In the strip sweep, preview Clarity took 2.28 ms at 32 rows and 3.82 ms at four. Full Clarity took 21.61 ms at 64 rows and 78.52 ms at four. Each strip must initialise its vertical window. Point operations tolerate smaller strips.
- Use [user-initiated priority](https://developer.apple.com/documentation/dispatch/dispatchqos/userinitiated) while someone waits. Utility at 15 workers took 141.01 ms for reconstruction and 134.27 ms for full Clarity. Short preview results were much closer. This is scheduling behaviour in a shared environment. No measurement identifies which core ran a thread. Leave background work at utility and avoid pinning or building a private pool.
- Follow [Apple's scheduling guidance](https://developer.apple.com/documentation/apple-silicon/tuning-your-code-s-performance-for-apple-silicon) on larger machines. Offer several jobs per active core. On Ultra, add jobs for point operations first. For neighbourhoods use independent images or wide tiles with adequate overlap before making the strips very short.

### Where bandwidth matters

Full RGB copy plateaued near eight workers at 265 GB/s (576 MB read plus written in 2.18 ms). Below are **minimum useful bytes**, counting each stage's required inputs and outputs. They exclude cache re-reads, write allocation and scratch unless specified. I calculated effective rates from payload and elapsed time. No hardware counters were used.

| Stage | Minimum B/pixel | Effective GB/s on 29 | Interpretation |
|---|---:|---:|---|
| Lossless strip | 3.08 | 0.65 | 26.85 MB compressed plus 2 B/site. Serial entropy and predictor work. |
| Bayer reconstruction | 8 | 3.0 | Sensor in, RGB16 out. Multiple passes and neighbours cost more. Substantial scaling beyond eight workers. |
| RGB f32 copy | 24 | 265 | Bandwidth limited. |
| f64 colour matrix | 48 | 203 | Preview only. Close to the copy rate, little arithmetic per byte. |
| Clarity | 52 | 51 | RGB read twice, written once, two f32 moments written and read. Strip overhead and maths matter. |
| ProPhoto delivery | 20 | 68 | RGB f32 to RGBA16. Index maths and interpolation still matter. |
| ImageIO JPEG | 4.21 | 1.2 | BGRA plus compressed output. Codec work dominates. |

Only copy clearly hit a bandwidth ceiling. More threads still helped delivery and Clarity. The minimum alone cannot establish a bottleneck.

## Accelerate and SME

The local `sysctl hw` output reports `FEAT_SME`, `FEAT_SME2` and `FEAT_SME2p1`, with a maximum streaming vector length of 64 bytes. [Accelerate](https://developer.apple.com/documentation/accelerate) selects implementations at runtime. Its public API does not identify the instructions used. [M4 measurements](https://scalable.uni-jena.de/opt/sme/micro.html) motivate testing contention. They do not establish the M5 Pro unit count.

Scene 29 at 2,048 px, same strip sizes, median of seven for matrix and lookup, five for Clarity. The second scene gave the same ordering.

| Operation | Zig 1 worker ms | Alternative 1 worker ms | Zig 15 workers ms | Alternative 15 workers ms |
|---|---:|---:|---:|---:|
| 3 × 3 ProPhoto to linear sRGB, vDSP_mmulD | 2.01 | 5.75 | 0.66 | 2.55 |
| Same matrix, BNNS dense f32 | 2.01 | 5.71 | 0.66 | 1.02 |
| Clarity +40, vImage separable convolution | 16.85 | 42.54 | 2.57 | 6.01 |
| ProPhoto delivery, blocked vDSP_vlint | 8.84 | 3.96 | 1.07 | 0.55 |

The matrix used the engine coefficients and f64 reference arithmetic. The f32 BNNS run excluded conversion to narrower inputs. Worst absolute differences across both scenes were 4.44 × 10⁻¹⁶ for vDSP and 2.45 × 10⁻⁷ for BNNS. The two-plane vImage blur kept the partial end taps, extended edges and Zig measurement and adjustment. Its maximum pixel difference was 3.88 × 10⁻⁶. Keep Zig for both operations. The SDK declarations are in `vDSP.h` (matrix multiply), `BNNS/bnns.h` (batched fully connected filter, deprecated) and vImage `Convolution.h` (separable PlanarF).

Only the lookup justified direct SME work. These full-size times use 32-row jobs, five repeats, scene 29. All four methods gave identical RGBA16 on both frames and both sizes.

| Workers | Current Zig ms | Blocked scalar interpolation ms | Blocked vDSP ms | SME2 indices + vDSP ms |
|---|---:|---:|---:|---:|
| 1 | 75.18 | 47.52 | 34.17 | 66.34 |
| 5 | 17.09 | 11.31 | 7.90 | 27.23 |
| 15 | 6.86 | 4.32 | 3.32 | 10.27 |

Most of the win came from separating the loops in blocks of 1,024 pixels. The blocked controls used Clang 21 and the same rounding. The direct test used Clang’s `arm_sme.h` and `arm_sve.h` with four-vector loads, min/max, square root and stores for indices, with vDSP still doing the irregular reads. Disassembly confirmed `smstart` and multi-vector instructions. Switching modes per block is included. Drop this variant. It says nothing about large matrix products.

For the normal 48 dispatch jobs, CPU delivery went from 8.32 to 3.93 ms and 8.42 to 3.96 ms full size. At preview it went from 0.98 to 0.55 ms and 1.02 to 0.52 ms. Try blocking in Zig first. If using vDSP, duplicate the final entry because the SDK's `vDSP.h` specifies `A[b+1]` even for an integer index. Test every code and out-of-range input before switching.

## Shared memory and Metal

A single allocation worked from DNG decode through Zig to an RGBA16 texture. It held separate spans for live sensor, camera RGB and linear RGB data. The decoder and demosaic cannot overwrite each other's inputs. Once the sensor span was dead, the output reused it. The layout check omitted the camera profile and exercised a saturation edit. Separate delivery checks used real profiled inputs. A GPU blit back for verification matched all bytes at both sizes on both scenes, including the alternative IOSurface route. No window presentation, compositor or display profile conversion was timed.

Scene 29, warm median of 11 copies or wraps and nine fresh allocations. A fresh copy includes Metal allocation. Wrapping includes a texture view for RGBA16. The columns are alternatives.

| Picture | Payload MB | Copy to existing storage ms | New Metal buffer with copy ms | Wrap existing pages ms |
|---|---:|---:|---:|---:|
| Preview RGB f32 | 33.57 | 0.509 | 1.946 | 0.003 |
| Preview RGBA16 | 22.38 | 0.333 | 1.218 | 0.005 |
| Full RGB f32 | 288 | 4.423 | 18.662 | 0.018 |
| Full RGBA16 | 192 | 3.008 | 13.857 | 0.017 |

Removing both warm copies would save 55.95 MB of duplicates and about 0.84 ms per preview, or 480 MB and 7.43 ms per full frame if both exist. Each copy reads and writes the entire payload. Reusing an allocation saves only the copies actually made. It cannot remove the conversion from RGB f32 to RGBA16.

1. Prefer a pooled shared Metal buffer with its contents lent to Zig. For decoder-owned memory use one contiguous VM allocation, align the start and round its length to whole pages (16,384 B here). [Apple's no-copy API](https://developer.apple.com/documentation/metal/mtldevice/makebuffer%28bytesnocopy%3Alength%3Aoptions%3Adeallocator%3A%29) wraps it. Keep an explicit owner or use the deallocator to release it once. Check for allocation failure.
2. Use shared storage and default CPU caching. `MTLResource.h` describes write-combined memory for data the CPU will “write into, but never read”. Finish CPU writes before submission. Wait for command completion or a [shared event](https://developer.apple.com/documentation/metal/mtlsharedevent) before reading or reusing GPU writes. Keep the owner alive until the last consumer finishes. Use completion callbacks in the app.
3. Keep RGB packed (`packed_float3`). For RGBA16, `MTLBuffer.h` says the texture “shares storage with this buffer”. Query `minimumLinearTextureAlignmentForPixelFormat` for offset and row bytes (16 B here, `MTLDevice.h`). If rows require padding, honour the stride throughout or use a final conversion. The current packed stage cannot skip padding.
4. For a consumer requiring IOSurface, create the surface first, check its actual stride, lock and unlock around CPU access and create a texture on plane zero. The test used `l64r` (`CVPixelBuffer.h`, 16-bit little-endian RGBA). `IOSurfaceRef.h` calls locking a “bound on CPU access”. Keep GPU synchronisation separate. There was no need to combine both ownership schemes.

On an 8 GB Mac, even one 60 MP frame needs 720 MB for RGB f32, 480 MB for RGBA16 and 480 MB for two moment planes before the camera data, caches or OS. Avoid duplicate buffers and limit concurrent full-size pictures first. If still under pressure, tile with the correct neighbourhood halo and compare seams against the whole frame.

### GPU estimate

Nine warm runs. Each kernel used 256 threads per group, a multiple of the device's [execution width](https://developer.apple.com/documentation/metal/mtlcomputepipelinestate/threadexecutionwidth) of 32. The stream control copied RGBA16. The delivery kernel used [safe maths](https://developer.apple.com/documentation/metal/mtlcompileoptions/mathmode), the Zig table, explicit interpolation and rounding. The macOS 27.3 SDK marks `mathMode` as available from macOS 15 in `MTLLibrary.h`. Check `fastMathEnabled = false` separately on macOS 14. Wall time includes encoding the command, submission and waiting. The GPU column uses command timestamps.

| Scene | Size | Stream GB/s | Zig delivery ms | Metal wall ms | Metal GPU ms | Different RGBA16 codes |
|---|---|---:|---:|---:|---:|---:|
| 29 | Preview | 259 | 0.98 | 0.40 | 0.23 | 0 |
| 43 | Preview | 242 | 1.01 | 0.42 | 0.24 | 0 |
| 29 | Full | 268 | 8.11 | 1.93 | 1.74 | 0 |
| 43 | Full | 264 | 8.25 | 2.92 | 2.19 | 0 |

The 480 MB delivery pass has a streaming estimate of about 1.8 ms at 266 GB/s. That leaves little headroom in the kernel. Keep it next to other GPU work. A full picture still needs camera processing, edits, output colour conversion and file compression.

A deliberately simple bilinear Bayer kernel took 1.26 and 1.19 ms wall time and reproduced every measured site. Missing channels disagreed with the directional Zig result. Mean absolute errors over **all** RGB16 channels were 26.40 and 35.36 codes. Reject those pixels. At 266 GB/s the 194 MB minimum takes 0.73 ms. A hypothetical two-pass implementation moving 20 B/site would need at least 1.82 ms at that rate, before directional maths, extra reads and synchronisation. A correct port would need its own timing.

## JPEG, ProRes and the Neural Engine

The app already uses ImageIO in `Imaging.jpeg`. I compared the same sRGB BGRA8 pixels against a hardware-required VideoToolbox session. Both produced in-memory JPEG bytes. Timings include collecting compressed data, exclude preparing the input and creating the reusable video session, and use seven preview or five full runs. Quality values are API settings. The resulting sizes differ. PSNR compares decoded 8-bit RGB against the input, using the same decoder.

| Scene | Size | Quality | ImageIO ms | Hardware ms | ImageIO MB | Hardware MB | ImageIO dB | Hardware dB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 29 | Preview | 0.92 | 7.69 | 2.99 | 0.522 | 0.581 | 44.24 | 40.46 |
| 43 | Preview | 0.92 | 8.77 | 2.71 | 0.654 | 0.707 | 38.75 | 37.47 |
| 29 | Full | 0.92 | 83.88 | 17.14 | 5.00 | 5.17 | 45.61 | 40.58 |
| 43 | Full | 0.92 | 68.65 | 16.72 | 4.48 | 4.89 | 43.76 | 39.24 |
| 29 | Full | 1.00 | 220.77 | 20.23 | 18.07 | 11.68 | 48.12 | 41.48 |
| 43 | Full | 1.00 | 214.15 | 19.93 | 17.40 | 10.77 | 48.65 | 39.85 |

- **Keep ImageIO for delivery.** At 0.92 the hardware session was 4.11× to 4.89× faster full size, yet produced larger files with lower PSNR. Parsing SOF0 showed 4:2:0 from both at 0.92. ImageIO gave 4:4:4 at 1.00, hardware stayed at 4:2:0. A separate Display P3 tag probe found 536 ICC bytes in ImageIO APP2 and zero in VideoToolbox, even with the pixel buffer attachment and accepted ICC property. The sRGB outputs had no APP2 ICC payload on either route. Consider hardware only for disposable previews after checking quality at the actual cache setting.
- `VTCompressionProperties.h` says “only use hardware encode and return an error if this isn't possible”. Required creation succeeded and the encoder ID ended in `jpeg.ajpeg`, listed by VideoToolbox as hardware. The optional hardware status query returned −12900, unsupported. ImageIO's internal hardware use is unknown. [Apple's quality key](https://developer.apple.com/documentation/videotoolbox/kvtcompressionpropertykey_quality) does not guarantee losslessness at 1.
- **Keep DNG lossless JPEG in Zig.** Generic JPEG hardware decode was advertised. Hardware-required session creation succeeded for both 3,056 × 4,064 two-component streams, then both SOF3 callbacks returned −12910 with no pixels. The SDK names this `kVTVideoDecoderUnsupportedDataFormatErr` in `VTErrors.h`. No conclusion about untested RAW modes.
- **Skip ProRes and the Neural Engine.** [ProRes](https://www.apple.com/support/assets/docs/products/finalcutpro/Apple_ProRes_June_2014.pdf) encodes video frames. Introducing that intermediate does not solve either JPEG task. [Core ML](https://developer.apple.com/documentation/coreml) uses the Neural Engine for models. There is no trained model in these deterministic stages. Revisit for a separately validated mask or denoising model.

## Estimates for other Macs

**Every performance number below is an estimate.** The bandwidth inputs are based on Apple's [M1 comparison](https://www.apple.com/newsroom/2021/10/introducing-m1-pro-and-m1-max-the-most-powerful-chips-apple-has-ever-built/), [M3 Max](https://support.apple.com/en-us/117736), [M3 Ultra](https://support.apple.com/en-gb/122211), [M5 Ultra](https://support.apple.com/en-euro/128107) and [M5 Pro](https://support.apple.com/en-gb/128108) specifications. These are scenarios for choosing tests.

| Estimated scenario | Assumed GB/s | Bayer speedup vs 8 workers | Full warm copies saved ms | GPU delivery floor ms |
|---|---:|---:|---:|---:|
| Base M1 | 68 | 1.0× | 33.5 | 8.1 |
| M3 Max, 16 CPU cores | 400 | 1.36× | 5.7 | 1.4 |
| M3 Ultra, 32 CPU cores | 819 | 1.84× | 2.8 | 0.68 |
| M5 Ultra, 36 CPU cores | 1,200 | 1.94× | 1.9 | 0.46 |

The Bayer scenario extrapolates the measured 8-to-15-worker curve as (cores / 8) raised to 0.44. It ignores differences in core speeds and will overstate gains if scheduling, serial work or memory limits intervene. M1 may still gain from better load balance. The other columns scale 7.43 ms of copies and the 1.8 ms GPU floor by 307 divided by assumed bandwidth. Memory saved is identical across chips. Neither model includes submission overhead. Do not extrapolate codec, SME or Accelerate speedups from bandwidth. Run those locally before selecting a path. Prefer feature checks and one shared implementation over chip-name switches.

## Cold RAW rows in Try and Grid ([#140](https://github.com/paulbalaji/flowstate/issues/140))

Measured on the 48 GiB M5 Pro at `430a8d0f`, Zig 0.17.1 safe and Swift 6.4.4 release.
Twelve different public RAWs in the same order throughout (ZR, two R6 III,
three α7 IV, three Q3, two 5D IV and GR III). Storage was warm. Each pair
alternated in an exclusive timing slot, with one warm-up pair then five pairs.
Times are medians. CPU includes all threads. RSS is the median process peak
in decimal MB.

| Two concurrent opens, twelve photos | Before ms | After ms | Before CPU s | After CPU s | Before RSS MB | After RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Data and SHA-256 → verified original | 3387 | 3413 | 35.85 | 35.83 | 1829 | 1685 |
| No colour noise reduction → import default 25 | 3528 | 3734 | 36.88 | 39.72 | 1685 | 1726 |

The standalone decode used empty edits. Try filters colour noise before
reducing to 1,024 px. That added 206 ms. The difference between the two
ways of reading and checking a file was within the spread. These are
separate paired runs, so their absolute times also vary.

Decoding a quarter of the sites would remove at most 75% of work that
scales linearly with the number of sites. Even assuming the entire 90%
decode share scaled that way, the saving would be 67.5% of serial opening
time. Reading, verification and some unpacking remain. This is an optimistic
estimate only. Skipping sites changes the picture, so we did not try it.

At 1,320 × 830 with four columns, SwiftUI requested **sixteen** tiles
while the counter waited for the first twelve. The offscreen test selected
400 entries cycling the same twelve originals, pinned Exposure +0.60,
Contrast +24 and Vibrance +28 after 200 ms, and flushed the view when all
twelve pictures were available. With two opens, preparation had a median
160 ms head start. Four of five runs still completed thirteen opens. A
preset change cancels the previous requests, but a decode already running
can finish while a second request for the same digest starts. The median
gap from the last required open to the flush was only 22 ms. The old
one-second difference is not a fixed cost of drawing a preset.

### Keep two opens for a cold Try

| Twelve distinct originals | Two | Up to four |
|---|---:|---:|
| First tile ready, ms | 942 | 438 |
| All twelve ready, ms | 3981 | 3603 |
| CPU from pin to flush, s | 41.86 | 47.77 |
| Peak RSS, MB | 2227 | 3135 |
| Completed opens | 13 | 15 |

Tested up to four opens within a quarter of physical memory, allowing
32 bytes per source pixel plus 256 MiB per file, with one open on 8 GiB.
The last tile improved only 1.10×, below the 1.15× gate, with overlapping
ranges and 41% more peak memory. All twelve tile hashes matched. Rejected
before slider and scroll checks. The small-memory limit was not tested
on hardware.

With the **same first twelve** and four more distinct originals in the
next row, the two-open run finished a median sixteen opens before the
twelfth tile. It took 4,622 ms, versus 3,734 ms for just the twelve
standalone opens at the same noise setting. The 888 ms gap includes
scheduling, overlapping renders and the fourth row. The flush followed
the last required open by a median 16 ms. These runs explain the scale
of the earlier gap. They cannot reconstruct the precise order in the
original trace.

| Sixteen distinct originals | Two | Up to four |
|---|---:|---:|
| First tile ready, ms | 932 | 974 |
| First twelve ready, ms | 4622 | 3799 |
| CPU from pin to flush, s | 50.61 | 51.96 |
| Peak RSS, MB | 1990 | 3138 |

Four opens helped throughput here (1.22×). First-tile times overlapped
and peak memory rose 58%. The twelve-original case still fails the gate.

### Reject retaining recent imports for Try

We tried keeping up to twelve 1,024 px RAW reductions from the most recent import work
in memory on Macs above 8 GiB. Add saves a camera thumbnail first, then
makes Loupe in the background. Copy makes Loupe as it reads the new file.
Neither previously retained a 1,024 px reduction. We averaged Loupe's
colour-filtered native frame directly to Try's size. Reducing
the 2,048 px image again would change pixels. Repairs followed as usual.

Reuse requires the same digest, colour noise settings and file stamp.
A miss takes the usual verified path. Memory pressure clears the reductions.
There are zero additional bytes on disk. The 1,024 × 683 RGB float plane
takes 8.39 MB per photo, about 101 MB for twelve, plus metadata.

| Twelve RAWs | Before ms | After ms | Before CPU s | After CPU s | Before RSS MB | After RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Add through camera thumbnails | 851 | 880 | 0.75 | 0.76 | 407 | 407 |
| Add through all Loupe files | 7456 | 7899 | 41.71 | 44.26 | 2191 | 2259 |
| Open and render Exposure | 3846 | 105 | 38.89 | 1.21 | 2347 | 2259 |
| Add through Exposure | 11303 | 8010 | 80.39 | 45.49 | 2347 | 2259 |

These are stage timings. The test listed references, added them, made
Loupe files in order, then opened and drew two tiles at a time. It excludes
catalogue writes and window presentation. RSS includes earlier stages.
All twelve hit in every run. The extra work through Loupe cost 5.9%, but
the combined time improved 1.41× and CPU fell 43%. The twelve tiles and
36 saved JPEGs matched byte for byte. A batch that shared a scratch folder
with a suspended check was discarded and repeated in separate folders.

A separate check matched Grid and edited Try pixel hashes on 27 originals
across the seven cameras. It included high ISO, 5D IV Dual Pixel, mRAW
and sRAW, R6 III RAW and C-RAW, both Canons' converted DNGs, Sony's
compressed, uncompressed and lossless modes and eight ZR sizes or crops.
The iPhone check covered only lossless JPEG ProRAW. JPEG XL and Bayer DNG
were not checked. A changed colour noise setting missed the cache on all
27 files. A synthetic replacement still failed the original check.

Reverted `fb5d349e`. On a shoot of 500 RAWs, every photo pays the
extra import cost and only the last twelve can benefit. The 5.9% longer
wait through Loupe outweighs this narrow win.

### Keep a single Grid reader for fresh Add

On the same twelve RAWs, compared one thumbnail actor with two, assigning
each digest to one actor and keeping both apart from the viewer. Add
had saved camera thumbnails for all twelve. None needed RAW preparation,
above the plan's 80% saved-hit cutoff for a second decoder.

| Fresh Add | One ms | Two ms | One CPU s | Two CPU s | One RSS MB | Two RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| List, verify and save camera pictures | 826 | 828 | 0.720 | 0.723 | 407 | 407 |
| Read twelve Grid tiles | 21 | 15 | 0.027 | 0.029 | 408 | 409 |
| Add through the first twelve tiles | 847 | 844 | 0.747 | 0.752 | 408 | 409 |
| Ten warm Fit changes with thumbnail requests | 37 | 35 | 0.032 | 0.033 | 794 | 794 |

The test requested thumbnails together after resolving the references.
Fit changed Contrast while requesting the other eleven thumbnails again.
The twelve image hashes matched. Reading tiles alone improved 1.40×,
but saved just 6 ms. The first screen including Add improved 1.00×,
below the 1.30× gate. Reverted. Investigate reference reads and metadata
before adding more thumbnail workers. This excludes catalogue publication,
window presentation and the later background Loupe pass.

### Grid after adding 60 RAWs

Keep Grid as it is. At `2492c98b` we traced Add and selecting the last
photo as soon as Add finished, in a 1,320 × 830 workspace with 242 pt
thumbnails. Three full rows of three and the filmstrip accounted for all
18 distinct photos requested at the start. At the end, Grid also showed
a sliver of a fourth row. All 30 completed requests after the jump used
camera thumbnails for the last 18 photos. Twelve appeared in both Grid
and the filmstrip. We found no earlier rows holding up the destination
screen. We checked request order only. There was no Grid change to
measure against the 1.5× target. Sharing reads between Grid and the filmstrip would be a
different experiment.

### Give full rows priority in Try

The fourth row did intersect the viewport. Its top was at 664 pt and
the viewport ended at 786 pt. Of each tile's 217 pt, 122 pt were visible.
The earlier 888 ms difference included the work on these four partially
visible photos. The previous timer counted only the twelve fully in view.

Rechecked on the same M5 Pro with the first twelve and four distinct
neighbours above, in a 400-photo selection cycling those sixteen
originals. Each run used a fresh process and the same saved previews.
The workspace was 1,320 × 830 pt with 242 pt preferred thumbnails. We
pinned the same Exposure preset 200 ms after entering Try. The clock
starts at pinning, so previous reads can already be under way. We polled
for edited previews and flushed the window at twelve and sixteen.
These are availability times in a background workspace, excluding screen
presentation. Zig 0.17.1 safe, Swift 6.4.4 optimised. Medians of five
alternating pairs after a warm-up pair in exclusive slots, against
`2492c98b`. CPU and peak RSS are cumulative at each milestone from
pinning and process launch respectively.

| Ready | Before ms | After ms | Before CPU s | After CPU s | Before RSS MB | After RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| First of twelve | 1068 | 138 | 11.09 | 1.12 | 1821 | 1264 |
| Twelve | 4422 | 3408 | 49.72 | 38.50 | 2190 | 2273 |
| Sixteen | 4422 | 4441 | 49.72 | 49.57 | 2190 | 2273 |

Keep two concurrent opens. Use the current tile bounds when a slot frees
up, favouring the pointer and current photo among equally visible tiles.
A new preset waits for an earlier open of the same photo to finish. An
additional trace jumped to the end with two opens in flight. Both finished.
Every subsequent open belonged to the last screen.

All five pairs delivered twelve at least 15% sooner, with a median
speedup of 1.30×. The first tile arrived sooner in four pairs. The old
order varied enough to beat the new one once. All sixteen finished
0.4% later at the median. Median peak RSS rose 3.8%, within the 5% noise
threshold. Cache limits are unchanged. All sixteen edited tile hashes
matched in every run.

A separate comparison of the 27 files listed in the import experiment
matched Grid and edited Try hashes across all seven cameras, with the
same iPhone exclusions.

## Lens correction on RAW open

For [#140, lead 22](https://github.com/paulbalaji/flowstate/issues/140), the Q3 warp justified a vector trial. It took 169.44 ms of 499.16 ms for RAW preparation on the M5 Pro, above the 100 ms threshold. The untimed warp control took 494.73 ms for preparation.

These are medians of seven alternating runs after one warm-up per build, in an exclusive timing slot on macOS 27.3.1. Zig 0.17.1 safe targeted M1. Each process read the same Fotopolis Q3 ISO 1600 DNG (L1000161, 9,520 × 6,336) before timing `sg_raw_prepare` with the built-in profile. The inner timer covered `warp_probe.correct`, including strip allocation and conversion to RGB16. Neither time includes display or export encoding.

Keep the paired projection with the cubic sampler inlined. Reading contiguous taps and pairing positions alone changed the Q3 warp from 164.47 to 165.50 ms. No body gained 5% in that trial. The second trial also moved the identity check outside the column loop and took the phase from the low five bits of the position in units of 1/32 pixel. The reversed vertical grid still rounds up to phase 32.

The final comparison alternated the original and second trial with identical instrumentation, using the same protocol as above. Peak resident memory is the largest process high-water mark in the seven measured runs, in decimal MB. The warp sped up on all four. The ZR change in total preparation was below the 5% threshold.

| Camera | Warp before ms | Warp after ms | Warp speedup | Prepare before ms | Prepare after ms | Peak before MB | Peak after MB |
|---|---:|---:|---:|---:|---:|---:|---:|
| Q3 | 164.78 | 138.07 | 1.19× | 471.46 | 445.09 | 819.28 | 819.28 |
| ZR | 53.36 | 39.99 | 1.33× | 224.74 | 218.47 | 380.40 | 380.40 |
| R6 Mark III | 62.81 | 44.41 | 1.41× | 294.60 | 276.81 | 502.51 | 502.46 |
| α7 IV | 62.48 | 44.08 | 1.42× | 181.64 | 163.77 | 439.88 | 439.84 |

Full corrected RGB16 Wyhash values matched on L1000161, Nikon_ZR_FX_L, ddddavid_95A1895 and ILCE-7M4_ISO_100_14bits_Compressed_RAW. Excluded pblog_nikon_zr_02 (High Efficiency★, status 12 before correction). The regression test hashes the float output for the four lens fits on synthetic odd crops, both phase grids, four orientations and one, three and five strip jobs. No tuning or Lightroom comparison.

Keep the tap order and separate rounding of products and sums. See the Apple Silicon CPU Optimization Guide 5.0 §§3.5.4 and 3.5.7, the [Arm Neon reference](https://arm-software.github.io/acle/neon_intrinsics/advsimd.html) for FMLA and FRINTM, and [Zig 0.17.1](https://ziglang.org/documentation/0.17.1/#mulAdd) for fused rounding. The M1-targeted build emitted paired multiplies and adds separately.

## Panning at 100%

**Keep a nearby quarter of one unmasked RAW through Dehaze on Macs with at least 16 GiB.** The [second trial](#a-pan-after-editing) cut the wait for nearby Q3 detail by 96.9% to 97.4% without changing the pixels. Moving before an edit settles still requires the full calculation.

For [#140](https://github.com/paulbalaji/flowstate/issues/140) we measured the wait for a sharp section after a drag. At `2e620032` the decoded RAW was already in memory. Highlights, Shadows and Clarity still caused each move to profile the whole original and repeat all the active edits through Dehaze.

### Where the second pan went

Medians of five runs after warm-up, with stage timers added to the baseline. Times are in milliseconds unless indicated. CPU sums all threads. Peak is the highest process footprint in decimal MB from launch through the second draw. Each column is measured separately, so the medians need not add up to the total.

| Camera and ISO | Profile | Edits through Dehaze | Copy section | Release and detail | Finish and encode | Other tile work | Draw | Total | CPU s | Peak MB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Q3 100 | 100.1 | 494.8 | 1.8 | 19.7 | 10.3 | 5.2 | 0.6 | 632.3 | 3.34 | 1862 |
| Q3 12,500 | 103.9 | 509.4 | 1.7 | 19.2 | 9.2 | 5.3 | 1.0 | 655.7 | 3.43 | 2229 |
| α7 IV 100 | 64.4 | 263.5 | 1.7 | 10.5 | 8.8 | 4.6 | 0.6 | 349.8 | 1.79 | 1278 |
| α7 IV 12,800 | 68.2 | 265.5 | 1.7 | 10.5 | 8.8 | 4.7 | 0.9 | 361.4 | 1.8 | 1476 |

The timer starts when the final viewport is known and ends once Metal finishes drawing the sharp section offscreen. It excludes pointer handling, work still in flight from earlier drag events, the window server and screen refresh. The profile interval includes allocating the scene. Other tile work includes queueing, wrapping the result and preparing the display texture.

### Reject the full photo

Keeping all 724 MB of the developed Q3 cut the second pan from 663 to 20 ms at ISO 100. CPU fell from 3.43 to 0.013 seconds and peak footprint through that draw fell from 1,860 to 1,775 MB. But preparing the guides for live sliders made another full-size image. Peak footprint through the drag rose from 2,154 to 2,878 MB at ISO 100 and from 2,521 to 3,246 MB at ISO 12,500. Both exceeded the 700 MB increase allowed. At ISO 12,500 the Exposure p95 also rose from 7.88 to 8.34 ms, with 0.090 and 0.105 CPU seconds per 60 updates. Reverted `c2e9c00a`.

### Reject copying a quarter on one thread

Retaining a nearby quarter instead reduced the Q3 peak increase to 181 MB. At ISO 12,500 the second move fell from 633.92 to 17.24 ms, with 3.380 and 0.012 CPU seconds respectively. Peak footprint through that draw fell from 2,227 to 2,142 MB. But on the α7 IV at ISO 12,800, copying rows on one thread left the first move 3.65% slower across ten pairs, including a repeat because the ranges overlapped. The median rose from 342.03 to 354.52 ms, CPU from 1.796 to 1.802 seconds, with both peaks at 1,356 MB. This exceeded the 3% limit. Reverted `e7ea4bc0`.

### First trial of a parallel copy

`f31f12ec` used the existing strip workers to copy the rows. It cut the wait for a second nearby pan on the Q3 by 97%, well beyond the 40% target. The largest first-move increase was 2.50%. Peak footprint rose by at most 183 MB. **Reverted** because Sharpening p95 at ISO 12,500 on the Q3 rose by 11.99%, above the 5% limit. The [second trial](#a-pan-after-editing) addressed the cost of starting an edit.

The trial saved up to a quarter of the unmasked RAW after Dehaze, centred on the requested area, plus the whole-photo noise estimate. A hit required coverage of every pixel needed by the filters and projection. Detail, geometry, vignette, grain and delivery still ran. A longer jump replaced the section. Local edits alone still developed just the requested area and its margin.

The budget was zero below 16 GiB, including 8 GiB. On both 16 and 48 GiB the existing 65 MP limit for one decoded original bounded the quarter to 195 MB at 12 bytes per pixel. The Q3 used 181 MB. The first memory warning released the section and prevented reuse until pressure returned to normal. Leaving 100%, leaving the photo or starting a slider drag also released it. The key included the original digest, the photo or virtual copy and all edits. Masks bypassed reuse.

### Paired measurements of the parallel copy

Apple M5 Pro, 48 GiB, Zig 0.17.1 safe and Swift 6.4.4 release. Alternating original and trial builds in exclusive timing slots. One warm-up pair then five pairs per file. Q3 times varied enough to repeat both ISOs with the order reversed. All ten measured pairs per Q3 file are included below. The stage breakdown above used a separate instrumented build.

Both builds used the same 1,920 × 1,280 viewport, 160 px margin and 640 px horizontal move. Exposure +0.30, Contrast +16, Highlights −30, Shadows +24, Whites +12, Blacks −10, Texture +15, Clarity +12, Vibrance +15, Saturation +8 and default RAW colour noise reduction. Times and CPU are medians per move. Peak is the largest process footprint through each move.

| Camera and ISO | Move | Before ms | Trial ms | Change % | CPU before s | CPU trial s | Peak before MB | Peak trial MB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Q3 100 | First | 637.58 | 653.5 | 2.5 | 3.412 | 3.428 | 1773 | 1780 |
| Q3 100 | Second | 635.74 | 17.3 | -97.28 | 3.397 | 0.019 | 1862 | 1780 |
| Q3 12,500 | First | 642.62 | 655.6 | 2.02 | 3.457 | 3.481 | 2141 | 2140 |
| Q3 12,500 | Second | 641.65 | 16.74 | -97.39 | 3.453 | 0.019 | 2229 | 2140 |
| α7 IV 100 | First | 351.76 | 360.4 | 2.46 | 1.838 | 1.866 | 1158 | 1158 |
| α7 IV 100 | Second | 351.44 | 15.1 | -95.7 | 1.844 | 0.018 | 1279 | 1158 |
| α7 IV 12,800 | First | 359.48 | 360.79 | 0.36 | 1.849 | 1.873 | 1357 | 1356 |
| α7 IV 12,800 | Second | 350.23 | 16.18 | -95.38 | 1.854 | 0.019 | 1477 | 1356 |

For each Q3 control we took the median of the p95 times from 60 updates per run, scheduled at up to 120 Hz after preparing the guides. CPU is per 60 updates. Peak includes preparation. Sharpening produced 60 sharp frames per run on both builds, timed through the offscreen draw. Exposure and Texture produced none on either build. Those timings end when Fit is ready to draw.

| ISO | Control | p95 before ms | p95 trial ms | Change % | CPU before s | CPU trial s | Peak before MB | Peak trial MB |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 100 | Exposure | 10.85 | 10.27 | -5.35 | 0.088 | 0.097 | 2154 | 2337 |
| 100 | Texture | 8.04 | 8.0 | -0.48 | 0.118 | 0.133 | 2154 | 2337 |
| 100 | Sharpening | 8.92 | 8.54 | -4.29 | 0.128 | 0.144 | 2154 | 2337 |
| 12,500 | Exposure | 10.55 | 9.33 | -11.53 | 0.087 | 0.093 | 2521 | 2702 |
| 12,500 | Texture | 7.96 | 7.9 | -0.74 | 0.119 | 0.124 | 2521 | 2702 |
| 12,500 | Sharpening | 8.25 | 9.24 | 11.99 | 0.129 | 0.131 | 2521 | 2702 |

At ISO 12,500 the Sharpening p95 ranges overlapped (5.70 to 9.03 ms before, 6.85 to 9.85 ms with the trial). The medians missed the limit in both orders. The timings do not establish a cause. The next useful test is to isolate that drag with the section already released, then compare actual presentation times with the same starting conditions.

### Pixel and state checks

For 33 public RAWs, the SHA-256 hashes of 132 native sections and the decoded 16-bit pixels of 33 TIFF exports matched the original build. The sections included adjoining centre patches and opposite corners. Edits included +5 EV, Shadows +100, a steep curve, grain, noise reduction and rotation. No colour tuning or new Lightroom comparison.

Coverage included Q3 60 MP, GR III up to ISO 51,200, α7 IV compressed 12/14-bit, lossless and uncompressed, EOS 5D Mark IV regular, Dual Pixel, mRAW and sRAW, EOS R6 Mark III RAW and C-RAW, converted Canon DNGs, ZR lossless FX/DX sizes and crops, and three iPhone 18 Pro rear cameras in lossless JPEG ProRAW. No ZR High Efficiency, iPhone JPEG XL or Bayer DNG comparison.

A separate 41-step check compared fresh and reused sections through edit changes, Heal, Grain, Glow, masks, virtual copies, Before and After, zoom and photo changes. It simulated memory warnings and 8 and 16 GiB limits. An offline check caught stale exposure at the second move when edit invalidation was disabled. These checks exercised the underlying calls. Physical 8 and 16 GiB Macs and live window interaction remain unchecked.

### A pan after editing

The second parallel copy experiment compared `5048f5a3` (the code from `c86e614d`) with `d2243dae` on the same M5 Pro. It used the viewport, edits, toolchain and offscreen timing above. One warm-up pair per file, then five alternating pairs, reversing the order between pairs. Each build started in a fresh process. Times and CPU seconds are medians. CPU sums all threads for that operation. Peak is the largest physical footprint in decimal MB from launch through that step.

The previous test released the stored section once, before Exposure. It did not refill it during Sharpening. In this run every slider starts with the original edits and a settled section. The first input invalidates the section. Unmapping waits until the next settled request or eviction. Sliders, brush strokes, gradients and crop gestures cannot request a new stored section while held. The last pass checks for cancellation before saving.

The first draw is at the centre. The second is 640 px to the right. **Immediate** goes back to the centre at the new Sharpening value without waiting for a settled section. **Settle** renders the changed Exposure at the current position. **After settle** then moves back to the centre. These isolate a move that supersedes refinement and one that can use it. They exclude any wait for cancelled work already in flight.

For sliders, each time is the median of the per-run p95. The full drag has 60 inputs scheduled at 120 Hz. The first 100 ms covers the first 12 scheduled inputs, so the nearest-rank p95 there is the slowest of 12. CPU is per 60 or 12 updates respectively. Sharpening, Clarity and luminance noise reduction include the offscreen draw. Texture and Exposure fall back to Fit and stop when it is ready to draw. Neither path measures window presentation.

We checked load before and after every process in exclusive slots. We replaced the last ISO 100 and Sony pairs together after load rose from 12.25 to 18.01 and the Q3 baseline first move took 1,156 ms. The Sony baseline still took 603 ms on the rerun, so we replaced that pair once more. On the Q3 at ISO 100, Texture p95 in the first 100 ms rose 1.13 ms in five pairs. We repeated that file with the order reversed and kept all ten valid pairs. The increase was 0.27 ms across the ten.

Both Q3 second moves beat the 90% reduction target. First moves took at most 2.66% longer against a 3% limit. The largest p95 increases were 0.82 ms over the full drag and 0.64 ms in its first 100 ms, inside the larger of 1 ms and 5%. The largest increase in peak footprint at any step was 182 MB, below 200 MB. No section is retained on 8 GiB.

We repeated the 33-file comparison above with the same exclusions. All 132 sections and 33 decoded TIFFs matched. All 41 state checks passed. The host suite groups related edits on a synthetic GR III to avoid rendering a 24 MP picture for every slider. Disabling edit invalidation made the first offline Exposure change fail. We did not measure Lightroom, a physical 8 GiB Mac or window presentation.

### Pan or refinement

| Photo and ISO | Step | Before ms | After ms | CPU before s | CPU after s | Peak before MB | Peak after MB | Pairs |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Q3 100 | First | 653.38 | 663.95 | 3.381 | 3.386 | 1774 | 1775 | 10 |
| Q3 100 | Second | 644.92 | 20.01 | 3.366 | 0.019 | 1862 | 1775 | 10 |
| Q3 100 | Immediate | 666.12 | 679.86 | 3.449 | 3.460 | 2337 | 2343 | 10 |
| Q3 100 | Settle | 652.78 | 643.66 | 3.454 | 3.419 | 2363 | 2368 | 10 |
| Q3 100 | After settle | 656.24 | 18.92 | 3.411 | 0.018 | 2363 | 2368 | 10 |
| Q3 12,500 | First | 661.76 | 679.39 | 3.507 | 3.540 | 2139 | 2127 | 5 |
| Q3 12,500 | Second | 676.40 | 17.76 | 3.501 | 0.018 | 2225 | 2127 | 5 |
| Q3 12,500 | Immediate | 685.12 | 698.88 | 3.564 | 3.619 | 2703 | 2709 | 5 |
| Q3 12,500 | Settle | 655.40 | 668.86 | 3.493 | 3.525 | 2727 | 2734 | 5 |
| Q3 12,500 | After settle | 666.42 | 17.74 | 3.500 | 0.018 | 2727 | 2734 | 5 |
| α7 IV 12,800 | First | 365.03 | 368.90 | 1.870 | 1.870 | 1355 | 1356 | 5 |
| α7 IV 12,800 | Second | 372.32 | 17.86 | 1.843 | 0.018 | 1475 | 1356 | 5 |
| α7 IV 12,800 | Immediate | 394.58 | 387.67 | 1.924 | 1.929 | 1891 | 1890 | 5 |
| α7 IV 12,800 | Settle | 368.20 | 353.32 | 1.858 | 1.862 | 1915 | 1915 | 5 |
| α7 IV 12,800 | After settle | 389.25 | 16.73 | 1.857 | 0.019 | 1915 | 1915 | 5 |

### Full drag

| Photo and ISO | Step | Before ms | After ms | CPU before s | CPU after s | Peak before MB | Peak after MB | Pairs |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Q3 100 | Sharpening | 7.89 | 7.71 | 0.078 | 0.075 | 2155 | 2337 | 10 |
| Q3 100 | Texture | 8.19 | 7.31 | 0.090 | 0.088 | 2345 | 2350 | 10 |
| Q3 100 | Clarity | 8.45 | 7.67 | 0.091 | 0.075 | 2345 | 2350 | 10 |
| Q3 100 | Luminance | 8.12 | 8.09 | 0.087 | 0.073 | 2363 | 2368 | 10 |
| Q3 100 | Exposure | 8.20 | 8.28 | 0.096 | 0.096 | 2363 | 2368 | 10 |
| Q3 12,500 | Sharpening | 7.85 | 7.11 | 0.075 | 0.068 | 2520 | 2701 | 5 |
| Q3 12,500 | Texture | 7.86 | 7.72 | 0.083 | 0.089 | 2708 | 2716 | 5 |
| Q3 12,500 | Clarity | 7.57 | 8.39 | 0.076 | 0.078 | 2708 | 2716 | 5 |
| Q3 12,500 | Luminance | 7.82 | 8.13 | 0.074 | 0.076 | 2727 | 2734 | 5 |
| Q3 12,500 | Exposure | 8.76 | 8.71 | 0.106 | 0.108 | 2727 | 2734 | 5 |
| α7 IV 12,800 | Sharpening | 7.84 | 7.91 | 0.075 | 0.071 | 1709 | 1842 | 5 |
| α7 IV 12,800 | Texture | 7.51 | 7.28 | 0.081 | 0.081 | 1897 | 1896 | 5 |
| α7 IV 12,800 | Clarity | 8.04 | 8.14 | 0.069 | 0.070 | 1897 | 1896 | 5 |
| α7 IV 12,800 | Luminance | 8.21 | 7.94 | 0.084 | 0.067 | 1914 | 1915 | 5 |
| α7 IV 12,800 | Exposure | 8.61 | 8.45 | 0.105 | 0.102 | 1915 | 1915 | 5 |

### First 100 ms

| Photo and ISO | Step | Before ms | After ms | CPU before s | CPU after s | Peak before MB | Peak after MB | Pairs |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Q3 100 | Sharpening | 15.82 | 16.04 | 0.019 | 0.020 | 2155 | 2337 | 10 |
| Q3 100 | Texture | 12.78 | 13.05 | 0.019 | 0.020 | 2345 | 2350 | 10 |
| Q3 100 | Clarity | 13.73 | 13.40 | 0.018 | 0.018 | 2345 | 2350 | 10 |
| Q3 100 | Luminance | 9.81 | 10.33 | 0.014 | 0.014 | 2363 | 2368 | 10 |
| Q3 100 | Exposure | 17.73 | 16.41 | 0.022 | 0.022 | 2363 | 2368 | 10 |
| Q3 12,500 | Sharpening | 14.89 | 14.68 | 0.018 | 0.018 | 2520 | 2701 | 5 |
| Q3 12,500 | Texture | 12.79 | 12.81 | 0.020 | 0.019 | 2708 | 2716 | 5 |
| Q3 12,500 | Clarity | 12.28 | 12.23 | 0.017 | 0.019 | 2708 | 2716 | 5 |
| Q3 12,500 | Luminance | 10.61 | 9.72 | 0.016 | 0.016 | 2727 | 2734 | 5 |
| Q3 12,500 | Exposure | 18.83 | 18.57 | 0.024 | 0.024 | 2727 | 2734 | 5 |
| α7 IV 12,800 | Sharpening | 14.58 | 14.97 | 0.019 | 0.019 | 1709 | 1842 | 5 |
| α7 IV 12,800 | Texture | 12.66 | 13.06 | 0.017 | 0.020 | 1897 | 1896 | 5 |
| α7 IV 12,800 | Clarity | 11.39 | 12.03 | 0.016 | 0.017 | 1897 | 1896 | 5 |
| α7 IV 12,800 | Luminance | 9.77 | 9.28 | 0.015 | 0.014 | 1914 | 1915 | 5 |
| α7 IV 12,800 | Exposure | 17.74 | 17.93 | 0.023 | 0.022 | 1915 | 1915 | 5 |

### First move immediately after an edit

**Stage reuse alone cannot reach 250 ms after Exposure or the measured preset.** At Q3 ISO 100 the first move took 632.2 ms after Exposure. Two passes that have to change took 372.9 ms together, already above both 250 ms and the 252.9 ms needed for a 60% reduction. The same two passes took 369.8 ms after the preset. We stopped at the trace and kept the existing behaviour.

Exposure changes the gain in `raw_develop.profileJob`. That changes the light entering the Highlights and Shadows pyramid and the RGB entering Texture. Clarity measures its surround across the photo **after** Texture, so even a small move needs the new field. Reusing the old one or measuring only the visible area would change the result. The live drag guides also reject a change in RAW settings in `Native.matches`.

We added timers to a disposable build of `c970858c`. Same Mac and offscreen draw as above, from the request for a 640 px move back to the centre until Metal finished. One warm-up and five fresh processes per photo in quiet slots. Each process first decoded the original and saved a nearby quarter. Before each edit we restored the same settings and position. We excluded one disturbed Sony run and repeated it in full. Its Exposure took 534 ms as the one-minute load average rose from 9.12 to 10.47.

The 1,920 × 1,280 view had 160 px padding. Starting edits were +0.3 EV, Contrast +16, Highlights −30, Shadows +24, Whites +12, Blacks −10, Texture +15, Clarity +12, Vibrance +15 and Saturation +8, with RAW colour noise reduction at 25. We scheduled 60 updates per slider at 120 Hz, ending at Sharpening 55 or +0.9 EV. The synthetic XMP preset set +0.7 EV, Contrast +20, Saturation −25, Clarity +10 and Vibrance +35. The move started immediately, before any settled render of the new edit. This excludes UI events, preset parsing, cancelled work in flight and screen refresh.

Medians are independent. CPU sums all threads per move. Peak is the largest physical footprint from process start through the draw in decimal MB. Whole photo includes the RAW profile and Develop through Dehaze. The smaller subtotal measures just the combined Highlights and Shadows pass plus Texture.

| Photo and ISO | Edit | Whole photo ms | Highlights, Shadows and Texture ms | Total ms | CPU s | Peak MB |
|---|---|---:|---:|---:|---:|---:|
| Q3 100 | Sharpening | 535.1 | 367.7 | 672.3 | 3.424 | 2343 |
| Q3 100 | Exposure | 531.3 | 372.9 | 632.2 | 3.384 | 2350 |
| Q3 100 | Preset | 545.4 | 369.8 | 651.6 | 3.383 | 2350 |
| Q3 12,500 | Sharpening | 551.2 | 368.0 | 692.5 | 3.524 | 2711 |
| Q3 12,500 | Exposure | 540.6 | 367.5 | 641.7 | 3.423 | 2717 |
| Q3 12,500 | Preset | 552.2 | 373.3 | 652.0 | 3.427 | 2717 |
| α7 IV 12,800 | Sharpening | 301.0 | 189.6 | 387.0 | 1.908 | 1892 |
| α7 IV 12,800 | Exposure | 280.9 | 192.2 | 351.0 | 1.819 | 1898 |
| α7 IV 12,800 | Preset | 302.7 | 197.5 | 368.9 | 1.826 | 1898 |

| Stage, ms | Q3 100 Sharpening | Q3 100 Exposure | Q3 100 Preset | Q3 12,500 Sharpening | Q3 12,500 Exposure | Q3 12,500 Preset | α7 IV 12,800 Sharpening | α7 IV 12,800 Exposure | α7 IV 12,800 Preset |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| RAW profile | 48.3 | 38.0 | 55.2 | 60.0 | 43.2 | 53.0 | 42.0 | 25.4 | 38.4 |
| Tone | 29.5 | 31.2 | 28.3 | 29.8 | 29.8 | 29.4 | 17.2 | 16.3 | 15.8 |
| Highlights and Shadows | 125.1 | 128.6 | 127.2 | 126.4 | 125.9 | 126.1 | 65.2 | 65.5 | 68.7 |
| Vibrance | 36.7 | 37.2 | 38.0 | 37.9 | 37.8 | 38.4 | 19.9 | 19.7 | 19.7 |
| Saturation | 7.7 | 8.2 | 7.8 | 7.8 | 7.6 | 7.9 | 3.9 | 4.0 | 4.6 |
| Texture | 242.6 | 245.2 | 242.9 | 241.6 | 241.6 | 244.5 | 125.7 | 125.6 | 128.8 |
| Clarity | 46.5 | 45.5 | 45.8 | 51.4 | 51.2 | 50.9 | 26.2 | 26.1 | 25.9 |
| Extract | 0.7 | 0.6 | 0.7 | 0.6 | 0.7 | 0.7 | 1.1 | 0.7 | 1.0 |
| Save quarter | 13.7 | 13.7 | 13.9 | 13.8 | 14.6 | 13.7 | 7.8 | 7.5 | 7.5 |
| Sharpening | 9.1 | 0.0 | 0.0 | 8.8 | 0.0 | 0.0 | 9.4 | 0.0 | 0.0 |
| Encode | 9.9 | 9.4 | 10.3 | 7.2 | 9.2 | 8.6 | 7.2 | 7.6 | 8.6 |
| Draw | 0.9 | 0.9 | 0.5 | 1.0 | 1.4 | 0.5 | 0.8 | 0.8 | 0.9 |
| Other | 86.4 | 76.4 | 79.2 | 94.9 | 77.9 | 85.0 | 69.4 | 52.6 | 52.4 |

Tone includes Contrast, Whites and Blacks. Calibration, Glow, Mixer, curves, B&W Mix, Colour Grading, Dehaze, section noise reduction, lens vignette, post-crop vignette and Grain were inactive, each below 0.02 ms. Geometry was unchanged. Other includes allocations, releasing the previous quarter and temporary buffers, queueing, conversion for display and timer overhead. The profile timer begins after allocating the whole picture.

#### Which work survives a move?

`PhotoSurface.request` invalidates the saved section on hold. A direct edit such as a preset also misses because `EngineQueue.region` compares all edits. For these unmasked RAWs, `Original.develop` in `Zig/region.zig` calls `Original.read`, then `develop.applyRange` on the whole photo, saves the nearby quarter through Dehaze and finishes the new section. All three edits keep the decoded original.

Each row gives the first output that can change. Recalculate that stage and the active stages below it in processing order. A new viewport always needs its own detail, projection if enabled, finishing and delivery. Earlier valid results are only useful if stored at the right resolution and coverage.

| Edit | First affected work | Can the saved quarter supply the new section? |
|---|---|---|
| RAW Colour noise reduction or Heal | Filter or repair the source before profiling | No |
| Exposure, Temp, Tint, measured preset | RAW profile, including gain and white balance | No |
| Calibration | Primaries and shadow tint | No |
| Contrast, Whites, Blacks | Tone transfer | No |
| Highlights, Shadows | Local adjustment. The input pyramid stays valid but the adjusted RGB changes | No |
| Glow | Light spread | No |
| Vibrance, Mixer, curves, B&W Mix, Saturation, Colour Grading | Respective colour pass. Monochrome can also disable Vibrance and the Mixer | No |
| Texture | Fine detail, then any Clarity and Dehaze maps | No |
| Clarity | Surround adjustment, then any Dehaze map | No |
| Dehaze | Atmospheric adjustment | No |
| Luminance noise reduction | Noise filter | Only with the whole-photo noise estimate. Today a save with noise off omits it |
| Sharpening, lens vignette, crop, geometry, post-crop vignette, Grain | Respective section pass | Yes, if the expanded source rectangle fits |
| Mask | Earliest local control, possibly Exposure during profiling | No. Active masks process the whole photo through lens correction. Brush masks use the full export and crop it |
| Other preset | Earliest effective change | Only for changes after Dehaze, subject to the same limits |

Only **1 of 15** actions could directly reuse the quarter across edits. Sharpening Amount qualifies. All 11 Basic tone and presence sliders, both white balance sliders and the tested preset change the saved pixels. Ten Basic sliders leave the RAW profile valid, but the saved quarter is already past their edits. Actual usage shares are unknown.

#### What could still help?

* For Sharpening, keep the quarter and rerun detail. Use the existing stage order in `Zig/develop_cache.zig` to compare effective edits, retaining the source, RAW settings, mask and coverage checks. At ISO 100 that would skip 535.1 ms of measured whole-photo passes and the 13.7 ms save. This is a potential saving, untested across edits.
* Starting refinement on release has no head start on an immediate move. At ISO 100, even with perfect overlap, the measured whole-photo work after Exposure would need over 281 ms of advance work to fit inside 250 ms. A completed move cost 3.384 CPU seconds. Discarding speculative renders would waste CPU and GPU work. Battery energy was not measured.
* For all three edits, first investigate faster sums in `Zig/neighbourhood.zig` and `Zig/local_tone_pyramid.zig` while preserving their order. Faster code could still produce identical pixels. This trace only rules out meeting both targets by retaining valid stages.

### Inside Highlights, Shadows and Texture

On `827cffe5` the largest opportunity was idle cores. In a quiet sample of the Q3 Exposure move above (9,520 × 6,336), Texture used about four cores and the middle of the pyramid just one. The final tone pass used 12.6. Process CPU seconds divided by elapsed seconds gives the average including dispatch and waits.

| Work | Wall ms | CPU s | Read MB | Written MB | SIMD instructions / FP instructions |
|---|---:|---:|---:|---:|---:|
| First reduction | 7.0 | 0.052 | 724 | 60 | 4/28 |
| Remaining reductions | 9.5 | 0.009 | 322 | 20 | 0/25 |
| Expansion through half size | 42.3 | 0.042 | 724 | 80 | 0/26 |
| Final expansion and tone | 52.0 | 0.656 | 2654 | 724 | 16/136 |
| Texture horizontal sums | 68.3 | 0.275 | 1449 | 1448 | 59/67 |
| Vertical sums and Texture adjustment | 136.2 | 0.538 | 4080 | 724 | 55/80 |

Read and write estimates count logical image and guide taps in decimal MB, including repeated samples and the 42 starting rows per vertical strip. They exclude local accumulators, padding and cache effects. These are not DRAM counters. Timers bracket each pass including its joins. The 330.2 ms total also includes scene sampling, allocation and release.

In the Zig 0.17.1 safe Apple M1 object, we counted static floating arithmetic and conversions with vector destinations using `llvm-objdump`, including the shared parent calculation in both expansions. Texture widens six components into three pairs of doubles, then narrows the means. Much of the SIMD here is across channels within a pixel. The final pass calls log2 before its pixel loop, once per worker with a meter. No exponential in these loops.

1. Distribute Texture first. Each of 12 bands launches 48 strips twice but only four strips run the vertical sums. Split independent columns, preserving the first row of each sum.
2. Reduce and expand independent pyramid rows in parallel, joining between levels.
3. Only then consider changing the pixel loops. Changing accumulation order or precision risks different output.

#### Changes and controls

We kept the three changes below, in order. For each step we timed the two stages together on the same synthetic 9,520 × 6,336 image of RGB floats. The meter, Highlights −30, Shadows +24 and Texture +15 were fixed. One warm-up, then the median of three quiet runs. These checks isolate Develop from the decoder, Metal and the window.

| Change | Before ms | After ms |
|---|---:|---:|
| Distribute each band over all workers, splitting vertical sums by column | 311.7 | 202.5 |
| Distribute the remaining pyramid levels by row | 202.5 | 157.8 |
| Apply Highlights and Shadows to four pixels at once | 158.1 | 131.8 |

The final version checks whether a mask affects the pixel before using its result, including the last one to three pixels of a row. A fresh comparison took 329.3 ms before and 134.1 ms after. The hash of the floats stayed identical at every step. Moving just the gain out of the loop, using 48 bands instead of 12, and inlining the parent calculation each saved under 5% overall and came back out. The four-pixel operation uses the strength already computed for validation and still scales each mask sample individually.

We also tested packing the six horizontal values into 24 bytes instead of a 32-byte vector slot. Over two opposite run orders with 12 measured passes per build, 128.8 ms fell to 124.0 ms. We left it out at 3.7%.

The two directions of the rolling window still meet at a barrier. We divide only the rows newly entering each band, and divide a vertical strip into independent ranges of columns. Every double sum starts on its original row and visits the same samples in the same order. The pyramid also joins between levels, never within a level. Cancellation stays on the caller and is checked at every level in both directions. No change to buffer sizes, precision or the order of the edits.

To separate scheduling from computation we timed the dispatch calls and all their callbacks in a second synthetic run. The overhead column sums the time from submission to the first callback and from the last callback to return. It does not count workers waiting for other workers. Concurrency is summed callback duration divided by dispatch duration, using the medians after warm-up. Serial levels have no dispatch. Horizontal and vertical overhead together stayed below 1 ms. The gain came from keeping workers busy.

| Part | Calls before | Calls after | Overhead before ms | Overhead after ms | Concurrency before | Concurrency after |
|---|---:|---:|---:|---:|---:|---:|
| First reduction | 1 | 1 | 0.05 | 0.04 | 12.6 | 11.0 |
| Remaining reductions | 0 | 4 | 0 | 0.07 | 1 | 7.7 |
| Expansion | 0 | 5 | 0 | 0.08 | 1 | 13.0 |
| Final tone | 1 | 1 | 0.04 | 0.02 | 12.9 | 13.0 |
| Texture horizontal | 12 | 12 | 0.36 | 0.35 | 3.9 | 11.8 |
| Texture vertical | 12 | 12 | 0.38 | 0.33 | 4.0 | 12.7 |

The new object still has 59/67 and 55/80 vector instructions in the two Texture workers. In `Tone.adjust`, all 60 floating arithmetic instructions attributed to the tone adjustment from weighting to output now use vector destinations. Sample gathering, mask evaluation and parent lookup still include scalar work.

#### RAW comparison

Apple M5 Pro, macOS 27.3.1, Zig 0.17.1 safe, Swift 6.4.4 release. Compared `827cffe5` with `f25d589a`. We used separate processes in quiet slots, the same 640 px move at 100% and the same +0.3 to +0.9 EV edit described above. The two views were already drawn and guides prepared. We measured through offscreen Metal completion before a settled render could run. Five pairs per camera alternating the order, then five in the opposite order to check small changes in other stages and memory. All samples included. Q3 ISO 100 and α7 IV ISO 12,800. The medians of sums can differ from sums of medians.

**Both speed targets passed. The strict limits on other stages and peak memory did not.** Highlights, Shadows and Texture together ran 2.31× faster on the Q3 and 2.21× faster on the Sony. The whole first move sped up by 1.51× and 1.45× respectively. The largest increases in unmodified stages were Clarity on the Q3 (+1.89 ms) and the Sony RAW profile (+1.24 ms). Clarity rose 3.9% on each camera. These are observed differences. The comparison cannot attribute them to a particular cause. No Clarity or profile code changed.

| Median ms | Q3 before | Q3 after | α7 IV before | α7 IV after |
|---|---:|---:|---:|---:|
| RAW profile | 38.64 | 38.31 | 23.10 | 24.34 |
| Tone | 32.80 | 32.69 | 17.26 | 17.32 |
| Highlights and Shadows | 135.76 | 53.28 | 67.95 | 29.02 |
| Vibrance | 39.88 | 39.61 | 21.12 | 21.53 |
| Saturation | 8.78 | 8.85 | 4.66 | 4.70 |
| Texture | 263.25 | 120.71 | 135.08 | 63.21 |
| Clarity | 48.86 | 50.75 | 27.56 | 28.64 |
| Extract | 0.65 | 0.64 | 0.62 | 0.62 |
| Save quarter | 14.33 | 14.39 | 7.56 | 7.85 |
| Encode | 9.27 | 8.71 | 6.41 | 6.58 |
| Other including draw | 78.05 | 77.48 | 45.83 | 46.09 |
| Highlights, Shadows and Texture | 399.60 | 173.16 | 203.43 | 91.99 |
| First move | 672.07 | 446.47 | 364.34 | 250.65 |

| Q3 pass | Before ms | After ms | Before CPU s | After CPU s |
|---|---:|---:|---:|---:|
| First reduction | 8.35 | 8.11 | 0.053 | 0.053 |
| Remaining reductions | 11.77 | 3.04 | 0.012 | 0.014 |
| Expansion | 53.56 | 5.44 | 0.053 | 0.059 |
| Final tone | 57.78 | 34.07 | 0.702 | 0.412 |
| Texture across | 85.18 | 30.94 | 0.340 | 0.355 |
| Texture down and adjust | 161.66 | 74.20 | 0.642 | 0.884 |

CPU time for the combined passes fell from 1.826 to 1.798 seconds on the Q3 and from 0.953 to 0.946 on the Sony. For the full move it fell from 3.533 to 3.499 seconds on the Q3 and rose from 1.868 to 1.880 on the Sony. Texture used more CPU even as it finished sooner. The two changes to the pyramid saved enough CPU to offset that increase within the combined passes.

The table gives the maximum physical footprint in decimal MB from process start, including the viewer and Metal allocations. On the Q3, the largest 100% drag peak was already present at the end of Sharpening, the first slider. The peak resident set across those runs was 2,128 MB on both builds.

| Peak MB | Q3 before | Q3 after | α7 IV before | α7 IV after |
|---|---:|---:|---:|---:|
| Immediate move | 2335.02 | 2336.15 | 1842.10 | 1843.81 |
| Fit sliders | 1045.22 | 1044.99 | 980.94 | 980.86 |
| 100% sliders | 2342.00 | 2370.16 | 1890.91 | 1891.01 |

#### Slider latency

Median per-run p95 in ms, 60 updates scheduled at 120 Hz through completion of a 1,920 × 1,280 offscreen draw. We did three alternating pairs per camera and zoom. For Sony at 100%, Exposure rose by 1.12 ms in those three. We added three pairs in the opposite order and retained all six. At 100%, Sharpening, Clarity and Luminance used native detail for every frame. Highlights, Shadows, Texture and Exposure used the moving Fit preview for every frame on both builds. All 28 comparisons passed the larger of 5% or 1 ms. The biggest increase was 0.78 ms for Sony Exposure at 100%. This excludes window presentation.

| Fit ms | Q3 before | Q3 after | α7 IV before | α7 IV after |
|---|---:|---:|---:|---:|
| Sharpening | 7.99 | 7.69 | 7.13 | 7.46 |
| Highlights | 8.64 | 8.85 | 9.45 | 8.72 |
| Shadows | 7.59 | 8.28 | 8.13 | 7.77 |
| Texture | 8.51 | 8.66 | 8.86 | 7.60 |
| Clarity | 7.99 | 8.33 | 8.97 | 7.77 |
| Luminance | 8.04 | 8.28 | 8.86 | 9.22 |
| Exposure | 8.88 | 8.72 | 8.43 | 8.37 |

| 100% ms | Q3 before | Q3 after | α7 IV before | α7 IV after |
|---|---:|---:|---:|---:|
| Sharpening | 7.75 | 8.13 | 8.17 | 8.11 |
| Highlights | 8.34 | 8.43 | 7.94 | 8.00 |
| Shadows | 8.04 | 8.18 | 8.03 | 7.96 |
| Texture | 8.01 | 8.15 | 7.90 | 7.44 |
| Clarity | 8.69 | 8.44 | 8.42 | 8.36 |
| Luminance | 8.39 | 8.57 | 8.25 | 7.99 |
| Exposure | 9.42 | 9.89 | 9.72 | 10.50 |

#### Export and pixels

Ten distinct Q3 RAWs at ISO 100 to 12,500, identical starting edits including +0.3 EV. We timed one full two-worker `Imaging.export` batch per build from submission through delivery of ten full-size ProPhoto RGB 16-bit TIFFs. Both wrote ten files with no failures or skips. We also ran the same ten frames separately with `writeComparisonTIFF` in sRGB, alternating the build order for consecutive photos. The separate timings sum ten exports. Both exclude ingestion. Peak is the largest physical footprint from process launch in each workload.

| Work | Before s | After s | Before CPU s | After CPU s | Before peak MB | After peak MB |
|---|---:|---:|---:|---:|---:|---:|
| Ten-photo batch | 12.44 | 10.91 | 94.25 | 92.51 | 9062 | 8963 |
| Ten individual exports | 15.75 | 13.52 | 93.05 | 92.92 | 2279 | 2302 |

The batch was 1.14× faster and its peak fell 1.1%. Individual exports took less time on every frame but the maximum footprint rose 1.0%. Their maximum resident set was 2,311 MB on both builds. On a separate ISO 100 trace, peak footprint through Texture was 1,573 MB in both builds. By the end of TIFF output it reached 1,889 and 1,912 MB respectively. The trace localises the difference to work after Develop, without establishing its cause.

On one RAW from each required camera, SHA-256 matched on all 28 native sections and seven full decoded 16-bit TIFFs. We used +5 EV, Highlights −90, Shadows +100, Texture +95, Clarity +34, Dehaze +14, a curve, noise reduction, sharpening, grain, distortion, a 2° rotation and a quarter turn. Sections included adjacent 193 × 191 centre tiles and opposite corners. Thirteen more synthetic RGB float comparisons included one to seven columns, odd portrait and landscape dimensions over eight megapixels and fractional preview radii. The new Zig test compares a 2,897 px square across both band and column boundaries with the interior of a smaller window. No tuning or Lightroom timing.

## Bayer reconstruction on RAW open

For [#140, lead 19](https://github.com/paulbalaji/flowstate/issues/140), measure from sample validation through the last RGB16 write. Include both ZR interpolations and measured-site restoration where used. The table gives median shares of stage wall time across three warm runs per input in a quiet slot, on the same Mac and compiler as the lens test. Timers surround whole passes including worker joins. The two colour passes write alternate rows, red first. Shares are independent medians.

| Input | Stage ms | Check % | Green % | Red rows % | Blue rows % | Restore % |
|---|---:|---:|---:|---:|---:|---:|
| Q3 | 167.99 | 8.6 | 48.4 | 21.3 | 21.8 | 0 |
| ZR | 101.54 | 11.5 | 39.0 | 22.7 | 22.9 | 3.5 |
| R6 Mark III | 84.94 | 9.5 | 42.5 | 22.8 | 22.3 | 3.0 |
| α7 IV | 38.18 | 20.5 | 31.8 | 20.4 | 20.4 | 6.9 |
| 5D Mark IV | 59.33 | 12.1 | 28.1 | 28.2 | 27.7 | 3.7 |
| GR III | 56.13 | 10.0 | 60.8 | 13.0 | 12.8 | 3.8 |
| Synthetic 16-bit | 17.04 | 16.7 | 35.9 | 23.8 | 23.4 | 0 |

The four lens inputs above plus dkamera 5D IV 06 and c't GR III ISO 100 used the built-in profile. For the iPhone 18 Pro mosaic path, only a synthetic 4,032 × 3,024 array through the same full-range RGGB call was available. It tests interpolation alone. No personal files, Lightroom comparison or tuning.

Likely limits from the M1-targeted instructions, without hardware counters:

- Green rows spend arithmetic on two directional estimates per unclipped interior colour site in relative mode. Each axis has two square roots and several divisions. Additive mode uses a noise threshold and branches on the edge strength.
- Red and blue rows both load neighbouring RGB triplets, branch on edge and clipping tests and divide for supported colour ratios. Keep the phase barrier to protect those reads. The timings do not isolate waiting.
- Sample validation competes with either colour pass on the Sony. The serial loop loads a single 16-bit code and branches on its range. It can check several codes together without writing any pixels.

### Two changes to the shared stage

Pair the two horizontal estimates and the two vertical estimates for neighbouring sites of the same colour. Each site keeps its own direction and noise decisions. A final unpaired site repeats in both lanes. The diffused path still includes clipped sites in the vote. Keep [Zig's strict arithmetic](https://ziglang.org/documentation/0.17.1/#setFloatMode) and [nearest rounding with ties away from zero](https://ziglang.org/documentation/0.17.1/#round). The M1 build used paired multiplies and divisions with separate additions, then FRINTA. A [fused multiply-add](https://ziglang.org/documentation/0.17.1/#mulAdd) would round only once. See the [Arm instruction mappings](https://arm-software.github.io/acle/neon_intrinsics/advsimd.html).

Check the sample range before writing RGB. The compiler left a scalar minimum and maximum loop, which made validation slower. Explicit 32-code blocks produced four UMIN and UMAX pairs per block. The last partial block retains the scalar check. Skip validation of code values only when every u16 is legal.

Seven warm runs per build after one warm-up, alternating original, paired green and both changes in one quiet slot. The last two columns give maximum process RSS in decimal MB. Preparation includes reconstruction and lens correction where applicable. Display, file reads and export encoding are outside the timers.

| Input | Bayer before ms | Bayer after ms | Speedup | Prepare before ms | Prepare after ms | Peak before MB | Peak after MB |
|---|---:|---:|---:|---:|---:|---:|---:|
| Q3 | 171.27 | 126.72 | 1.35× | 464.29 | 421.11 | 819.31 | 819.33 |
| ZR | 102.02 | 81.15 | 1.26× | 217.04 | 194.92 | 380.45 | 380.44 |
| R6 Mark III | 83.27 | 64.04 | 1.30× | 289.05 | 266.47 | 502.50 | 502.51 |
| α7 IV | 38.04 | 29.83 | 1.28× | 170.53 | 161.04 | 439.86 | 439.91 |
| 5D Mark IV | 60.76 | 52.79 | 1.15× | 176.29 | 167.38 | 413.56 | 413.56 |
| GR III | 55.94 | 39.77 | 1.41× | 121.92 | 104.12 | 232.65 | 232.65 |
| Synthetic 16-bit | 17.42 | 14.41 | 1.21× | n/a | n/a | 102.73 | 102.74 |

Across one of each real input, the sum of median reconstruction times fell from 511.29 to 446.15 ms with paired green, then to 394.29 ms with the vector check, a combined 1.30× speedup. The 5D IV missed 1.20×. Its additive green bypasses the paired calculation and both colour phases together still take about 63% of reconstruction. A GPU trial would need to preserve those phase dependencies and match the directional estimates.

All 13 full-frame RGB16 Wyhash values matched after each change, including intermediate ZR outputs and restored sites. The synthetic regression covers all four scene offsets on the normalised RGGB grid, mirrored edges, clipped and black samples, two odd heights, a partial direction strip and one, three and five jobs.

## Mixed RAW export admission (#140)

Keep the two-worker limit. An experiment admitted up to three adjacent jobs using 64 bytes per original pixel and a combined budget equal to the two largest originals. A simulation of 100 photos shuffled with seed 140 predicted 11.9% less time. It weighted work by pixel count and used measured two-, three- and four-worker throughput on 24 MP GR III exports. Four workers improved the prediction by only 0.5 percentage points.

On the 48 GiB M5 Pro, the three-worker prototype missed the peak memory requirement in all five alternating pairs after warm-up. Reusing spare workers and limiting the sum of original sizes did not keep the physical footprint flat. These are medians for seven full-size JPEGs at quality 0.92 with common tone, colour, Texture and Clarity edits, in order from R6 Mark III, 5D Mark IV, α7 IV, ZR, GR III, Q3 and iPhone 18 Pro. Each run used a fresh process, the same job queue and delivery calls, without the dialogue or catalogue journal. Peak includes ingest. All seven JPEGs matched byte for byte.

| Per batch | Two workers | Up to three |
|---|---:|---:|
| Wall time (s) | 3.542 | 3.143 |
| CPU time (s) | 30.41 | 30.82 |
| Median peak (MB) | 3,961 | 4,112 |
| Highest peak (MB) | 3,995 | 4,124 |

Stop here. Slider latency during export, thermal throttling and a full shoot were not measured.

## Showing high ISO Fit before refinement (#75)

Reveal the first rendered Fit on presentation, then use the existing detail fade. Keep the opening cover for crops, which can change dimensions, and when clipping marks or Reduce Motion prevent a smooth blend.

On the Sony α7 IV ISO 12800 sample, first draw finished 212 ms sooner. The last frame arrived 129 ms later because the fade now runs. Five alternating pairs after warm-up on M5 Pro, medians. This offscreen measurement runs the canvas with a 960 × 640 shared texture in place of a drawable. It includes the delay before refinement and excludes the display compositor. The probe retained every rendered texture for comparison, so its peak is not the app's memory cost.

| Per open | Hold cover | Reveal Fit |
|---|---:|---:|
| First draw (ms) | 566 | 354 |
| Last draw (ms) | 566 | 695 |
| CPU time (s) | 2.760 | 2.764 |
| Peak with captures (MB) | 1,060 | 1,153 |
| Frames retained | 1 | 15 |

The Sony and a 5D Mark IV at ISO 6400 showed no channel reversals during refinement. Every intermediate channel stayed within one 8-bit code of the linear blend of the two endpoints. The final frames matched across 17 inputs from seven cameras.

## Reusing colour at 100% (#75, #140)

Keep the existing colour buffer for a local RAW drag. In an isolated pass test, omitting unchanged colour saved 26–27% of GPU time on Texture and 43–45% on sharpening. Both cleared the 20% threshold. A section now uses the same edit comparison as Fit. Loading a different sensor area, including a larger margin, forces fresh colour. So do changes to colour, a fused pass without an intermediate, a failed render and Glow, which borrows light from the whole photo. No new image buffer is needed.

M5 Pro, 1,920 × 1,280 centre section, +0.3 EV and contrast, five alternating pairs after warm-up. Each run moved one slider through 60 positions. Wall and GPU times are medians of updates 2–60 using the preview buffer API, excluding presentation. CPU includes all 60 and hashing the last output. Peak process footprint including preparation was 824 MB for both builds.

| Camera and slider | Wall before (ms) | Wall after (ms) | GPU before (ms) | GPU after (ms) | CPU before (s/drag) | CPU after (s/drag) |
|---|---:|---:|---:|---:|---:|---:|
| Q3 ISO 100 Texture | 3.96 | 2.82 | 3.60 | 2.61 | 0.0217 | 0.0115 |
| Q3 ISO 100 sharpening | 2.67 | 1.53 | 2.30 | 1.33 | 0.0209 | 0.0112 |
| α7 IV ISO 12800 Texture | 3.65 | 2.63 | 3.27 | 2.42 | 0.0215 | 0.0113 |
| α7 IV ISO 12800 sharpening | 2.31 | 1.28 | 1.95 | 1.08 | 0.0211 | 0.0109 |

All 34 comparisons matched byte for byte, hashing eight slider positions twice per control on a 513 × 327 section of each of 17 RAW inputs from the seven cameras. The set included Canon C-RAW, Dual Pixel and converted DNGs, Sony uncompressed, lossless and both compressed depths, and the two high ISO samples above and in the Fit check. No claim about every supported camera mode or the input-to-display target.

## A shoot on 0.6.0 and the combined speed changes

**Moving to nearby detail on an edited Q3 took 16 ms, down from 583 ms. Getting to 100% in the first place still took 410 ms.** The longest wait was for all 50 Grid pictures to reflect a preset. Applying the edit itself took 3 ms.

For [#140](https://github.com/paulbalaji/flowstate/issues/140) we compared v0.6.0 (`d58fcaa7`) with `344ec194` on a 48 GiB M5 Pro, macOS 27.3.1, Zig 0.17.1 safe and Swift 6.4.4 release. The combined build includes faster lens corrections, Try row scheduling, Bayer reconstruction, local tone and Texture, nearby detail reuse and the earlier Fit reveal. These figures compare whole builds.

**All timings are offscreen.** Five pairs in exclusive slots, alternating order, with separate processes, disposable projects and warm storage. The same probe used the timing build of each host. We checked input digests, dimensions and starting edits. The nearest-rank p95 of five is the sample maximum, a rough guide to the tail. We excluded the setup pilot and kept every measured run.

### What the clock covered

* **Start** runs from project open through the first Library index. Each project had 50 originals and 4,950 virtual copies. Excludes process launch, the project chooser, layout, audit and thumbnail fill.
* **First and next Fit** use `Imaging.canvas` with default edits through Metal draw completion at 1,920 × 1,280. Both Q3s and both 33 MP Sony JPEGs were ISO 100. The Sony RAWs were ISO 12,800 then 100. Fine detail includes the 120 ms delay and a second draw via `settledCanvas`, excluding blending. **Loupe** reads the next saved 2,048 px Fit separately via `prepareLoupe`, without read-ahead or the subsequent full render.
* **Drag** starts with the first Exposure change on the second Fit. We scheduled 60 changes from +0.01 to +0.60 EV at 120 Hz, waiting for each draw to complete. **100%** starts on a prepared Fit with +0.3 EV, Contrast, Highlights −30, Shadows +24, Whites +12, Blacks −10, Texture +15, Clarity +12, Vibrance and Saturation. We timed the centre and a 640 px move right through native draw with 160 px of margin. No mask.
* **Grid** applies +1 EV through `Library.apply` to 15 Q3 and 20 Sony RAWs and 15 JPEGs (five Q3 and ten Sony). All 50 thumbnails were requested together through the last refinement, including its 600 ms delay. A normal viewport may show far fewer tiles. **Try** uses `PresetTrial` with the same preset on twelve distinct photos per set, from an empty preview folder through the last render. The JPEG set had ten Sony and two Leica files.
* **Export** includes batch preparation, two workers, the catalogue journal and completion via `Library.export`. Twenty full-size sRGB JPEGs at quality 0.92 with the 100% edits, from seven Q3 RAWs, seven Sony RAWs and six Sony JPEGs. **Add** runs `Library.ingest` in place on 100 distinct RAWs (4.90 GB) after selection through catalogue publication and reference verification. Neither includes a dialogue.

### While waiting

These paths follow `FrameView.swift`, `PhotoCanvas.swift` and `Library.swift`. We did not observe the display or measure dropped or stale presentations.

* The project opens before all thumbnails are ready. Add lists files first, then replaces provisional records with verified photos and camera thumbnails. Later large previews and card copying are outside the measurement.
* Loupe can show an in-memory Fit, thumbnail or camera preview while waiting. Develop can show a saved picture or thumbnail, otherwise the photo area may be empty. On the high ISO Sony, the old opening cover could stay until refinement. The new version can reveal Fit first and blend in detail, except for crops, clipping warnings or Reduce Motion.
* During a zoom or move, enlarged Fit and any overlapping native tile stay available. Try can dim the previous edit. Grid can keep earlier pictures until replacements arrive. Export reports progress while writing.

### Pixel control

One RAW per required camera, no tuning. All 99 SHA-256 comparisons matched v0.6.0. Seven Fits, one high ISO refinement and four positions each of Texture and Sharpening per camera gave 64 offscreen BGRA8 draws at 513 × 327 px. We also compared 28 native 16-bit sections, including adjacent 193 × 191 tiles and opposite corners, and seven decoded 16-bit TIFFs with the strong edits and rotation in the earlier pan test. This covers only the modes tested.

### Individual photos

| Work | 0.6 median ms | Combined median ms | 0.6 p95 ms | Combined p95 ms |
|---|---:|---:|---:|---:|
| Q3, first Fit | 553 | 498 | 824 | 517 |
| Q3, next saved Loupe | 12.14 | 11.69 | 12.38 | 12.51 |
| Q3, next Develop Fit | 549 | 490 | 584 | 511 |
| Q3, first Exposure change | 4.81 | 4.92 | 4.96 | 7.24 |
| Q3, Exposure updates | 6.59 | 6.59 | 8.45 | 8.70 |
| Q3, 100% | 585 | 410 | 624 | 426 |
| Q3, nearby move | 583 | 16 | 611 | 16 |
| α7 IV, first Fit | 347 | 321 | 374 | 333 |
| α7 IV, fine detail from open | 571 | 543 | 589 | 547 |
| α7 IV, next saved Loupe | 12.54 | 12.43 | 12.78 | 12.53 |
| α7 IV, next Develop Fit | 256 | 229 | 276 | 239 |
| α7 IV, first Exposure change | 4.87 | 4.80 | 4.90 | 4.88 |
| α7 IV, Exposure updates | 6.61 | 6.38 | 9.15 | 8.50 |
| α7 IV, 100% | 333 | 242 | 334 | 246 |
| α7 IV, nearby move | 325 | 15 | 349 | 15 |
| JPEG, first Fit | 348 | 342 | 357 | 355 |
| JPEG, next saved Loupe | 9.23 | 9.31 | 9.89 | 9.65 |
| JPEG, next Develop Fit | 305 | 305 | 312 | 317 |
| JPEG, first Exposure change | 3.36 | 4.04 | 4.07 | 4.41 |
| JPEG, Exposure updates | 4.03 | 4.02 | 6.68 | 6.84 |
| JPEG, 100% | 428 | 321 | 450 | 331 |
| JPEG, nearby move | 354 | 258 | 372 | 268 |

The pooled Exposure rows include 300 draws per input per build. Across all 900 scheduled updates per build, no interval to the next completed draw exceeded 16.7 ms. The worst interval rose from 11.51 to 12.72 ms. The p95 gaps exceeded the 8.33 ms budget for 120 Hz on all three inputs, at 9.90 to 9.95 ms on the combined build. A 60 Hz display could still stutter if a frame missed presentation. The JPEG first change slowed by 0.68 ms at the median.

### Project and batches

| Work | 0.6 median ms | Combined median ms | 0.6 p95 ms | Combined p95 ms |
|---|---:|---:|---:|---:|
| Open 5,000 entries | 84.03 | 77.73 | 89.72 | 95.96 |
| Apply preset to 50 | 3.44 | 3.31 | 3.79 | 3.43 |
| First changed Grid tile | 371 | 345 | 622 | 355 |
| All 50 before final refinement | 31,247 | 26,634 | 32,355 | 28,080 |
| All 50 including refinement | 32,596 | 27,924 | 34,320 | 30,087 |
| Q3, Try first | 872 | 774 | 1,372 | 957 |
| Q3, Try all 12 | 5,402 | 4,817 | 7,072 | 5,346 |
| α7 IV, Try first | 355 | 300 | 418 | 374 |
| α7 IV, Try all 12 | 2,050 | 1,817 | 2,268 | 1,941 |
| JPEG, Try first | 254 | 258 | 344 | 335 |
| JPEG, Try all 12 | 1,561 | 1,511 | 1,735 | 1,781 |
| Export 20 JPEGs | 12,597 | 10,701 | 14,373 | 12,395 |
| Add 100 RAWs | 5,483 | 5,469 | 5,606 | 5,522 |

Every run completed all 50 changes, verified 100 catalogue records for Add and wrote 20 JPEGs on export. The last v0.6.0 run requested 11 Grid refinements. The other nine requested 12. Keeping only the first four matched pairs gives 32,750 → 28,155 ms, the same conclusion as all five. Both builds shortlist ISO 800 and up when no reduction remains in memory. Only nine of twelve candidates meet the stricter per-camera ISO limits. Whether the reduction is still cached can change the number of requests. We did not trace individual evictions. The first and last tile times include applying the preset. The Try test requests exactly twelve tiles, so it does not exercise competition with a partially visible row.

### Release notes

Median time to see sharp detail on this Mac. Only reductions of at least 20% and 50 ms qualify. Each move starts after the first area is sharp and stays close to it.

| Edited photo | 0.6 ms | Combined ms | Speedup |
|---|---:|---:|---:|
| Q3, 100% | 584.5 | 409.7 | 1.43× |
| Q3, nearby move | 583.1 | 15.7 | 37.22× |
| α7 IV, 100% | 332.6 | 241.7 | 1.38× |
| α7 IV, nearby move | 325.2 | 15.0 | 21.64× |
| JPEG, 100% | 427.7 | 320.9 | 1.33× |
| JPEG, nearby move | 353.7 | 257.6 | 1.37× |

### Ten longest waits and what to try next

Each row uses the input with the longest median wait for that action on the combined build. The open ends at the first Fit. The fine detail time above includes the open. The first Exposure update fell below all ten. The counts are a planning example for 700 RAWs and 300 JPEGs, including 100 exports, 200 preset changes in groups of 50 and one pass through Loupe. We have no usage telemetry. Avoid summing the times. Background tasks overlap, and most moves in a mixed shoot would be much faster than the JPEG example.

The [#141](https://github.com/paulbalaji/flowstate/issues/141) column is a **GPU estimate**. Suppose the GPU halves the time for eligible work. We assume that work takes 60% of Grid and Try, 40% of export, 50% of opening a RAW and 80% of native detail. Multiply the median by one minus half that share. The earlier Bayer and warp timings suggest that those two stages alone can occupy roughly half a Q3 open. Native detail spends most of its time on whole-photo edits. The batch shares are less certain, especially with two workers. Assume no change for file reads, metadata, compression, catalogue operations or a saved Loupe preview. No complete GPU pipeline was timed.

| Action | Median ms | Example count per 1,000 photos | GPU estimate ms | Possible saving before #141, subject to identical pixels |
|---|---:|---:|---:|---|
| Grid after preset, 50 | 27,924 | 4 | 19,547 | Aim for 5.9 s by avoiding second RAW opens and overlapping reduction with tile delivery |
| JPEG export, 20 | 10,701 | 5 | 8,561 | Test overlapping encoding with preparation within the two-worker budget. A 10% cut saves 1.07 s |
| Add 100 RAWs | 5,469 | 7 | 5,469 | Check repeated metadata reads and catalogue writes. A 10% cut saves 0.55 s |
| Try 12 Q3 RAWs | 4,817 | 10 | 3,372 | Aim to save 0.82 s in shared RAW preparation |
| Open Q3 | 498 | 1 | 373 | A 15% cut in the earlier 421 ms preparation would save about 63 ms |
| Next Q3 in Develop | 490 | 100 | 368 | Hide up to one preparation on a correct idle read-ahead |
| Q3 at 100% | 410 | 40 | 246 | A quarter less time in the earlier 173 ms local passes would save 43 ms |
| Nearby JPEG move | 258 | 80 | 155 | Test sharing the existing quarter with opaque JPEGs. A 50% cut saves 129 ms |
| Open 5,000 entries | 78 | 1 | 78 | No priority. Even halving this stage saves 39 ms |
| Next saved Sony Loupe | 12 | 999 | 12 | At most 12 ms for an in-memory hit. Read-ahead already exists |

These are targets or upper bounds. Grid comes first because four batches would spend nearly two minutes on previews. A hundred Q3 steps could cost another 49 seconds. The third experiment targets work shared by Try, Grid and export.

1. **Finish Grid previews sooner.** In `Imaging.loadThumbnail` and `EngineQueue.fit`, count native opens by digest. Thumbnail preparation uses `keep: false`, so refinement can open the same RAW again. Use the known camera threshold to avoid false candidates where metadata permits, then test sharing the verified original through refinement without retaining fifty originals. Pass at ≤22 s median for all 50, first tile ≤350 ms median and no increase in peak memory.
2. **Prepare the next Develop photo when idle.** Test a single directional neighbour using the existing reduction cache. Yield to an edit or a reversal. Pass at ≤250 ms median to the next Q3 Fit after one second of dwell, over half the prepared frames used and no worse p95 on a 150 ms reversal sequence. A miss still needs the full verified read.
3. **Reduce cold Try time through shared RAW work.** Trace unpack, Bayer, warp and colour noise with two concurrent opens. Start with the largest remaining pass. Avoid another Try decoder. Pass at ≤4 s median for all twelve Q3s and ≤700 ms to the first tile, with no slower Sony batch or higher peak. A gain here can also help Grid and export.

For all three, repeat the seven-camera pixel controls and check cancellation. Reject stale previews and any change to delivered pixels. The earlier trials rejected three export workers on peak memory and four Try workers on throughput for twelve originals. A live window comparison with Lightroom remains open.

### Grid after a preset

A trace at `28dc3353` counted **76 verified RAW reads for 35 originals** on the 50-photo workload above. All 15 JPEGs went through the thumbnail queue once. While they were drawing, RAW preparation ran ahead of the six reduced frames that fit in memory.

| Caller | Work | Q3 reads | α7 IV reads |
|---|---|---:|---:|
| Thumbnail preparation | Native to 2,048 px | 15 | 20 |
| Saved preview for the 640 px tile | Rebuild an evicted 2,048 px frame | 15 | 14 |
| Refinement | Check native frame and draw at 2,048 px if needed | 8 | 4 |

Only nine of the twelve refinement requests needed new pixels. Three came from the ISO shortlist after eviction. The 600 ms wait starts after the first picture for a quick tile. For a tile that has already spent that long waiting for a place, finish the native render during preparation and save the same reduced preview for offline use. Discard the original straight away. Keep the number of outstanding cold requests within the existing frame limit. Saved tiles bypass that wait, and cancelled requests give up their turn before opening an original. This leaves the foreground canvas queue free between photos.

### From preset to finished pictures

The same offscreen workloads as above, alternating order in quiet slots on the 48 GiB Mac. These historical measurements compare `e768c268` (Grid scheduling and a Bayer shortcut) with `28dc3353`. We kept the Grid change and dropped the shortcut because Try had slower outliers and higher peak memory. The timings include both changes. Three pairs except where shown. Times include all requested refinements. With fewer than 20 runs the nearest-rank p95 is the maximum. The figures include every slow run.

| Work, ms | Before median | After median | Before p95 | After p95 |
|---|---:|---:|---:|---:|
| Grid, first of 50 mixed | 489 | 475 | 576 | 517 |
| Grid, all 50 mixed | 29,542 | 16,206 | 35,786 | 16,346 |
| Grid, first of 50 RAWs | 643 | 562 | 704 | 657 |
| Grid, all 50 RAWs | 37,105 | 25,317 | 39,879 | 26,339 |
| Scroll, first new picture | 341 | 303 | 396 | 332 |
| Scroll, eight initial pictures | 3,111 | 3,175 | 3,324 | 3,385 |
| Scroll, eight finished pictures | 5,235 | 4,735 | 5,561 | 5,239 |
| Open another Q3 | 578 | 552 | 1,011 | 585 |
| Try, first Q3 (9 pairs) | 781 | 694 | 850 | 1,393 |
| Try, twelve Q3s (9 pairs) | 4,977 | 4,661 | 5,152 | 6,797 |
| Try, twelve α7 IVs (7 pairs) | 1,904 | 1,844 | 2,038 | 2,661 |
| Export, twenty JPEGs (5 pairs) | 10,653 | 10,513 | 10,898 | 10,893 |

The original 27.9 s workload mixed RAWs and JPEGs. Its median now beats the 22 s target. A separate set of 24 Q3 and 26 α7 IV RAWs still misses it. The first pictures arrived sooner in the full runs. Seven more pairs stopped at the first picture, excluding the edit itself. Those medians moved the other way, from 336 to 349 ms mixed and 614 to 671 ms RAW. Different photos won the race. We cannot establish that the first picture always arrives as soon.

For scrolling, cancel 24 requests after 750 ms and request eight elsewhere. The last initial picture took 64 ms longer, but the first picture and the last refinement both arrived sooner. For opening, request another 15, then open a different Q3 after 500 ms and cancel outstanding requests. The clock stops when the canvas returns.

## Nearby detail on finished pictures

A 640 px move on a 33 MP Sony JPEG took **28.7 ms at the median, a 9.5× speedup**. In a separate trace at `296d24c2`, the move took 250 ms. The decoded original was already in memory. Reading it into working RGB cost 70 ms and repeating the whole-photo edits through Dehaze cost another 145 ms, including 55 ms for Texture.

Develop now keeps the same nearby quarter for finished pictures as for RAWs. Both start with the entire scene when a global adjustment needs it. Each move still checks the padded source rectangle, uses the current cancellation callback and applies detail, geometry, grain and output conversion. Transparency comes from the original samples. A new original, virtual copy or changed edit cannot use the old pixels. Compare panes share one slot, so moving between different pictures replaces it. The Before pane, 200%, masks, memory pressure and Macs below 16 GiB bypass reuse. The saved area is bounded by a quarter of 65 MP. A small original or a large viewport may leave too little room for the next move.

Five alternating pairs against `296d24c2`, separate processes in quiet slots. Same two ISO 100 JPEGs and edits as the shoot above, 1,920 × 1,280 viewport, 160 px margin. From prepared Fit to sharp centre, then 640 px right, through offscreen Metal completion. The p95 is the maximum. The 48 GiB M5 Pro ran macOS 27.3.1, Zig 0.17.1 safe and Swift 6.4.4 release.

| JPEG at 100%, ms | Before median | After median | Before p95 | After p95 |
|---|---:|---:|---:|---:|
| Centre | 351.4 | 359.5 | 360.4 | 362.4 |
| Nearby move | 272.4 | 28.7 | 286.9 | 29.8 |

Peak physical footprint through the move fell 3.6%, from 2,198 to 2,118 MB. The centre now costs an extra 8 ms at the median. The timing includes neither a drag already in flight nor screen presentation.

At Fit and 100% we changed Sharpening, Highlights, Shadows, Texture, Clarity, Luminance noise reduction and Exposure. Three pairs per zoom, 60 updates per control per process at a requested 120 Hz. JPEG drags use Fit until the native view settles. The largest p95 increase across 180 updates per control was 0.52 ms for Clarity at 100%. By median of run p95s the largest increase was 0.76 ms for Shadows at Fit. Peak footprint through the zoomed edits rose 0.8%, from 2,190 to 2,209 MB.

With the 8 GiB policy on this Mac, neither build saved any section in five pairs. Median peak footprint was 2,175 MB before and 2,176 MB after. The maxima were 2,175 and 2,188 MB (+0.6%). We verified zero extra scene storage, but cannot claim identical process peaks or performance on physical 8 GiB hardware.

### The first sharp Q3 view

One trace at `296d24c2` took 414 ms. Reading the prepared camera frame through its profile took 102 ms, Contrast and endpoints 29 ms, Highlights and Shadows 47 ms, Vibrance 36 ms, Texture 102 ms and Clarity 43 ms. The global passes still need the full image.

One experiment to try next on an unmasked frame is to run the existing CPU Contrast and endpoint tables on completed rows while Metal profiles the next band. `profileRect` already divides the 6,336 rows into 25 submissions. Overlapping half of the 29 ms would save about 14 ms. This is an estimate. It assumes the tables are built once and the CPU and GPU have enough shared memory bandwidth.

### Reject a shortcut from the Q3 mosaic to Fit (#140)

**Keep native reconstruction for the first open.** We compared two shortcuts with flowstate at `61efbc21`, using the same 2,048 px Colour render on two upright Q3 originals. One was ISO 100 and one above the native refinement threshold. Neither was tuned. Strong edits were +3 EV, Shadows +100, Highlights −100, Texture and Clarity +60, white balance 2,850 K and tint −60. The table shows p99.9 ΔE00 in 8-bit sRGB against the normal reduction, before refinement. The target is below 1 without visible artefacts.

| Reconstruction | ISO 100, plain | ISO 100, strong | High ISO, plain | High ISO, strong |
|---|---:|---:|---:|---:|
| 2×2 cells | 8.59 | 10.42 | 27.97 | 79.53 |
| Bilinear | 7.07 | 8.66 | 4.21 | 28.49 |

The cell probe integrated each Bayer phase over the mapped footprint, using a separate radial correction per colour. It reused the control's calibration and meter, omitting native colour noise reduction. Colour speckles were visible in the dark. Bilinear interpolation kept measured sites and mirrored edges, then used the existing lens correction, noise filter and reduction. It still changed over 30% of the high ISO picture by more than eight codes in at least one channel after strong edits. Both experiments ended here.

On the ISO 100 file, reading and preparing the frame took 456 ms and 4.45 CPU s at the median, compared with 66 ms and 0.42 CPU s for the cells alone. Five alternating pairs after warm-up on the 48 GiB M5 Pro, one process peaking at 863 MB RSS across both paths. The comparison excludes verification, profiling and display. The cell timing is an optimistic bound, since it omits the meter and noise filter.

**Keep native high ISO refinement too.** With normal colour noise reduction, replacing the settled 2,048 px picture with the reduced preview gave p99.9 ΔE00 of 3.61 on the Q3 and 3.60 on an α7 IV at ISO 12,800. Under the same strong edits those rose to 12.20 and 12.22. The profile and tone adjustments still depend on the samples averaged away.

### Which reduced pictures fit on disk? (#140)

A 2,048 px editable camera frame has three linear channels. Four Grid RAWs gave the following sizes in decimal MB, before metadata. The two integer encodings take the square root before rounding, subtract green from red and blue, then predict from the left and separate the high bytes.

| Representation | LZ4 minimum | LZ4 maximum | LZFSE minimum | LZFSE maximum |
|---|---:|---:|---:|---:|
| Float | 33.50 | 33.55 | 30.46 | 30.87 |
| Half | 16.63 | 16.78 | 13.87 | 14.70 |
| 16 bits | 13.80 | 15.19 | 11.54 | 13.00 |
| 13 bits | 10.02 | 11.73 | 8.57 | 9.81 |

The limit was 10 MB. At 12 bits, p99.9 ΔE00 after the strong edits above reached 1.63 on the ISO 12,800 Sony. We also tried a step of one, half and a quarter of the estimated noise in the small picture, keeping at least 10 bits. We estimated noise from the lower quartile of local median absolute diagonal differences in green, on the square-root scale. Fine detail contributes to this estimate. Even at a quarter, p99.9 was 2.12 on the low ISO Q3, 3.24 on the noisy Q3, 5.39 on the Sony and 1.04 on the EOS 5D Mark IV. Reject the larger steps. The 13-bit colour differences saved 0.26 to 0.54 MB over RGB on those four, with another 0.09 to 0.41 MB available from predicting with the row above as well.

**Try still needs its own reduction.** Reducing the 2,048 px frame to 1,024 px moved the sample boundaries when the short edge was odd. At the displayed 640 px, strong edits gave p99.9 ΔE00 of 6.15 on the Q3, 6.83 on the ZR and 2.72 to 3.61 on the other four interchangeable-lens or fixed-lens cameras. Fine branches softened. Only the iPhone's 1,536 px edge halved exactly. Keeping a second exact 1,024 px reduction would add 8.41 MB per RAW on average across the 35.

### Directional green before reducing the Q3 (#140)

Reusing the existing green pass helped at low ISO. It still left visible colour speckles at high ISO. The probe integrated green and the red and blue differences to neutral-scaled green over the footprint of each output pixel, moving its centre with that channel's lens correction. This skips native red and blue interpolation and the native warp. As for the 2×2 trial, it borrowed the control's calibration and meter and omitted native colour noise reduction.

At 2,048 px, p99.9 ΔE00 on selected 200 px squares against the full reduction was 4.61 for a roof edge, 5.18 for foliage, 2.32 for hair and 1.82 for fabric. With the same strong edits it was 3.12, 4.24, 2.12 and 1.64. There was no clear new moiré in those crops. Across the high ISO file, strong edits gave 78.28 at 2,048 px and 71.06 at 1,024 px. Stop on the Q3.

Five alternating pairs after warm-up on the same ISO 100 Q3 gave 476 ms against 169 ms, 4.49 against 1.38 CPU s. The process peaked at 863 MB across both paths. As with the cells, this covers file read and preparation through reduction, excluding verification and display.

### The smaller Canon tracks lose detail (#140)

**Keep the main RAW for first open and Try.** We decoded the 2,008 × 1,336 CRX track in four EOS R6 Mark III originals, including C-RAW. We used RGGB, the full track's levels and white balance, the same Bayer reconstruction and the per-channel lens correction scaled to the small track. Each test frame was used to fit the offset and scale to green, including after rotation. The best crop spanned about 2,004 × 1,336, centred about 0.375 px right and down. Bilinear sampling to 2,048 px kept channel averages within 0.6% of the control. Only 41–54% of the mean absolute horizontal green difference survived. Stalks in a field blurred together.

The portrait EOS 5D Mark IV conversion had twelve lossy 8-bit tiles in its 2,048 × 1,365 LinearRaw. Applying its three polynomial maps and aligning to the native picture recovered similar means, but left coloured patches in shadows. These are comparisons with the normal reduction, using the same meter and the strong settings above. Try includes a further reduction to 1,024 px before display at 640 px. Values are p99.9 ΔE00.

| Original | Fit plain | Fit strong | Try plain | Try strong |
|---|---:|---:|---:|---:|
| R6 III 0528, C-RAW | 15.59 | 26.59 | 6.57 | 10.80 |
| R6 III 0801 | 6.87 | 13.68 | 2.97 | 5.90 |
| R6 III 1750 | 25.34 | 32.42 | 11.76 | 20.48 |
| R6 III 3034 | 16.87 | 33.35 | 11.11 | 26.05 |
| 5D IV rwr 070, DNG | 18.29 | 42.29 | 12.60 | 33.82 |

The visible loss ruled both out before timing. The other ten indexed CR3s were not scored.

### Keep full-size JPEG decoding for Grid (#140)

In a stage probe on the 15 JPEGs of Grid 50, the +1 EV pictures took 5.46 s (6.54 CPU s). ImageIO decoding took 1.90 s, banded ProPhoto conversion and reduction 2.97 s, saving the neutral JPEG 0.32 s and editing the 640 px pictures 0.07 s. All three scales shared a process peaking at 1,601 MB RSS.

ImageIO half size took 3.06 s (4.15 CPU s), quarter size 2.18 s (1.74 CPU s). At +1 EV, p99.9 ΔE00 was 4.64–7.09 and 7.49–8.33 respectively. Ten quarter-size Sony previews changed from 640 × 426 to 640 × 427 and were excluded from that score. With stronger edits the ranges across all fifteen were 8.98–19.77 and 11.98–25.19. Fine detail and colours changed visibly.

Five alternating pairs after warm-up, a fresh process per 15 full-quality pictures, 48 GiB M5 Pro. The memory ceiling was a 5% increase. The three-worker trial used independent thumbnail actors.

| Median for 15 JPEGs | One | Three |
|---|---:|---:|
| Elapsed (s) | 5.59 | 2.25 |
| CPU (s) | 6.72 | 6.86 |
| Peak RSS (MB) | 1,024 | 1,514 |

The 2.48× speedup cost 48% more memory. A second pilot shared one Core Image context and reserved one of the three workers for the 60 MP files. Even the lowest of three parallel peaks (1,269 MB) exceeded the highest serial peak (1,045 MB). The parallel runs took 2.78–2.80 s (6.62–6.67 CPU s), over the 2.50 s goal. Neither approach shipped.
