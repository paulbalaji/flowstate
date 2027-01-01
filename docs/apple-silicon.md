# Apple silicon for flowstate

How flowstate shares a photo between the processor, the graphics chip and memory, and why. The [chip table](apple-silicon-chips.md) lists every Mac chip from M1 to M6 with sources.

We timed these choices on one M5 Pro. The trials and tables are in the [long version of this page from 31 December 2026](https://github.com/paulbalaji/flowstate/blob/6b1c234b9a63c154c629e147849dc6c0c5bf1239/docs/apple-silicon.md).

## Compiler target

**One build for M1 serves every Mac.** Targets for M2 and M3 gave the same machine code. Those for M4 and M5 gave different code and the same pixels, without a consistent gain. flowstate asks how much memory a Mac has and whether it’s hot. It never asks for a chip by name.

## Processor cores

- `develop.strips` splits a step in Zig into strips, about 64 rows each for RAW reconstruction. That’s more jobs than cores, so no core waits long for the slowest. Each colour phase ends before the next one starts, because its rows read their neighbours.
- A step that reads neighbouring rows has to set up its window again for every strip. Don’t make those strips very short.
- Use user-initiated priority while someone waits and utility for background work. macOS picks the cores.
- The maths is in Zig. Accelerate was slower for colour matrices and Clarity’s blur, and quicker only for the last lookup into ProPhoto. Hand-written SME code lost to plain loops.

## Shared memory

- Zig and Metal use the same pages. A copy would cost the whole picture again: at 60 MP that’s 720 MB as RGB floats or 480 MB as 16-bit RGBA.
- Metal can wrap memory without a copy if it starts on a page and its length is rounded up to whole pages of 16,384 bytes. One owner releases it, once.
- Use shared storage with the default processor cache. Finish writing before you submit a command, and wait for the command before you read or reuse what it wrote.
- RGB floats stay packed. If a texture needs padded rows, keep to its stride all the way.
- Metal compiles with safe maths and the language of macOS 14, so every Mac runs the same shader.

## JPEG and the media engine

- **Exports keep full colour resolution (4:4:4).** Zig writes JPEGs below 100%, ImageIO writes them at 100%.
- **VideoToolbox’s hardware JPEG encoder is ruled out for exports.** It wrote 4:2:0 at every quality we tried, even from 4:4:4 planes. With the colours converted properly, it came within 0.6 dB of ImageIO on four photos at quality 0.92. Our encoder stayed 0.8 to 3.6 dB closer to the uncompressed picture and finished sooner.
- **Lossless JPEG in DNGs stays in Zig.** The hardware decoder accepted the two streams we tried and returned no pixels.
- ProRes is made for video frames. The Neural Engine runs trained models, and there are none between the RAW and the export except the one behind Subject, which macOS runs.

## After a change

Compare Metal with Zig, and a band or section with the full export, before JPEG compression. Include the photo’s edges, the last band, all four rotations, odd widths, transparent pixels, clipped lamps, deep shadows and colours outside the export’s colour space. Drag Exposure while a mixed batch exports, with the 8 GiB limits too.

## Opening RAWs in Try

On Macs with at least 24 GiB, when the selection needs only reduced RAWs, open the first alone to get it on screen sooner, then allow up to three under the shared photo budget. Other selections allow two. From 16 to under 24 GiB, admit one while editing and for a second afterwards.

When a slot frees up, open fully visible tiles first, then partly visible tiles, then the rest. Within each group, favour the tile under the pointer, then the current photo. A new preset waits for an earlier open of the same photo to finish.

## Lens correction on RAW open

In Zig, the warp projects positions in pairs with the cubic sampler inlined and checks for identity outside the column loop. Keep the order of the taps, and round products and sums separately.

## Zoom after a slider drag

- At Fit, Develop can keep opening the same original through a drag. Changing colour noise reduction or repairs invalidates the prepared frame. Moving to a different photo or revision cancels the work.
- The main photo waits briefly on navigation. An edit on that photo skips the wait and fade, even if an original check asks for fresh pixels during release.
- On release, an unmasked render with the same edits already has the final pixels for that size. Mask limits can change quality on release, so masked photos still get a fresh render.

## Sharing memory across photos

Develop starts immediately. Grid and Try take the next places, then Add and export, then background previews.

The process budget includes caches and partial files. Below 16 GiB of RAM allow 2.5 GB, from 16 GiB allow 5 GB, from 24 GiB 8 GB and from 36 GiB 12 GB.
Memory pressure, serious heat or Low Power Mode limit work to one photo. An idle queue admits one despite cached data.

Export queues up to three consecutive deliveries by original size. Charge outputs separately, including mask planes. Count shared RAWs until the last copy finishes. RAW to JPEG reserves 24 bytes/pixel plus 85 MB with mosaic Noise or 64 MB without. Allow at least 243 MB for small RAWs. Allow at least 640 MB for a DNG, which can hold the whole sensor behind a small crop: exports from the Q3’s digital zoom took up to 585 MB above idle. Unmasked JPEG inputs reserve 44 bytes/pixel plus 128 MB, or 52 plus 224 MB for neighbouring pixels. Check 3% spare above peak physical footprint over idle per process. Release after verification, before serial replacement.

Reuse ProPhoto16 pages only after all reads, including alpha and Metal retries.
Release RGB scratch before converting the finished picture. TIFF and Find Original share the conversion.

Each queue groups URLs by their first three path components and runs up to ten reads, one per URL. A rename or a symbolic link can put the same volume in more than one queue. Requests for the same stamp or bytes can share a reply.

After a second without progress, a read can lend its place to another photo. When several reads for one photo resume, they reclaim one place together. If a file opens after lending its place, the reader can retry once the queue reserves the buffer.

Cancelling the photo that started a shared read can release its reservation while another photo still needs the buffer.

Stop detaches the caller. Waiting alone never fails a read. After Stop the app waits for the job and its report. It gives up on the job only if one of its reads was already waiting for a drive.

Export uses the drive prefix to defer checks of other folders. New files claim their names exclusively, and go first when a replacement might need another drive. Before replacing a file, flowstate checks the live project, including deferred folders. A file or folder can become a link after confirmation.

Below 16 GiB, a rendered export releases cached native samples. The canvas and visible tile stay on screen, and a later pan can read the original again. At 100%, preparation for the next slider drag takes a background preview place, so it never starts together with a large export. Drawing the current view still takes priority.

Develop keeps the original camera samples for changes to colour noise reduction. A single rendered export releases them and the file bytes before rendering.

Copy releases the original samples after applying Colour Noise to a private high ISO RAW. Grid keeps them, because releasing them slowed down the first draw.

Consecutive JPEG or TIFF exports of one RAW without brush strokes can share a filtered frame when Colour Noise, Noise Amount and Noise masks match.

Copies that verify the same digest can render together as soon as the first decode finishes. Reusing the file bytes also requires an unchanged, precise file stamp.

### Opening RAWs

When Develop has no saved reduction, it checks the original’s digest while preparing the RAW from the same bytes. Only after verification can it keep the frame, save a reduction or report a decode error.

Bayer reconstruction pairs neighbouring estimates of green but keeps each site’s direction and noise decisions. Check every Bayer sample’s range before writing any RGB.

The R6 Mark III reads independent full-size C-RAW bands in parallel. The 5D Mark IV decodes reduced JPEG ranges into spare RGB storage. Uncertain joins use serial decoding.

### Copying a card

Copy checks each file on every chosen drive before opening a shot. A RAW, its selected JPEG and any XMP wait for each other. While the card reader continues, the next reader takes the verified copies in selection order. The report uses the same per-file results, so a later drive failure cannot undo an admission. On retry, check each selected format against the project on either drive before adding it. A folder review still publishes its selection together for Undo.
Copy prepares JPEGs and camera previews first. After publication, a separate reader checks the RAW pixels. It waits for one second without edits, at most ten seconds, then starts even if editing continues. A redraw alone does not restart that wait.

Copy opens the first two photos one at a time so multiple reads cannot race the first edit. From 24 GiB, verified RAWs and accompanying JPEGs can then open together on the internal drive. Each reserves room for 64 MP plus the file, or more if a JPEG header says it is larger. Publish in order before reusing a reader.

From 16 to under 24 GiB, open a pair at a time while the canvas is idle. Check for a held drag in any window and wait a second after release or a canvas draw. If editing starts, the second reader yields before its next expensive step. Reopen that file in order on the single reader. Below 16 GiB always open one at a time.

When Copy makes a reduced RAW frame, it can keep one in memory for Develop until another takes its place. Reuse it only with the same file stamp, digest, rendering version, decoder and Colour Noise settings. Skip full-size Loupe frames and coarse timestamps. Memory pressure clears the handoff.

### Adding photos

From 16 GiB, Add prepares up to four new photos on one internal volume. It rechecks stamps and saves each family in order with its latest edits. A DNG or ARW that has to be developed to learn its size reserves space for at least 64 MP, because the header can give the dimensions of a thumbnail.

External and removable drives keep one reader. Add opens a file on another device or over 128 MiB on its own, then resumes read-ahead on the first internal volume.

Read the original capture time with the file stamp before making a row editable. The first saved rating then has the evidence Locate needs even if Add stops before verification.

Check the first original while reading the next three dates. Once the four readers have work, publish dates in groups of 32 to limit Grid updates. Request the first camera thumbnail alongside its date. Grid can reuse the picture already shown in Import if the path and stamp match. A pending edit still needs the verified original.

In capture order, keep new identities at the end until another sort or a change of scope.

Loupe and the editable RAW preview share one decode after Add. The preview stores the reduced camera frame before repairs, checked against the original and its timestamps. Coarse timestamps, damage or memory pressure prevent reuse. Each uses at most 10 MB and shares the [space limit](zig.md#saved-previews) with finished Grid pictures.

Keep Try’s direct reduction. Halving the preview softens fine lines when its short side is odd.

### Loupe

At 100% and 200%, Loupe requests the full-size preview alongside the saved rendering. A native picture takes precedence whenever both are available.

From 16 GiB, Loupe requests the next two photos in the same direction, including any saved Fit pictures. Each full-size preview needs a separate reservation. Below 16 GiB it waits for the selected preview before requesting one neighbour. Changing direction cancels reads outside the new path.

At Fit, Loupe prepares nearby photos as you step, but no camera previews, because they cannot show focus at that zoom.

Loupe can decode the camera picture while it checks the same bytes against the original’s digest. It keeps the result only if the digest and file stamp both match.

### Drawing Grid

Grid reuses the original for a settled tile. Three JPEGs can draw together. Use ImageIO’s thumbnail choice because a smaller embedded JPEG can be a mask. Check the main scan at one eighth size for truncation. Without a reduced scan or thumbnail, decode as in Develop.

Count 600 ms from the tile request, including time queued. Grid and the filmstrip share a RAW draw after admission only for matching photos, revisions, edits and quality. Waiters release their reservation and retry if the producer cancels. A reduction that arrives while queued can supply a quick tile, never Fit.

Grid saves 640 px JPEGs in 4:4:4. Its 24 cached tiles keep the encoded bytes for offline Undo and virtual copies. Only the latest requested edit owns the save. Write its replacement before removing an old tile. The [space limit](zig.md#saved-previews) can evict older tiles.

Edited RAWs use Develop’s Metal preview for the 2,048 px picture, or the CPU until compilation finishes. Keep the JPEG for offline Loupe.

Budget six Grid jobs before choosing sources. Even saved previews may need originals for exposure masks or noise reduction. Decode one RAW at a time under memory pressure or below 16 GiB. From 16 to under 24 GiB, decode two while idle. If editing starts, finish the first before filtering the second. From 24 GiB, overlap reads up to the reduced frame cache capacity. Once Metal is ready, later RAWs can use the three JPEG readers. Each holds its reduction through drawing.

Finish full-size rendering outside the preparation queue. Keep the photo reservation through resizing.

Export records its journal snapshot before Grid redraws. Navigator and the histogram take priority. Running jobs continue. Until 200 ms after a slider, brush or detail draw, new jobs share one place. After a draw over 25 ms, starts are at least 700 ms apart while paused. Previews, imports and exports share one queue, oldest first. Thumbnails take turns with that queue while editing and for one second afterwards. Returning to Grid ends both limits and restarts the count. Once alternation ends, up to 16 thumbnails can start before the next waiting job. To avoid redraws, new rows wait up to a second for release, copied RAWs up to ten. Grid and Add share one check per pending original.

When a RAW is open and there is no memory pressure, one cold thumbnail can decode and reduce away from the queue serving zoomed drags.

### Light around the photo

Shell and Glow soften a 64 × 40 thumbnail on the CPU. Glow also spreads its edges across a 160 × 100 grid at Fit. Both blur in linear RGB and draw one still. A failed shader could quit the app, so this decoration doesn’t use one.

The panels and current photo’s rim keep their light until the new preview arrives, so they never flash grey between photos.

### Moving a slider at Fit

The Develop canvas starts the draft from the pointer event, so drawing can overlap the panel update. SwiftUI sends the same request with the latest layout. A single worker takes the newest pending edit as soon as it finishes a draw. It leaves at most one completed result waiting for the main thread, so a busy layout cannot build up a queue of textures. Fit, zoomed detail and errors all use that delivery. Each finished frame carries its photo, edits and generation through presentation. Ending the drag invalidates the old generation, including when Undo or a change of focus cancels the draft.

### Releasing a slider

The canvas owns its focus and the key monitor reads the focused slider or preset, so moving focus doesn’t update the whole workspace. Changing photo closes open menus without rebuilding their buttons or the Grain and Glow panels.

### Editing and moving at 100%

Show Spots measures local contrast once per edited preview. Threshold only changes the gain and packs the grey overlay. A repair, a changed original or a different photo needs a new measurement.

Fit can show the reduced RAW while native detail finishes. Keep the opening cover for crops, clipping warnings and Reduce Motion.

Below 16 GiB, when Fit decodes the current RAW it can keep one unfiltered original up to 65 MP. Colour noise changes reduce from it directly. Moving on, returning to Grid, memory pressure or starting a rendered export releases it. A saved preview alone does not include the original.

At Fit, neighbouring pixels can share sensor samples. Restore Colour Noise in bands on the sensor grid, then average the rounded samples with their exact overlaps. The open RAW lends each reduction its own temporary buffers and makes their contents discardable between draws.

At 100%, read the visible area and its filter margin at the original stride.

After 250 ms at Fit, Develop can prepare a RAW for zoom at preview priority. Zoom joins that read. Moving on cancels it without blocking the next canvas. Low Power Mode and serious thermal pressure skip it.
Reuse unchanged colour during Texture and sharpening drags. A Texture drag also keeps the horizontal sums of its filter, since Amount only enters the vertical pass. Another filter that needs the same memory drops them, and export strips never use them. Keep gradients read with the preview until their record changes, so another slider does not redo the colour. A distant pan can reuse finished tone and noise guides for the same RAW and edits.

For a straightened photo, only the corners determine the bounds of an affine section. Distortion and perspective still check every sample. Prepare slider taps in independent rows and compare adjacent sections with the full export, including at the photo edges. When wider filters allow, run Texture on just the section with a 21 px margin.

Keep up to one quarter of a developed picture, including gradients, at 16 GiB, or a whole frame from 24 GiB when a filter already needed it.

A thumbnail can borrow the open RAW but cannot replace it. The native frame owns its section, guides and light. A different decode, noise setting or repair gets a fresh set. Keep the photo, file digest and rendering version with developed frames so virtual copies can share camera samples safely.

For a saved brush at Fit, reuse an open RAW only if its digest, colour noise settings and repairs match. Verify the file again before drawing. During a mask slider drag, prepare changed masks on the same frame only if they need no guide or the matching original guide is still open. Release it when the drag ends.

Brush and Subject need the whole finished image. From 24 GiB, reuse that image after verifying the original again. Limit this to 65 MP, charge the saved region to the shared budget and release it under memory pressure.

### Large projects

Photo records share storage until edited. Compare uses Grid’s index for one or two photos and keeps its own order during Add or in stacks. Keep edits with each record, because Grid uses them for marks and previews.

Use existing coverage for a single brush or Subject overlay, and reuse the open camera frame for guided brushes.

When switching brushes, verify the RAW again and reuse the open mask’s edge guide if its digest matches. Follow edges samples the original before edits or repairs. Export replays the strokes before replacing the RAW samples with the result of colour noise reduction. Only the masks need to survive that step.

Preset discovery stays off the main thread.

Keep Metal maths safe. Only the positive branch of the Lab transfer uses a fast cube root.

When Develop needs a linear working plane, the built-in RAW profile owns it unless the caller supplies one. Both the processor and Metal fill it before Develop reads it, so use the page allocator without a fill on allocation or release.

### Full-size edits on Metal

First zoom and full export share Metal passes through Dehaze on large photos with Highlights, Shadows, Clarity or Dehaze. Large RAWs without masks also use Metal for light edits. A section reads the full sensor plane from its own starting pixel.

When a RAW section needs no whole-photo guides, masks or further noise reduction, Metal sharpens it before projection. Rows read the original light. Columns read those rows and update only their own pixel, so the section needs no second colour buffer.

Submit independent colour work in bands of at most 256 rows. Live texture draws run on a separate queue. Before submitting more native work, wait for the draw already on the GPU. The next band can then run even if the slider is still moving.

Measure Clarity after Texture to preserve strong edits at 100%. The tone pyramid, a 256-row Texture buffer and the Clarity grid reuse one allocation.

Glow keeps its CPU stages. Retry a failed command once from the original input and report a second failure.

### Export memory

When a batch has two workers, take turns rendering independent RAWs so both full-size working buffers need not be live together. Decoding, colour conversion and encoding can still overlap. A prepared brush mask stays with its worker.

RAW exports on Metal request bands from the output back to the sensor. Add each filter’s neighbours in reverse order, including the extra rows for noise reduction. Window sums restart every eight pixels. Each band delivers only its centre. A rotated or resized band requests the sensor rectangle behind each tile.

Measure whole-photo guides in edit order. Clarity needs the result of Texture and Dehaze needs the result of Clarity. With neither projection nor staging, the first such measurement saves the textured RGB as three floats per pixel. Use the idle output pages beyond the first band and its neighbours, plus at most 256 MiB of scratch. Otherwise repeat the earlier filters in bands.

The last sweep replaces those floats with eight bytes per output pixel, so it cannot catch the unread rows. An unaligned destination gets a separate staging band. Stop discards unfinished output.

Only the JPEG encoder’s conversion of weighted coefficients to signed 16-bit integers skips the range check. The 8 × 8 input holds centred colour samples. Its norm is at most 1,024, and the normalised transform and quantisation cannot increase it.

For a limited JPEG, count the bits for all Huffman symbols and their values before writing the scan. Skip a quality only if this minimum already exceeds the limit. Check the actual length before keeping it.

Metal reads Develop’s ProPhoto16 pages directly. JPEG uses sRGB on white at every quality. TIFF keeps transparency and 16 bits in sRGB and Display P3. ProPhoto RGB goes straight to the writer. ImageIO writes TIFF directly into the buffer used to save the file.

### RAW reconstruction

The Mac reconstructs aligned RGGB samples in Metal. Green and direction estimates expire before the lens pass. The rectilinear crop takes the decoder’s stride, active bounds and calibration, with the interpolation phases shared with Zig. Start the first pipelines at launch. A failed command gets one retry with the immutable input, then the photo reports an error. Linux and reference tests keep the Zig implementation.

Meter the unfiltered camera samples once with an exact histogram of complete 8 × 8 green sums. Zig reads three numbers for the tone tables. Keep the RGB cell means and colour noise calibration with the original. Native Develop borrows the filtered camera buffer directly.

When the Colour amount changes at Fit, restore each sample as Metal reduces the image. The rounded samples determine both the area mean and the noise covariance, so reuse neither across amounts. Accumulate centred integer moments in sensor order, then rotate and pool by brightness. Only the reduced pixels and 256 noise buckets go back to Zig.

Share one Metal queue across reconstruction and passes that borrow photo buffers. With a queue for each pass, export workers compete with the canvas and slider drags get slower.
