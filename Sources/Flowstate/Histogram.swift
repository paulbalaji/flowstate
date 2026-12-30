import SwiftUI
import Grain
import GrainZig

struct Histogram: View {
    let lib: Library
    let photo: Photo
    var curveBackground = false
    /// Shadow and highlight warnings in the corners where that clipping shows.
    var warnings = false
    @ViewState private var plotted: (key: HistogramKey, plot: HistogramPlot)?
    @ViewState private var failed: HistogramKey?

    var body: some View {
        let key = HistogramKey(url: photo.url, originalRevision: lib.revision(for: photo),
                               digest: photo.digest, edits: photo.edits, scrubbing: lib.drafting)
        let plot = plotted?.key.digest == key.digest ? plotted?.plot : nil
        #if TIMING
        let input = WindowTiming.input
        #endif
        Canvas { context, size in
            guard let plot else { return }
            #if TIMING
            if !curveBackground { WindowTiming.drewHistogram() }
            #endif
            // Leave room inside the inspector border for distinct 0 and 255 bars.
            let inset: CGFloat = curveBackground ? 0 : 1
            let width = size.width - inset * 2
            let bar: CGFloat = curveBackground ? 1 : 2
            let height = size.height - inset
            func channelPath(_ channel: Int) -> Path {
                func y(_ index: Int) -> CGFloat {
                    height * (1 - 0.94 * CGFloat(plot.levels[channel * 256 + index]))
                }
                var path = Path()
                path.move(to: CGPoint(x: inset + bar, y: height))
                for index in 1...254 {
                    let x = inset + bar + (width - 2 * bar) * CGFloat(index - 1) / 253
                    path.addLine(to: CGPoint(x: x, y: y(index)))
                }
                path.addLine(to: CGPoint(x: size.width - inset - bar, y: height))
                path.closeSubpath()
                for end in [0, 255] {
                    let x = end == 0 ? inset : size.width - inset - bar
                    path.addRect(CGRect(x: x, y: y(end), width: bar, height: height - y(end)))
                }
                return path
            }

            // Explicit overlaps keep a neutral preview grey across display profiles.
            let red = channelPath(0), green = channelPath(1), blue = channelPath(2)
            context.fill(red, with: .color(Color(red: 0.68, green: 0.19, blue: 0.17)))
            context.fill(green, with: .color(Color(red: 0.19, green: 0.56, blue: 0.24)))
            context.fill(blue, with: .color(Color(red: 0.19, green: 0.31, blue: 0.70)))
            var inRed = context, inGreen = context
            inRed.clip(to: red)
            inGreen.clip(to: green)
            inRed.fill(green, with: .color(Color(red: 0.79, green: 0.68, blue: 0.27)))
            inRed.fill(blue, with: .color(Color(red: 0.69, green: 0.34, blue: 0.64)))
            inGreen.fill(blue, with: .color(Color(red: 0.21, green: 0.66, blue: 0.71)))
            inRed.clip(to: green)
            inRed.fill(blue, with: .color(Color(white: 0.60)))
        }
        // The data keeps its colours but stays behind the photo.
        .opacity(curveBackground ? 1 : 0.6)
        .background(Color.well)
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel("RGB histogram of current preview")
        .accessibilityValue(plot?.summary ?? "")
        .overlay(alignment: .topLeading) { if warnings { warning("shadows", plot?.shadows ?? []) } }
        .overlay(alignment: .topTrailing) { if warnings { warning("highlights", plot?.highlights ?? []) } }
        .overlay { if failed == key { Text("Preview unavailable").foregroundStyle(Color.quietInk) } }
        .help(plot?.summary ?? "sRGB preview")
        .task(id: lib.stepping && !lib.develop ? nil : key, priority: .utility) {
            failed = nil
            if lib.stepping && !lib.develop || plotted?.key == key { return }
            #if TIMING
            let requested = CACurrentMediaTime()
            defer { WindowTiming.waited(.histogram, requested, CACurrentMediaTime()) }
            #endif
            do {
                let result = try await HistogramRenderer.shared.channels(for: photo, key: key, viewer: lib.viewer, editing: plot != nil)
                try Task.checkCancellation()
                #if TIMING
                if !curveBackground { WindowTiming.plotted(photo: photo.id.value, input: input, requested: requested) }
                #endif
                plotted = (key, result)
                if !key.scrubbing, lib.viewer.needsFit(photo, canvas: true), !photo.isRaw || lib.viewer.hasEngineFrame(photo) {
                    try await Task.sleep(for: .milliseconds(600))
                    let final = try await HistogramRenderer.shared.channels(for: photo, key: key, viewer: lib.viewer,
                                                                            editing: false, settle: true)
                    try Task.checkCancellation()
                    plotted = (key, final)
                }
            } catch {
                if !Task.isCancelled { failed = key; plotted = nil }
            }
        }
    }
}

