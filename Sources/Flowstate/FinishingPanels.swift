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
                        FrameView(engine: lib.viewer, photo: photo, edge: 2048, originalRevision: lib.revision(for: photo))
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
                DevelopSlider("Masking", value: $value.masking, range: 0...100)
                    .available(when: value.sharpen > 0)
            }.adjustmentGroup("Sharpening")
            group("Noise Reduction", open: $noise) {
                amount("Amount", \.luminance)
            } more: {
                DevelopSlider("Detail", value: $value.lumaDetail, range: 0...100, neutral: 50)
                    .available(when: value.luminance > 0)
                DevelopSlider("Contrast", value: $value.lumaContrast, range: 0...100)
                    .available(when: value.luminance > 0)
            }.adjustmentGroup("Luminance Noise Reduction")
            // Colour noise in use never hides behind a closed heading.
            if noise || (lib.active?.edits.finishing?.chroma ?? 0) != 0 {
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
    @ViewState private var corrections: LensCorrections?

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
                Label(corrections?.summary(for: photo.edits.profile) ?? " ", systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true).padding(.vertical, 9)
            }
        }
        .task(id: Source(url: photo.url, revision: originalRevision)) {
            let url = photo.url
            // A network drive can stall. Never read the original on the main thread.
            let result = await Task.detached { LensCorrections(url) }.value
            if !Task.isCancelled { corrections = result }
        }
    }
}

struct TransformPanel: View {
    @Binding var value: FinishingEdits

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DevelopSlider("Vertical", value: $value.vertical)
            DevelopSlider("Horizontal", value: $value.horizontal)
            DevelopSlider("Rotate", value: $value.rotation, range: -10...10, digits: 1, unit: "degrees")
            DevelopSlider("Aspect", value: $value.aspect)
            DevelopSlider("Scale", value: $value.scale, range: 50...150, neutral: 100, unit: "%")
            DevelopSlider("X Offset", value: $value.offsetX, digits: 1)
            DevelopSlider("Y Offset", value: $value.offsetY, digits: 1)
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
            finishing = finish == FinishingEdits() ? nil : finish
        }
    }
}

private extension GrainType {
    var title: String {
        switch self {
        case .standard: "Standard"
        case .speckled: "Speckled"
        case .coarse: "Coarse"
        case .softColour: "Soft Colour"
        case .nightColour: "Night Colour"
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
                    .help("Double-click to return to Standard.\nSoft Colour and Night Colour stay neutral in Monochrome.")
                StudioPicker("Grain type", selection: $type, options: GrainType.allCases,
                             inline: .leading, edited: edited, hover: { lib.hover(.grain($0), inside: $1) }) { $0.title }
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
