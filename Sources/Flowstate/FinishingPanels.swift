import SwiftUI
import Grain

struct DetailPanel: View {
    @Binding var value: FinishingEdits
    let lib: Library
    let photo: Photo
    @AppStorage("inspector.sharpening") private var sharpening = false
    @AppStorage("inspector.noise") private var noise = false

    func amount(_ control: EditControl, _ key: WritableKeyPath<FinishingEdits, Double>, colors: [Color] = []) -> DevelopSlider {
        DevelopSlider(control, value: $value[dynamicMember: key], neutral: control.slider(for: photo).start, colors: colors)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            group("Sharpening", open: $sharpening) {
                amount(.sharpen, \.sharpen,
                       colors: [Color(white: 0.45), Color(white: 0.5), Color(red: 0.70, green: 0.34, blue: 0.32)])
            } more: {
                DevelopSlider(.radius, value: $value.radius)
                    .available(when: value.sharpen > 0)
                DevelopSlider(.sharpenDetail, value: $value.detail)
                    .available(when: value.sharpen > 0)
                DevelopSlider(.edgeMask, value: $value.masking)
                    .available(when: value.sharpen > 0)
            }.adjustmentGroup("Sharpening")
            group("Noise Reduction", open: $noise) {
                amount(.luminanceNoise, \.luminance)
            } more: {
                if filtered {
                    DevelopSlider(.lumaDetail, value: $value.lumaDetail)
                        .available(when: value.luminance > 0)
                    DevelopSlider(.lumaContrast, value: $value.lumaContrast)
                        .available(when: value.luminance > 0)
                }
            }.adjustmentGroup("Luminance Noise Reduction")
            // On a RAW, zero is itself an edit. Keep the slider available to undo it.
            if noise || photo.isRaw || (lib.active?.edits.finishing?.chroma ?? 0) != 0 {
                VStack(spacing: 0) {
                    amount(.colourNoise, \.chroma)
                    if noise {
                        DevelopSlider(.chromaDetail, value: $value.chromaDetail)
                            .available(when: value.chroma > 0)
                        DevelopSlider(.chromaSmoothness, value: $value.smoothness)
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
                DevelopSlider(.distortion, value: $value.distortion).adjustmentGroup("Lens Distortion")
                PanelRule(soft: true).padding(.top, 5)
                PanelTitle("Vignetting")
                DevelopSlider(.lensVignette, value: $value.lensAmount).adjustmentGroup("Lens Vignetting")
                DevelopSlider(.lensMidpoint, value: $value.lensMidpoint)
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
            DevelopSlider(.vertical, value: $value.vertical)
            DevelopSlider(.horizontal, value: $value.horizontal)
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
            DevelopSlider(.grain, value: $value.grain)
            DevelopSlider(.grainSize, value: $value.size)
                .available(when: value.grain > 0)
            DevelopSlider(.grainRoughness, value: $value.roughness)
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
                DevelopSlider(.vignette, value: $value.amount)
                DevelopSlider(.vignetteMidpoint, value: $value.midpoint)
                    .available(when: value.amount != 0)
                DevelopSlider(.vignetteRoundness, value: $value.roundness)
                    .available(when: value.amount != 0)
                DevelopSlider(.vignetteFeather, value: $value.feather)
                    .available(when: value.amount != 0)
                DevelopSlider(.vignetteHighlights, value: $value.highlights)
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
