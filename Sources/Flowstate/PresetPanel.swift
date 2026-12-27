import SwiftUI
import Grain
import UniformTypeIdentifiers

struct PresetPanel: View {
    let lib: Library
    @ViewState private var chosen: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                SectionTitle("Presets")
                Spacer()
                Button { lib.loadPresets() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Rescan preset locations")
                Button { choose() } label: { Image(systemName: "plus") }.help("Add XMP or Lightroom template files, or a catalogue preset folder")
            }.buttonStyle(.plain).disabled(lib.scanning)
            if !lib.presets.isEmpty {
                let grouped = Dictionary(grouping: lib.presets, by: \.name)
                let labels = Dictionary(uniqueKeysWithValues: lib.presets.map { preset in
                    let duplicate = (grouped[preset.name]?.count ?? 0) > 1
                    let parent = preset.id.deletingLastPathComponent().lastPathComponent
                    return (preset.id, duplicate ? "\(preset.name) · \(parent)/\(preset.id.lastPathComponent)" : preset.name)
                })
                StudioPicker("Preset", selection: $chosen, options: [nil] + lib.presets.map { Optional($0.id) }) { url in
                    url.flatMap { labels[$0] } ?? "Choose preset…"
                }
                .onChange(of: lib.presets.map(\.id)) {
                    if let chosen, labels[chosen] == nil { self.chosen = nil }
                }
                if let preset = lib.presets.first(where: { $0.id == chosen }) {
                    let skipped = Set(preset.unsupported.map {
                        if ["WhiteBalance", "Temperature", "Tint"].contains($0) { return "White balance" }
                        return ["Look", "ProfileName", "CameraProfile", "CameraProfileDigest"].contains($0) ? "Profile" : $0 == "LensProfileEnable" ? "Lens profile" : $0
                    })
                    if let adapted = preset.adaptedProfile {
                        Text("Adapted · " + adapted).foregroundStyle(Color.selectionInk).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !skipped.isEmpty {
                        Text("Skipped · " + skipped.sorted().joined(separator: ", "))
                            .foregroundStyle(Color.selectionInk).textSelection(.enabled)
                    }
                    if preset.automaticWhiteBalance {
                        Text("This preset asks for automatic white balance. Press ⇧⌘U to set it for this photo.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button("Apply to \(lib.selected.count) selected") {
                        lib.draft = nil
                        lib.before = false
                        lib.change { preset.apply(to: &$0) }
                    }.disabled(preset.supported.isEmpty || lib.current == nil)
                    let applied = preset.supported.filter {
                        preset.adaptedControls[$0] == nil && ($0 != "ConvertToGrayscale" || preset.adaptedProfile == nil)
                    }
                    if !applied.isEmpty {
                        Text("Settings · " + applied.joined(separator: ", ")).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(lib.scanning ? "Reading presets…" : "No develop presets found").foregroundStyle(.secondary)
            }
            if !lib.presetFailures.isEmpty {
                Button("\(lib.presetFailures.count) failed to load") { lib.error = lib.presetFailures.prefix(8).joined(separator: "\n") }
            }
        }.font(.system(size: 11)).buttonStyle(StudioButtonStyle())
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.title = "Choose develop presets or a catalogue preset folder"
        panel.canChooseFiles = true
        panel.allowedContentTypes = Preset.extensions.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK { lib.loadPresets(adding: panel.urls) }
    }
}
