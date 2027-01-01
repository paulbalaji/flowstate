import Grain
import SwiftUI

struct SettingsPicker: View {
    @Environment(\.workspaceAppearance) private var appearance
    let lib: Library
    let syncing: Bool
    @ViewState var groups: Set<EditGroup>

    @ViewState var presetName = ""
    @ViewState var folder = ""
    @ViewState private var conflict: Preset?
    private var renaming: Bool { lib.sheet == .renamePreset }
    private var saving: Bool { lib.sheet == .savePreset || renaming }
    private var action: String {
        if renaming { return "Rename or Move" }
        if saving { return lib.editingPreset == nil ? "Save" : "Update" }
        return syncing ? "Sync" : "Copy"
    }

    @ViewState private var subsets = SettingsSubsets()
    @ViewState private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if renaming {
                Text("Rename or Move Preset").font(.system(size: Style.title, weight: .medium)).padding(Style.margin)
            } else {
                header
            }
            if saving { presetFields.disabled(conflict != nil) }
            Hairline()
            if !renaming {
                settings.disabled(lib.subsetAction != nil || conflict != nil)
                if saving, let source = lib.sheetSource {
                    let omitted = source.modifiedGroups.subtracting(groups)
                    // Heal belongs to the original, so no preset can hold it.
                    let addable = omitted.subtracting([.heal])
                    HStack {
                        if !omitted.isEmpty {
                            let names = EditGroup.allCases.filter(omitted.contains).map(\.title).joined(separator: ", ")
                            Text(names + " changed but not included").lineLimit(1).truncationMode(.middle).help(names)
                            Spacer()
                            if !addable.isEmpty {
                                Button(addable.count == 1 ? "Include" : "Include changes") { groups.formUnion(addable) }
                                    .disabled(conflict != nil)
                            }
                        } else if !source.modifiedGroups.isEmpty {
                            Text("All changes included").foregroundStyle(appearance.caption)
                        }
                    }
                    .padding(.horizontal, Style.margin).frame(height: 28)
                }
                if syncing, let source = lib.sheetSource {
                    let pending = lib.sheetPendingBalance
                    let skipped = lib.sheetSelection.filter {
                        $0.id != source.id && (source.pendingBalance || pending.contains($0.id) || $0.isRaw != source.isRaw)
                    }
                    if !skipped.isEmpty {
                        // Keeps its line without the tick, or Check all and Check none would move away from the pointer.
                        Text("White Balance will skip \(PhotoCount(skipped).label).").foregroundStyle(appearance.caption)
                            .padding(.horizontal, Style.margin).frame(height: 28).opacity(groups.contains(.whiteBalance) ? 1 : 0)
                    }
                }
                Hairline()
            }
            footer
        }
        .buttonStyle(StudioButtonStyle()).toggleStyle(StudioToggleStyle())
        .dialogue(renaming ? .form : .table, inset: 0)
        // Ticks nobody has changed yet follow an edit that lands behind the dialogue.
        .onChange(of: lib.startingGroups) { old, new in if groups == old { groups = new } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if let source = lib.sheetSource {
                    FrameView(engine: lib.viewer, photo: source, edge: 640, originalRevision: lib.revision(for: source))
                        .frame(width: 72, height: 48).photoWell()
                        .clipShape(RoundedRectangle(cornerRadius: appearance.thumbnailRadius))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(saving ? "\(action) Preset" : syncing ? "Sync Settings" : "Copy Settings")
                            .font(.system(size: Style.title, weight: .medium))
                        Text(source.name).font(.fileName(Style.body)).truncationMode(.middle).foregroundStyle(appearance.caption)
                    }
                }
                Spacer(minLength: 8)
                if syncing {
                    let count = PhotoCount(lib.sheetSelection.filter { $0.id != lib.sheetSource?.id })
                    Text("To " + count.label)
                        .fixedSize().foregroundStyle(Color.ink)
                }
                if !saving { subsetMenu.disabled(lib.subsetAction != nil) }
            }
            .lineLimit(1).padding(.horizontal, Style.margin).padding(.vertical, 9)
        }
    }

    private var presetFields: some View {
        let folders = Set(lib.personal.presets.map(\.group)).union(["My Presets"]).sorted()
        return HStack(spacing: 8) {
            Text("Name")
            StudioField("Preset name", text: $presetName, request: lib.sheetField)
            Text("Folder").padding(.leading, 8)
            StudioField("New folder", text: $folder).accessibilityLabel("Preset folder")
            Menu {
                ForEach(folders, id: \.self) { title in
                    Button(title) { folder = title }
                }
            } label: { Image(systemName: "folder") }
                .fixedSize().accessibilityLabel("Choose preset folder").help("Choose a folder or type a new name")
        }
        .padding(.horizontal, Style.margin).padding(.bottom, Style.margin)
    }

    private var settings: some View {
        HStack(alignment: .top, spacing: 0) {
            column {
                field(.profile)
                section("Basic", [.whiteBalance, .exposure, .contrast, .highlights, .shadows,
                                  .whites, .blacks, .texture, .clarity, .dehaze, .vibrance, .saturation])
            }
            column {
                section("Curve", [.parametricCurve, .pointCurve])
                field(.mixer)
                field(.grayMixer)
                field(.grading)
                field(.glow)
                field(.grain)
                field(.calibration)
                section("Detail", [.sharpening, .luminanceNoise, .colorNoise])
            }
            column {
                section("Lens Corrections", [.distortion, .lensVignette])
                field(.transform)
                field(.rotation)
                field(.vignette)
                field(.crop)
                if !saving { field(.heal) }
                field(.masks)
                if groups.contains(.masks) || groups.contains(.heal) { Text("Adds to existing masks and repairs").foregroundStyle(.secondary) }
            }
        }
        .padding(.vertical, 5)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if let conflict {
                Text("Replace “\(conflict.name)” in “\(conflict.group)”?").lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Cancel") { self.conflict = nil }.keyboardShortcut(.cancelAction)
                Button("Replace", role: .destructive) { save(replacing: conflict) }
            } else {
                switch lib.subsetAction {
                case .name(let original):
                    nameEditor(original)
                case .delete(let title):
                    Text("Delete subset “\(title)”?").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Cancel") { lib.cancelPresentation() }.keyboardShortcut(.cancelAction)
                    Button("Delete", role: .destructive) {
                        subsets.delete(title)
                        lib.subsetAction = nil
                    }
                case nil:
                    if !renaming { selectionButtons }
                    Spacer(minLength: 8)
                    Button("Cancel") { lib.cancelPresentation() }.keyboardShortcut(.cancelAction)
                    Button(action) {
                        if saving { save(replacing: nil) }
                        else { lib.confirmSettings(groups) }
                    }
                    .buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                    .disabled(!renaming && groups.isEmpty || saving &&
                              (presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                               folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
        }
        .padding(.horizontal, Style.margin).padding(.vertical, saving && !renaming ? 7 : Style.margin)
    }

    @ViewBuilder private var selectionButtons: some View {
        Button("Check all") { groups = Set(EditGroup.allCases).subtracting(saving ? [.heal] : []) }
        Button("Check none") { groups.removeAll() }
        Button("Modified") { groups = lib.sheetSource?.copyGroups ?? [] }
            .help("Select changed settings except Crop & Rotation, Heal and Masks")
        if saving {
            Button("Default") { groups = lib.sheetSource?.presetGroups ?? [] }
                .help("Changed settings except White Balance, Exposure, rotation, crop, Heal and Masks")
        }
    }

    private func save(replacing: Preset?) {
        conflict = lib.savePreset(name: presetName, folder: folder, groups: groups, replacing: replacing)
    }

    private var subsetMenu: some View {
        let names = subsets.names
        return Menu {
            ForEach(names, id: \.self) { title in
                let saved = subsets.groups(named: title)
                Button(title) { groups = saved }.disabled(saved.isEmpty)
            }
            Divider()
            Button("Save Checked Settings…") { editName(nil) }.disabled(groups.isEmpty)
            if !names.isEmpty {
                Menu("Rename") {
                    ForEach(names, id: \.self) { title in
                        Button(title) { editName(title) }
                    }
                }
                Menu("Delete") {
                    ForEach(names, id: \.self) { title in
                        Button(title) { lib.subsetAction = .delete(title) }
                    }
                }
            }
        }
        label: {
            HStack(spacing: 5) {
                Text("Subsets")
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(appearance.caption)
            }
        }
        .fixedSize().focusEffectDisabled(false)
    }

    private func editName(_ original: String?) {
        name = original ?? ""
        lib.subsetAction = .name(original: original)
    }

    @ViewBuilder private func nameEditor(_ original: String?) -> some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let duplicate = subsets.duplicate(trimmed, excluding: original)
        Text("Subset name")
        StudioField("Subset name", text: $name, request: lib.sheetField)
        if duplicate { Text("Name already in use").foregroundStyle(Color.warning) }
        Button("Cancel") { lib.cancelPresentation() }.keyboardShortcut(.cancelAction)
        Button(original == nil ? "Save" : "Rename") {
            if let original { subsets.rename(original, to: trimmed) }
            else { subsets.save(groups, as: trimmed) }
            lib.subsetAction = nil
        }
        .buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
        .disabled(trimmed.isEmpty || duplicate || trimmed == original)
    }

    private func column<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5, content: content)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, Style.margin)
    }

    private func section(_ title: String, _ fields: [EditGroup]) -> some View {
        let all = groups.isSuperset(of: fields)
        return VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: Binding(get: { all }, set: { on in
                if on { groups.formUnion(fields) } else { groups.subtract(fields) }
            })) {
                Text(title).fontWeight(.medium)
                    .frame(maxWidth: .infinity, alignment: .leading).frame(height: 18)
            }
            .toggleStyle(StudioToggleStyle(mixed: !all && !groups.isDisjoint(with: fields)))
            ForEach(fields, id: \.self) { group in
                field(group).padding(.leading, 20)
            }
        }
    }

    private func field(_ group: EditGroup) -> some View {
        Toggle(isOn: Binding(get: { groups.contains(group) }, set: { on in
            if on { groups.insert(group) } else { groups.remove(group) }
        })) {
            Text(group.title).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 18)
        }
    }
}
