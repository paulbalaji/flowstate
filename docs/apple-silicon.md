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

- **Keep full colour resolution for delivery.** flowstate writes 4:4:4 JPEGs in Zig below 100% and uses ImageIO at 100% and for metadata. At 0.92 the hardware session was 4.11× to 4.89× faster full size, yet produced larger files with lower PSNR. Parsing SOF0 showed 4:2:0 from both at 0.92. ImageIO gave 4:4:4 at 1.00, hardware stayed at 4:2:0. A separate Display P3 tag probe found 536 ICC bytes in ImageIO APP2 and zero in VideoToolbox, even with the pixel buffer attachment and accepted ICC property. The sRGB outputs had no APP2 ICC payload on either route. Consider hardware only for disposable previews after checking quality at the actual cache setting.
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

### Opening RAWs in Try

On Macs with at least 24 GiB, when the selection needs only reduced RAWs, open the first alone to get it on screen sooner, then allow up to three under the shared photo budget.
Other selections allow two. From 16 to under 24 GiB, admit one while editing and for a second afterwards. The measurements below predate GPU reconstruction.

### Earlier trial with four opens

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
project writes and window presentation. RSS includes earlier stages.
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
before adding more thumbnail workers. This excludes project publication,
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

## Zoom after a slider drag

At Fit, Develop can keep opening the same original through a drag. Changing colour noise reduction or repairs invalidates the prepared frame. Moving to a different photo or revision cancels the work.
At Fit the main photo waits briefly on navigation. An edit on that photo skips the wait and fade, even if an original check asks for fresh pixels during release.
On release, an unmasked render with the same edits already has the final pixels for that size. Mask limits can change quality on release, so masked photos still get a fresh render.

## Sharing memory across photos (#140)

Develop starts immediately. Grid and Try take the next places, then Add and export, then background previews.
The process budget is 2.5 GB below 16 GiB of RAM, 5 GB from 16 GiB, 8 GB from 24 GiB and 12 GB from 36 GiB.
Memory pressure, serious heat or Low Power Mode restrict queued work to one photo at a time.
Export allows up to three originals at 64 bytes per pixel before resizing. Replacements stay serial. The worker gives back its memory allowance once it has flushed and verified the temporary file, before moving the previous file to the Trash.
When the destination can hold the original RGB picture, use the same ProPhoto16 pages for both. The last stage writes only after all source reads, including alpha and any Metal retry. Check full size, rotation and transparency against separate buffers.
Release RGB scratch before converting the finished picture. TIFF and Find Original share the conversion.
Each queue groups URLs by their first three path components and runs up to ten reads, one per URL. A rename or a symbolic link can put the same volume in more than one queue. Requests for the same stamp or bytes can share a reply.
After a second without progress, a read can lend its place to another photo. When several reads for one photo resume, they reclaim one place together. If a file opens after lending its place, the reader can retry once the queue reserves the buffer.
Cached planes and partial files count towards the memory limit. Cancelling the photo that started a shared read can release its reservation while another photo still needs the buffer. When nothing is running or drawing, one photo can always start because cached data may stay in memory indefinitely.
Stop detaches the caller. Waiting alone never fails a read. After Stop the app waits for the job and its report. It gives up on the job only if one of its reads was already waiting for a drive. The slow drive checks hold the system calls while another drive finishes Grid, Develop and Export.
Export uses the drive prefix to defer checks of other folders. New files claim their names exclusively. When a replacement might need another drive, new files go first.
Before replacing a file, flowstate checks the live project, including deferred folders. A file or folder can become a link after confirmation.
Below 16 GiB, a rendered export releases cached native samples. The canvas and visible tile stay on screen. A later pan can read the original again.
At 100% on these Macs, preparation for the next slider drag takes a background preview place. It can build a full linear picture even for a small visible tile. This keeps a large export and that preparation from starting together. Drawing the current view still takes priority.

Develop keeps the original camera samples for changes to colour noise reduction. A single rendered export releases them and the file bytes before rendering.
Copy releases the original samples after applying Colour Noise to a private high ISO RAW. Grid keeps them because releasing them slowed down the first draw.
Consecutive JPEG or TIFF exports of the same RAW with matching Colour Noise and no brush strokes can share the filtered frame.
Copies that verify the same digest can render together as soon as the first decode finishes. Reusing the file bytes also requires an unchanged, precise file stamp.
Releasing the RAW only at sRGB conversion still peaked at 2,662 MB with the 8 GB budget. Lowering Core Image’s memory target reached 2,518 MB. Converting in strips changed 14 of 20 JPEGs.

