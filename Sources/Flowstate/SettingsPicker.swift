import Grain
import SwiftUI

struct SettingsPicker: View {
    let lib: Library
    let syncing: Bool
    @ViewState var groups: Set<EditGroup>

    @ViewState private var subsets = SettingsSubsets()
    @ViewState private var name = ""
    @FocusState private var editingName: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                if let source = lib.sheetSource {
                    FrameView(engine: lib.viewer, photo: source, edge: 640, originalRevision: lib.revision(for: source))
                        .frame(width: 72, height: 48).background(Color.well)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(syncing ? "Sync settings" : "Copy settings")
                            .font(.system(size: Style.title, weight: .medium))
                        Text(source.name).font(.fileName(Style.body)).truncationMode(.middle).foregroundStyle(Color.quietInk)
                    }
                }
                Spacer(minLength: 8)
                if syncing {
                    let count = lib.sheetSelection.count - 1
                    Text(count == 1 ? "To 1 other photo" : "To \(count) other photos")
                        .fixedSize().foregroundStyle(Color.ink)
                }
                subsetMenu.disabled(lib.subsetAction != nil)
            }
            .lineLimit(1).padding(.horizontal, Style.margin).padding(.vertical, 9)
            if syncing, groups.contains(.whiteBalance), let source = lib.sheetSource {
                let skipped = lib.sheetSelection.filter {
                    $0.id != source.id && (source.pendingBalance || $0.pendingBalance || $0.isRaw != source.isRaw)
                }.count
                if skipped > 0 {
                    Text("White Balance will skip \(photoCountLabel(skipped)).")
                        .foregroundStyle(.secondary).padding(.bottom, 8)
                }
            }
            Hairline()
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
                    field(.grain)
                    field(.calibration)
                    section("Detail", [.sharpening, .luminanceNoise, .colorNoise])
                }
                column {
                    section("Lens Corrections", [.distortion, .lensVignette])
                    field(.transform)
                    field(.vignette)
                    field(.crop)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .disabled(lib.subsetAction != nil)
            .padding(.vertical, 14).background(Color.panel)
            Hairline()
            HStack(spacing: 6) {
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
                    Button("Check all") { groups = Set(EditGroup.allCases) }
                    Button("Check none") { groups.removeAll() }
                    Button("Modified") { groups = lib.sheetSource?.edits.modifiedGroups ?? [] }
                        .help("Select only settings that differ from the original defaults")
                    Button("Default") { groups = EditGroup.standard }
                        .help("Exclude lens corrections, transform, crop and rotation")
                    Spacer(minLength: 8)
                    Button("Cancel") { lib.cancelPresentation() }.keyboardShortcut(.cancelAction)
                    Button(syncing ? "Sync" : "Copy") { lib.confirmSettings(groups) }
                        .buttonStyle(StudioButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                        .disabled(groups.isEmpty)
                }
            }.padding(Style.margin)
        }
        .font(.system(size: 12)).buttonStyle(StudioButtonStyle())
        .toggleStyle(StudioToggleStyle()).frame(width: 676)
        .dialogueSurface()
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
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Color.quietInk)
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
        StudioField("Subset name", text: $name)
            .focused($editingName)
            .onAppear { editingName = true }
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
        VStack(alignment: .leading, spacing: 7, content: content)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, Style.margin)
    }

    private func section(_ title: String, _ fields: [EditGroup]) -> some View {
        let all = groups.isSuperset(of: fields)
        return VStack(alignment: .leading, spacing: 0) {
            Toggle(isOn: Binding(get: { all }, set: { on in
                if on { groups.formUnion(fields) } else { groups.subtract(fields) }
            })) {
                Text(title).fontWeight(.medium).frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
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
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
        }
    }
}
