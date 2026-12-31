import SwiftUI
import Grain

struct DetailPanel: View {
    @Environment(\.inspectorLayout) private var layout
    @Binding var value: FinishingEdits
    let lib: Library
    let photo: Photo
    @ViewState private var zoom = true
    @AppStorage("inspector.sharpening") private var sharpening = false
    @AppStorage("inspector.noise") private var noise = false

    func amount(_ title: String, _ key: WritableKeyPath<FinishingEdits, Double>,
                maximum: Double = 100, colors: [Color] = []) -> DevelopSlider {
        DevelopSlider(title, value: $value[dynamicMember: key], range: 0...maximum,
                      neutral: key == \.chroma ? photo.initialEdits.finishing?.chroma ?? 0 : 0, colors: colors)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { zoom.toggle() } label: {
                subtitle("Close-up", open: zoom)
            }.help("Show or hide the close-up").accessibilityValue(zoom ? "Expanded" : "Collapsed")
            if zoom {
                Color.well.aspectRatio(1, contentMode: .fit)
                    .overlay {
                        FrameView(engine: lib.viewer, photo: photo, edge: 2048, originalRevision: lib.revision(for: photo), scrubbing: lib.drafting)
                            .frame(width: layout.detailMagnified, height: layout.detailMagnified)
                    }
                    .clipShape(Rectangle()).padding(.horizontal, layout.detailInset).padding(.top, 6).padding(.bottom, 4)
            }
            group("Sharpening", open: $sharpening) {
                amount("Amount", \.sharpen, maximum: 150,
                       colors: [Color(white: 0.45), Color(white: 0.5), Color(red: 0.70, green: 0.34, blue: 0.32)])
            } more: {
                DevelopSlider("Radius", value: $value.radius, range: 0.5...3, neutral: 1, digits: 1, unit: "pixels")
                    .available(when: value.sharpen > 0)
                DevelopSlider("Detail", value: $value.detail, range: 0...100, neutral: 25)
                    .available(when: value.sharpen > 0)
                DevelopSlider("Edge mask", value: $value.masking, range: 0...100)
                    .available(when: value.sharpen > 0)
            }.adjustmentGroup("Sharpening")
            group("Noise Reduction", open: $noise) {
                amount("Amount", \.luminance)
            } more: {
                if filtered {
                    DevelopSlider("Detail", value: $value.lumaDetail, range: 0...100, neutral: 50)
                        .available(when: value.luminance > 0)
                    DevelopSlider("Contrast", value: $value.lumaContrast, range: 0...100)
                        .available(when: value.luminance > 0)
                }
            }.adjustmentGroup("Luminance Noise Reduction")
            // On a RAW, zero is itself an edit. Keep the slider available to undo it.
            if noise || photo.isRaw || (lib.active?.edits.finishing?.chroma ?? 0) != 0 {
                VStack(spacing: 0) {
                    amount("Colour", \.chroma)
                    if noise {
                        DevelopSlider("Detail", value: $value.chromaDetail, range: 0...100, neutral: 50)
                            .available(when: value.chroma > 0)
                        DevelopSlider("Smoothness", value: $value.smoothness, range: 0...100, neutral: 50)
                            .available(when: value.chroma > 0)
                    }
                }.padding(.top, noise ? 6 : 0).adjustmentGroup("Colour Noise Reduction")
            }
        }
    }

    /// Noise that is cleaned on the sensor's samples has one amount and nothing to tune.
    /// A photo that is still opening shows only what every photo has. Without its original
    /// nobody knows, and a RAF or ProRAW would lose two values it uses.
    private var filtered: Bool {
        guard photo.isRaw, photo.format != "RAF" else { return true }
        return lib.engineFrame(photo).map { !$0.cleans } ?? lib.originalOffline
    }

    /// One amount in sight. The fine points open below it.
    private func group(_ title: String, open: Binding<Bool>, @ViewBuilder amount: () -> some View,
                       @ViewBuilder more: () -> some View) -> some View {
        VStack(spacing: 0) {
            Button { open.wrappedValue.toggle() } label: { subtitle(title, open: open.wrappedValue) }
                .help(open.wrappedValue ? "Show only the amount" : "Show all \(title.lowercased()) settings")
                .accessibilityValue(open.wrappedValue ? "Expanded" : "Collapsed")
            amount()
            if open.wrappedValue { more() }
        }
    }
}

@MainActor private func subtitle(_ title: String, open: Bool) -> some View {
    HStack(alignment: .lastTextBaseline, spacing: 0) {
        PanelTitle(title).lineLimit(1).allowsTightening(true)
        DisclosureMark(open: open)
    }.contentShape(Rectangle())
}

struct LensPanel: View {
    @Binding var value: FinishingEdits
    let photo: Photo
    let originalRevision: Int
    @ViewState private var manual = false
    @ViewState private var read: (url: URL, corrections: LensCorrections)?