### Opening RAWs

Bayer reconstruction pairs neighbouring estimates of green but keeps each site's direction and noise decisions. Check the sample range in blocks before writing RGB.
Skip redundant fills for Q3 mosaics, camera planes and long lossless JPEG scans.
The R6 Mark III reads independent full-size C-RAW bands in parallel. The 5D Mark IV decodes reduced JPEG ranges into spare RGB storage. Uncertain joins use serial decoding.

### Adding photos and drawing Grid

Copy checks each file on every chosen drive before opening a shot. A RAW, its selected JPEG and any XMP wait for each other. While the card reader continues, the next reader takes the verified copies in selection order. The report uses the same per-file results, so a later drive failure cannot undo an admission. On retry, check each selected format against the project on either drive before adding it. A folder review still publishes its selection together for Undo.
Copy opens the first two photos one at a time so multiple reads cannot race the first edit. From 24 GiB, verified RAWs and accompanying JPEGs can then open together on the internal drive. Each reserves room for 64 MP plus the file, or more if a JPEG header says it is larger. There are four readers, but the 8 GB budget only has room for three of these reservations. From 36 GiB, the 12 GB budget has room for all four. Publish in order before reusing a reader.
From 16 to under 24 GiB, open a pair at a time while the canvas is idle. Check for a held drag in any window and wait a second after release or a canvas draw. Reading the copied RAWs afterwards only waits for edits. If editing starts, the second reader yields before its next expensive step. Reopen that file in order on the single reader. Below 16 GiB the memory limit has room for one file at a time.
From 0.16.0 these readers prepare JPEGs and the camera previews of RAWs. They still pay off. With 48 GiB, Copy of 100 RAWs ends after 5.0 s instead of 8.5 with one reader, and of 50 RAWs with 50 JPEGs after 7.0 s instead of 15.2. With 16 GiB it’s 6.9 s instead of 8.5 and 11.5 instead of 14.4.
After publication Copy can keep the first selected RAW reduction in memory for Develop until the final photo takes its place. Reuse it only with the same file stamp, digest, rendering version, decoder and Colour Noise settings. Skip full-size Loupe frames and coarse timestamps. Memory pressure clears the handoff.
From 16 GiB, Add prepares up to four new photos on one internal volume. It rechecks stamps and saves each family in order with its latest edits.
When Add needs to develop a DNG or ARW to learn its size, it reserves space for at least 64 MP, as Copy does. The header can give the dimensions of a thumbnail.
External and removable drives keep one reader. Add opens a file on another device or over 128 MiB on its own, then resumes read-ahead on the first internal volume. Known paths do not use a reader slot.
Read the original capture time with the file stamp before making a row editable. The first saved rating then has the evidence Locate needs even if Add stops before verification. A changed stamp or unreadable header supplies no evidence.
Check the first original while reading the next three dates. Once the four readers have work, publish dates in groups of 32 to limit Grid updates. Request the first camera thumbnail alongside its date. Grid can reuse the picture already shown in Import if the path and stamp match. A pending edit still needs the verified original.
In capture order, keep new identities at the end until another sort or a change of scope. Check with earlier captures arriving later and rate the next photo with the keyboard.
For JPEGs in Grid, request the main scan at one eighth size and read its pixels before checking its status. This lets ImageIO check several files at once. An embedded thumbnail can survive a truncated scan. If the reduced scan or thumbnail is unavailable, decode the original as for Develop. A valid lossless JPEG can have no lazy pixel data.
Keep ImageIO's thumbnail choice because a smaller embedded JPEG can be a mask.

