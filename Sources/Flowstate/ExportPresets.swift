import SwiftUI
import Grain

struct ExportPresets: View {
    let lib: Library
    let settings: ExportOptions?
    let defaults: ExportOptions
    @Binding var selected: String?
    let apply: (ExportOptions) -> Void
    @AppStorage("exportPresets") private var stored = Data("[]".utf8)
    @ViewState private var name = ""
    @ViewState private var problem: String?

    enum Action: String { case save = "Save", rename = "Rename", delete = "Delete" }

    var body: some View {
        VStack(alignment: .leading, spacing: Style.groupGap) {
            if let presets = try? ExportPreset.load(stored) {
                let current = presets.first { $0.name == selected }
                HStack {
                    StudioPicker("Export preset", selection: Binding(get: { selected }, set: { key in
                        selected = key
                        apply(presets.first { $0.name == key }?.settings ?? defaults)
                        lib.exportPresetAction = nil
                        problem = nil
                    }), options: [nil] + presets.map { Optional($0.name) }) { key in
                        guard let key else {
                            return selected == nil && settings != defaults ? "Custom settings" : "Default settings"
                        }
                        return key == current?.name && settings != current?.settings ? key + " (edited)" : key
                    }
                    if lib.exportPresetAction == nil { Button("Save as…") { name = ""; lib.exportPresetAction = .save }.disabled(settings == nil) }
                }
                HStack {
                    if let editing = lib.exportPresetAction {
                        if editing != .delete {
                            StudioField("Preset name", text: $name, request: lib.sheetField) { save(presets, editing) }
                        }
                        Button(editing.rawValue) { save(presets, editing) }
                            .disabled(editing != .delete && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Cancel") { lib.exportPresetAction = nil; problem = nil }
                    } else {
                        if let current {
                            Button("Update") { save(presets, nil) }.disabled(settings == nil || settings == current.settings)
                            Button("Rename…") { name = current.name; lib.exportPresetAction = .rename }
                            Button("Delete…") { lib.exportPresetAction = .delete }
                        }
                    }
                }
                if lib.exportPresetAction == .delete { Text("Delete this preset? Your current settings will stay in place.") }
                if let problem { Text(problem).foregroundStyle(Color.active) }
            } else {
                Text("Could not read the saved export presets.")
            }
        }
        .onChange(of: lib.exportPresetAction) { problem = nil }
    }

    private func save(_ presets: [ExportPreset], _ action: Action?) {
        do {
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if (action == .save || action == .rename) && title.isEmpty { return }
            let target = action == .delete ? nil : (action == nil ? selected : title)
            let updated = try ExportPreset.change(presets, original: action == .save ? nil : selected,
                                                  name: target, settings: action == .save || action == nil ? settings : nil)
            stored = try JSONEncoder().encode(updated)
            selected = target
            lib.exportPresetAction = nil
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}