private extension Histogram {
    /// Filled when more than one pixel in a thousand has lost detail, in the colour of the lost channels.
    func warning(_ range: String, _ channels: Set<Int>) -> some View {
        let lost = !channels.isEmpty
        let names = ["red", "green", "blue"].enumerated().filter { channels.contains($0.offset) }.map(\.element)
        let state = lost ? "Clipped \(range) in " + names.formatted() : "No clipped " + range
        let colour = channels.count == 3 ? Color.active
            : Color(red: channels.contains(0) ? 0.82 : 0.25, green: channels.contains(1) ? 0.68 : 0.25, blue: channels.contains(2) ? 0.82 : 0.25)
        return Button { lib.send(.clipping) } label: {
            Path { path in
                path.addLines([CGPoint(x: 0.5, y: 7.5), CGPoint(x: 4.5, y: 0.5), CGPoint(x: 8.5, y: 7.5)])
                path.closeSubpath()
            }
            .fill(lost ? colour : .clear)
            .stroke(Color.quietInk, lineWidth: 1)
            .background(Color.well.padding(-1))
            .frame(width: 9, height: 8)
        }
        .buttonStyle(ToolButtonStyle(active: lib.clipping, width: 19, height: 18, reach: 3))
        .help(state + "\nShow clipping on the photo (J)").accessibilityLabel("Show clipping, " + range).accessibilityValue(state)
    }
}

private struct HistogramKey: Hashable {
    let url: URL
    let originalRevision: Int
    let digest: String
    let edits: Edits
    let scrubbing: Bool
}

private struct HistogramPlot: Sendable {
    let levels: [Float]
    let summary: String
    let shadows, highlights: Set<Int>

    init(bins: [UInt32], pixels: Int) throws {
        var heights = [Float](repeating: 0, count: bins.count)
        guard sg_histogram_plot(bins, bins.count, &heights, bins.count) == 0 else {
            throw Failure("Could not scale the histogram.")
        }
        levels = heights
        func clipped(_ index: Int) -> Set<Int> { Set((0..<3).filter { Int(bins[$0 * 256 + index]) * 1000 > pixels }) }
        shadows = clipped(0)
        highlights = clipped(255)
        func endpoint(_ index: Int) -> String {
            ["R", "G", "B"].enumerated().map { channel, name in
                let count = bins[channel * 256 + index]
                let percent = Double(count) * 100 / Double(pixels)
                let value = percent > 0 && percent < 0.01 ? "<0.01%" : String(format: "%.2f%%", percent)
                return name + " " + value
            }.joined(separator: "   ")
        }
        summary = "sRGB preview · smoothed square-root scale\n0     " + endpoint(0) + "\n255  " + endpoint(255)
    }
}

private actor HistogramRenderer {
    static let shared = HistogramRenderer()

    func channels(for photo: Photo, key: HistogramKey, viewer: Imaging, editing: Bool, settle: Bool = false) async throws -> HistogramPlot {
        // Coalesce scrubbing. Imaging shares the exact unmarked photo with
        // the canvas, Navigator and curve panel, including offline previews.
        if editing { try await Task.sleep(for: .milliseconds(80)) }
        var frame = try await viewer.canvas(photo, revision: key.originalRevision, scrubbing: key.scrubbing)
        if settle, let fit = try await viewer.settledCanvas(photo, over: frame, main: false) {
            frame = fit
        }
        try Task.checkCancellation()
        return try HistogramPlot(bins: frame.histogram(), pixels: frame.width * frame.height)
    }
}