    private struct Source: Equatable {
        let url: URL
        let revision: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TabRow(items: [false, true], selection: $manual) { $0 ? "Manual" : "Profile" }
            if manual {
                PanelTitle("Distortion")
                DevelopSlider("Amount", value: $value.distortion).adjustmentGroup("Lens Distortion")
                PanelRule(soft: true).padding(.top, 5)
                PanelTitle("Vignetting")
                DevelopSlider("Amount", value: $value.lensAmount).adjustmentGroup("Lens Vignetting")
                DevelopSlider("Midpoint", value: $value.lensMidpoint, range: 0...100, neutral: 50)
                    .available(when: value.lensAmount != 0)
            } else {
                // The previous photo's text only keeps its place until this photo has been read.
                Label(read?.corrections.summary(for: photo.edits.profile) ?? " ", systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true).padding(.vertical, 9)
                    .opacity(read?.url == photo.url ? 1 : 0)
                    .accessibilityHidden(read?.url != photo.url)
            }
        }
        .task(id: Source(url: photo.url, revision: originalRevision)) {
            let result = await Self.read(photo.url)
            if !Task.isCancelled { read = (photo.url, result) }
        }
    }

    // A network drive can stall. Never read the original on the main thread, and stop when the photo changes.
    @concurrent private static func read(_ url: URL) async -> LensCorrections { LensCorrections(url) }
}

struct TransformPanel: View {
    @Binding var value: FinishingEdits
    let lib: Library
    let photo: Photo
    @ViewState private var finding = false
    @ViewState private var message = ""

    private var saved: String {
        var parts = [String]()
        if value.perspective?.source == .lightroom { parts.append("Upright") }
        if value.rotation != 0 { parts.append(String(format: "Rotate %.1f°", value.rotation)) }
        if value.aspect != 0 { parts.append(String(format: "Aspect %.0f", value.aspect)) }
        if value.scale != 100 { parts.append(String(format: "Scale %.0f%%", value.scale)) }
        if value.offsetX != 0 || value.offsetY != 0 {
            parts.append(String(format: "Offset %.1f, %.1f", value.offsetX, value.offsetY))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button(finding ? "Finding…" : "Auto") { finding = true }
                    .buttonStyle(StudioButtonStyle(active: value.perspective?.source == .auto))
                Button("Guides…") { lib.sheet = .perspective }
                    .buttonStyle(StudioButtonStyle(active: value.perspective?.source == .guides))
                Spacer()
                if withoutPanel("Transform", photo.edits) != photo.edits {
                    Button("Reset") {
                        var updated = photo.edits
                        updated.reset([.transform, .rotation])
                        if !photo.isRaw, updated.finishing == FinishingEdits() { updated.finishing = nil }
                        lib.commit(photo, updated)
                    }.buttonStyle(StudioButtonStyle())
                }
            }.disabled(finding).padding(.vertical, 6)
            if !message.isEmpty { Text(message).foregroundStyle(Color.ink) }
            if !saved.isEmpty { Text(saved).captionInk() }
            DevelopSlider("Vertical", value: $value.vertical)
            DevelopSlider("Horizontal", value: $value.horizontal)
        }
        .onChange(of: photo.edits) { message = "" }
        .task(id: finding) {
            guard finding else { return }
            defer { finding = false }
            message = ""
            do {
                let selection = lib.selected
                let result = try await lib.viewer.autoPerspective(photo)
                guard !Task.isCancelled, !lib.presenting, lib.draft == nil, lib.selected == selection,
                      lib.active?.id == photo.id, lib.active?.edits == photo.edits else { return }
                guard let result else { message = "No clear lines found. Try Guides."; return }
                lib.applyPerspective(result, to: photo)
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }
}

extension Edits {
    // Commit Type and the first visible amount as a single change.
    var grainType: GrainType {
        get { finishing?.grainType ?? .standard }
        set {
            var finish = finishing ?? FinishingEdits()
            finish.grainType = newValue
            if newValue != .standard && finish.grain == 0 { finish.grain = 25 }
            finishing = finish
        }
    }
}

struct GrainPanel: View {
    let lib: Library
    @Binding var type: GrainType
    @Binding var value: FinishingEdits

    var body: some View {
        VStack(spacing: 0) {
            let edited = type != .standard
            HStack(spacing: 7) {
                Text("Type").foregroundStyle(edited ? Color.active : .restInk)
                    .frame(width: Style.axis - 7, alignment: .trailing).contentShape(Rectangle())
                    .onTapGesture(count: 2) { type = .standard }
                    .help("Double-click to return to Standard.\nNight Colour stays neutral in Monochrome.")
                StudioPicker("Grain type", selection: $type, options: GrainType.allCases,
                             photo: lib.current, inline: .leading, edited: edited, hover: { lib.hover(.grain($0), inside: $1) }) { $0.rawValue }
            }.frame(height: 24)
            DevelopSlider("Amount", value: $value.grain, range: 0...100)
            DevelopSlider("Size", value: $value.size, range: 0...100, neutral: 25)
                .available(when: value.grain > 0)
            DevelopSlider("Roughness", value: $value.roughness, range: 0...100, neutral: 50)
                .available(when: value.grain > 0)
        }
    }
}

struct EffectsPanel: View {
    @Binding var value: FinishingEdits

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelTitle("Post-Crop Vignetting")
            VStack(spacing: 0) {
                DevelopSlider("Amount", value: $value.amount)
                DevelopSlider("Midpoint", value: $value.midpoint, range: 0...100, neutral: 50)
                    .available(when: value.amount != 0)
                DevelopSlider("Roundness", value: $value.roundness)
                    .available(when: value.amount != 0)
                DevelopSlider("Feather", value: $value.feather, range: 0...100, neutral: 50)
                    .available(when: value.amount != 0)
                DevelopSlider("Highlights", value: $value.highlights, range: 0...100)
                    .available(when: value.amount < 0)
            }.adjustmentGroup("Post-Crop Vignetting")
        }
    }
}

private extension View {
    func available(when enabled: Bool) -> some View {
        disabled(!enabled)
    }
}