Loupe and the editable RAW preview share one decode after Add. The preview stores the reduced camera frame before repairs, checked against the original and its timestamps.
Coarse timestamps, damage or memory pressure prevent reuse. Each RAW preview uses at most 10 MB and shares the [space limit](zig.md#saved-previews) with finished Grid pictures.
Keep Try's direct reduction. Halving the preview softens fine lines when its short side is odd.

At 100% and 200%, Loupe requests the full-size preview alongside the saved rendering. A native picture takes precedence whenever both are available.
From 16 GiB, Loupe requests the next two photos in the same direction, including any saved Fit pictures. Each full-size preview needs a separate reservation. Below 16 GiB it waits for the selected preview before requesting one neighbour. Changing direction cancels reads outside the new path.
It skips camera previews at Fit, including neighbours, because they cannot show focus at that zoom.
At Fit, Loupe still prepares nearby photos as you step.
When Develop has no saved reduction, it checks the original’s digest while preparing the RAW from the same bytes. Only after verification can it keep the frame, save a reduction or report a decode error.
Loupe can decode the camera picture while it checks the same bytes against the original's digest. It keeps the result only if the digest and file stamp both match.

Grid reuses the original for a settled tile instead of opening it twice. Up to three JPEGs can draw together.
Count the 600 ms for a tile to stay in view from its request. A photo that waited in the queue can refine as soon as its first picture arrives.
For edited RAWs, Grid uses Develop's Metal preview to make the 2,048 px picture as soon as the shader library is ready. Until then it uses the CPU so the first tile needn't wait for compilation. Keep the JPEG for Loupe when the drive is away.
After scrolling stops on Macs with 16 to under 24 GiB, Grid can decode two RAWs while idle. If editing starts during the second decode, wait for the first before filtering. From 24 GiB, Grid can overlap as many RAW reads as the reduced frame cache holds. The shared photo budget limits Grid to six jobs before choosing a source. Even a saved picture can need an original for an exposure mask.
A saved reduction may still need the original for noise reduction. These later reads share the same places so they can overlap the next reduction.
Once the camera frame is ready, Grid finishes the full-size rendering outside the queue that prepares the next photo. Each tile keeps its photo reservation until resizing finishes.
From 24 GiB, a RAW that queued behind the first group can use the three JPEG readers for previews once Metal is ready. The first tiles avoid competing for the CPU during shader compilation. Each reader holds the prepared reduction through drawing so that cache eviction cannot change the picture.
On smaller Macs and under memory pressure, Grid prepares one original at a time. No Grid decode on this queue runs on the canvas actor.
Export sets the journal snapshot before returning to Grid, so file delivery can start while the side panels redraw. Navigator and the histogram take screen priority while drawing. Showing a finished edit leaves the queue free as soon as the draw ends. Running jobs continue during a drag. Until 200 ms after the last slider, brush or detail draw, or until you return to Grid, new Grid, import, export and preview jobs share one place on every Mac. During an edit, thumbnails take turns with the oldest other waiting job until you return to Grid or stop editing for a second. At other times, up to 16 thumbnails can start before that job. Returning to Grid during that first second resets the count, as does starting a job other than a thumbnail from the queue. The next job starts between draws as soon as the last one ends. A second job at the same time can delay the next draw. If a picture took longer than 25 ms, as with a brush on 60 megapixels, the next job starts 0.7 s after the last one at the earliest. A new row waits up to a second for the drag to end and a copied RAW up to ten, because each one redraws the window. Grid and Add share one check per pending original.
When a RAW is open and there is no memory pressure, one cold thumbnail can decode and reduce away from the queue serving zoomed drags.

### Light around the photo

Shell and Glow soften a 64 × 40 thumbnail on the CPU. Glow also spreads its edges across a 160 × 100 grid at Fit.
Both blur in linear RGB and draw one still. This keeps shader compilation out of a decoration that could otherwise quit the app.
The panels and current photo’s rim keep their light until the new preview arrives, so they never flash grey between photos.
If a preview fails, the window tries once more after 150 ms. A second failure or an empty selection brings back the background.

### Releasing a slider

The canvas owns its focus and the key monitor reads the focused slider or preset. Moving focus no longer needs to update the whole workspace. Changing photo closes the Profile, White balance, Grain type and Add a glow menus without rebuilding their buttons or the Grain and Glow panels.
Check by dragging Exposure, releasing and pressing Right Arrow immediately. The next photo should open. Click the thumb without moving it and the arrow should adjust Exposure instead. Escape while dragging discards the edit.

### Editing and moving at 100%

Show Spots measures local contrast once per edited preview. Threshold only changes the gain and packs the grey overlay. A repair, a changed original or a different photo needs a new measurement. The smaller, unedited guide still picks repair sources.

Fit can show the reduced RAW while native detail finishes. Keep the opening cover for crops, clipping warnings and Reduce Motion.
Below 16 GiB, when Fit decodes the current RAW it can keep one unfiltered original up to 65 MP. Colour noise changes reduce from it directly, including the first change. Moving on, returning to Grid, memory pressure or starting a rendered export releases it. A saved preview alone does not include the original.

At Fit, neighbouring pixels can share sensor samples. Restore Colour Noise in bands on the sensor grid, then average the rounded samples with their exact overlaps. The open RAW lends each reduction its own temporary buffers and makes their contents discardable between draws.
At 100%, read the visible area and its filter margin at the original stride. Check against the whole filtered photo across rotations, including partial cells and signed shadows.
After 250 ms at Fit, Develop can prepare a RAW for zoom at preview priority. Zoom joins that read. Moving on cancels it without blocking the next canvas. Low Power Mode and serious thermal pressure skip it.
Reuse unchanged colour during Texture and sharpening drags. A distant pan can reuse finished tone and noise guides for the same RAW and edits.
For a straightened photo, only the corners determine the bounds of an affine section.
Distortion and perspective still check every sample. Prepare the slider taps in independent
rows and compare adjacent sections with the full export, including at the photo edges.
When wider filters allow, run Texture on just the section with a 21 px margin.

Keep up to one quarter of a developed picture, including gradients, at 16 GiB, or a whole frame from 24 GiB when a filter already needed it.
A thumbnail can borrow the open RAW but cannot replace it. The native frame owns its section, guides and light. A different decode, noise setting or repair gets a fresh set. Keep the photo, file digest and rendering version with developed frames so virtual copies can share camera samples safely.

For a saved brush at Fit, reuse an open RAW only if its digest, colour noise settings and repairs match. Verify the file again before drawing. During a mask slider drag, prepare changed masks on the same frame only if they need no guide or the matching original guide is still open. Release it when the drag ends. Skip replay when every mask is inactive and mask data is complete.
Brush and Subject need the whole finished image. From 24 GiB, reuse that image after verifying the original again.
Limit this to 65 MP, charge the saved region to the shared budget and release it under memory pressure.

### Large projects

Photo records share storage until edited. Compare uses Grid's index for one or two photos and keeps its own order during Add or in stacks.
Use existing coverage for a single brush or Subject overlay, and reuse the open camera frame for guided brushes.
When switching brushes, verify the RAW again and reuse the open mask’s edge guide if its digest matches. Follow edges samples the original before edits or repairs. Export replays the strokes before replacing the RAW samples with the result of colour noise reduction. Only the masks need to survive that step.

Shift with a flag or rating remembers the next photo by ID and uses the visible index after the mark changes the order or filter.
Keep edits with each record. Deferring reads saved little, and Grid uses them for marks and previews.
Both isolated SwiftUI cells and an AppKit scroll view missed 8.3 ms per arrow step.
Preset discovery stays off the main thread. Scanning overlapped the first rating and Exposure drag.

Keep Metal maths safe. Only the positive branch of the Lab transfer uses a fast cube root.
Its input is non-negative and the linear branch handles values up to (6/29)³.
Check saturated lamps against the processor and inspect the darkest and brightest edited crops.

When Develop needs a linear working plane, the built-in RAW profile owns it unless the caller supplies one.
Both the processor and Metal fill it before Develop reads it, so use the page allocator
without a fill on allocation or release. Keep the checks on the pixel loops.
Compare the complete 16-bit output including the last partial band after a change.

For #141, measure the native profile through delivery directly. Scaling an idle Fit by pixel count overstates the work.

### Full-size edits on Metal

First zoom and full export share Metal passes through Dehaze on large photos with Highlights, Shadows, Clarity or Dehaze.
Large RAWs without masks also use Metal for light edits. A section reads the full sensor plane from its own starting pixel.
When a RAW section needs no whole-photo guides, masks or further noise reduction, Metal sharpens it before projection.
Rows read the original light. Columns read those rows and update only their own pixel, so the section needs no second colour buffer.
Check the centre, corners and adjacent sections against a full export at radii 0.5 and 3.
Submit independent colour work in bands of at most 256 rows. Live texture draws run on a separate queue. Before submitting more native work, wait for the draw already on the GPU. The next band can then run even if the slider is still moving.
Check Exposure through a completed Fit draw while exporting a mixed batch, including the 8 GiB policy.
Measure Clarity after Texture to preserve strong edits at 100%. The tone pyramid, a 256-row Texture buffer and the Clarity grid reuse one allocation.
Glow keeps its CPU stages. Retry a failed command once from the original input and report a second failure.

### Export memory

When a batch has two workers, take turns rendering independent RAWs so both full-size working buffers need not be live together. Decoding, colour conversion and encoding can still overlap. A prepared brush mask stays with its worker. Runs of virtual copies share their original as before. Three-worker batches keep independent renderers to maintain throughput.

RAW exports on Metal request bands from the output back to the sensor. Add each filter's neighbours in reverse order, including the extra rows for noise reduction. Window sums restart every eight pixels. Each band delivers only its centre. A rotated or resized band requests the sensor rectangle behind each tile.
Measure whole-photo guides in edit order. Clarity needs the result of Texture and Dehaze needs the result of Clarity. With neither projection nor staging, the first such measurement saves the textured RGB as three floats per pixel. Use the idle output pages beyond the first band and its neighbours, plus at most 256 MiB of scratch. Otherwise repeat the earlier filters in bands.
The last sweep replaces those floats with eight bytes per output pixel, so it cannot catch the unread rows. An unaligned destination gets a separate staging band. Stop discards unfinished output. Check both layouts across the band boundaries, including a partial last band.

Only the JPEG encoder's conversion of weighted coefficients to signed 16-bit integers skips the range check.
The 8 × 8 input holds centred colour samples. Its norm is at most 1,024, and the normalised transform
and quantisation cannot increase it. Keep the check in tests and check odd widths and final blocks.

For a limited JPEG, count the bits for all Huffman symbols and their values before writing the scan.
Include the headers, metadata, restarts and end marker. Padding and stuffed bytes can only add space.
Skip a quality only if this minimum already exceeds the limit. Check the actual length before keeping it.

Metal reads Develop’s ProPhoto16 pages directly. JPEG uses sRGB on white at every quality. TIFF keeps transparency and 16 bits in sRGB and Display P3. ProPhoto RGB goes straight to the writer. Find Original reads the same pixels as the encoder. ImageIO writes TIFF directly into the buffer used to save the file. A data consumer made it hold another whole TIFF.
Check both conversions against the D50 profile matrices and transfer curves in double precision before encoding. Include translucent pixels and colours outside the destination gamut.

### RAW reconstruction

The Mac reconstructs aligned RGGB samples in Metal. Green and direction estimates expire before the lens pass. The rectilinear crop takes the decoder’s stride, active bounds and calibration, with the interpolation phases shared with Zig. Start the first pipelines at launch. A failed command gets one retry with the immutable input, then the photo reports an error. Linux and reference tests keep the Zig implementation. Threadgroups follow the pipeline’s width and limit. A one-row grid, including the meter reductions, gets a single row per group.
Compare Metal against Zig with clipped, tiny, wide and odd mosaics starting partway into a page, as in CR2. Check lens sampling in both orientations on a strided crop, including a warp outside the sensor.

Meter the unfiltered camera samples once with an exact histogram of complete 8 × 8 green sums. Zig reads three numbers for the tone tables. Keep the RGB cell means and colour noise calibration with the original. Native Develop borrows the filtered camera buffer directly.

When the Colour amount changes at Fit, restore each sample as Metal reduces the image. The rounded samples determine both the area mean and the noise covariance, so reuse neither across amounts. Accumulate centred integer moments in sensor order, then rotate and pool by brightness. Only the reduced pixels and 256 noise buckets go back to Zig. Compare both the native filter and the reduction with Zig at all four rotations.

Share one Metal queue across reconstruction and passes that borrow photo buffers. A new queue for each pass let three export workers compete with the canvas, taking Exposure p95 from 14.87 to 19.45 ms. With the shared queue, p95 was 14.36 ms against 15.64 ms for the original renderer in six pairs of 120 frames during nine exports.

On M5 Pro, sharing Bayer neighbours across 2 × 2 or 4 × 1 outputs per thread cut the colour pass from 698 ms to 294 or 329 ms across 35 RAWs. Keep one output per thread. Grid 50 fell only from 6.74 to 6.40 seconds, short of the 10% goal.
