# Brush and Subject

[MaskSession](../Sources/Flowstate/MaskSession.swift) keeps tool choices separate from the photo. [MaskMarksView](../Sources/Flowstate/MaskCanvas.swift) covers the transformed photo, with its origin at the top left even in the zoomed scroll view. The engine undoes turns, perspective and cropping. The outer ring shows the radius in thousandths of the upright long edge, the inner ring the start of feathering.

[BrushTool](../Sources/Flowstate/BrushTool.swift) batches points while its actor draws. A press starts the stroke, including a single click. Option on press erases from that brush. Each stroke keeps the same Size, Feather, Flow and Follow edges. Out-of-bounds samples break the line. The live mask and guide stay with the session and the canvas receives immutable frames. The overlay shows a new selection before it has any adjustments.

On release, [BrushSession.lift](../Sources/Grain/Brush.swift) returns a photo with its new stroke. The workspace saves the nodes and photo together through the same transaction and Undo step as a gradient, including Auto Sync. Cancelling discards the live session. A failed save leaves the previous record in place. A stroke can hold 1 MiB and the photo 64 MiB of saved mask data.

## Redraw and timing

The first preview at each size draws the whole frame. Warm previews of opaque RGB pictures without repairs update the bounds of accumulated paint, including filter margins. Fit resamples the affected footprint. More complex geometry resamples the full result. Changing a global noise estimate, tone pyramid or running sum requires a full redraw, as do shared scratch maps, Glow and grain. RAW, transparency, repairs and overlays keep their existing full paths.

Run `Scripts/brush-timing.sh` after building Checks. The synthetic 60 MP JPEG measures input through completed frame, excluding preparation, lift and screen presentation. It varies prior strokes and active masks separately. Duplicated masks share saved coverage. On the shared Mac use the quiet slot.

## Subject

The panel calls `MaskSession.selectSubject(part:)` with an optional operation. An empty selection reports “No subject found.” in the status line and creates no mask. A successful selection shows its overlay and makes one Undo step. Changing photos or leaving Masking cancels the request. Use Invert for the background and a separate brush to touch up the edges.

Vision sees an upright, unedited image up to 2048 pixels on the long edge. On 19 public photos the median overlap with a full-size selection was 99.80% at that size, after thresholding at half opacity. The same meeting photo took 22 ms warm for detection, scaling and compression against 103 ms at 24 MP. These exclude photo decoding. Fine hair, spokes and glass remain difficult. There is no separate selection of people.

The catalogue stores Subject as a parentless node of kind 1, alongside strokes of kind 0. The first eight bytes are little-endian width and height, followed by the zlib stream of upright 8-bit alpha. SHA-256 covers a distinct prefix and the complete payload. Each dimension is checked before inflation. The mask covers the uncropped picture from edge to edge. Develop and export interpolate at pixel centres. Missing data disables the whole affected layer, including Invert, and leaves the stored reference intact.

For a local check after building, run `.build/release/Checks --subject-only EMPTY.jpg PHOTO.jpg PHOTO.CR3 ...` on public samples. The first file should have no foreground. Omit all files to run the synthetic checks alone.

### Proposed batch behaviour

Keep a Subject instruction in a preset. For Sync or Paste to 200 photos, queue each distinct original once, with the current photo first. Use one worker, release each frame immediately, share the result across copies and show progress with Cancel. Check the original and edit revision before applying. Skip changed photos, failures and empty selections, then report the counts. Commit completed photos in small transactions with one grouped Undo. Until then, leave masks alone when the source contains Subject.
