import SwiftUI
import Grain

struct ExportPresets: View {
    let settings: ExportOptions?
    @Binding var managing: Bool
    let apply: (ExportOptions) -> Void
    @AppStorage("exportPresets") private var stored = Data("[]".utf8)
    @ViewState private var selected: String?
    @ViewState private var editing: Action?
    @ViewState private var name = ""
    @ViewState private var problem: String?

    private enum Action: String { case save = "Save", rename = "Rename", delete = "Delete" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let presets = try? JSONDecoder().decode([ExportPreset].self, from: stored) {
                let current = presets.first { $0.name == selected }
                HStack {
                    Text("Preset").foregroundStyle(.secondary)
                    StudioPicker("Export preset", selection: Binding(get: { selected }, set: { key in
                        selected = key
                        apply(presets.first { $0.name == key }?.settings ?? ExportOptions())
                        editing = nil
                        problem = nil
                    }), options: [nil] + presets.map { Optional($0.name) }) { key in
                        guard let key else {
                            return selected == nil && settings != ExportOptions() ? "Custom settings" : "Default settings"
                        }
                        return key == current?.name && settings != current?.settings ? key + " (edited)" : key
                    }
                    if let editing {
                        if editing != .delete {
                            TextField("Preset name", text: $name).accessibilityLabel("Preset name")
                                .onSubmit { save(presets, editing) }.submitScope()
                        }
                        Button(editing.rawValue) { save(presets, editing) }
                            .disabled(editing != .delete && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Cancel") { self.editing = nil; problem = nil }
                    } else {
                        Button("Save as…") { name = ""; editing = .save }.disabled(settings == nil)
                        if let current {
                            Button("Update") { save(presets, nil) }.disabled(settings == nil || settings == current.settings)
                            Button("Rename…") { name = current.name; editing = .rename }
                            Button("Delete…") { editing = .delete }
                        }
                    }
                }
                if editing == .delete { Text("Delete this preset? Your current settings will stay in place.") }
                if let problem { Text(problem).foregroundStyle(Color.selectionInk) }
            } else {
                Text("Could not read the saved export presets.")
            }
        }
        .onChange(of: editing) { managing = editing != nil }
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
            editing = nil
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}
