import Grain
import GrainZig
import SwiftUI
import UniformTypeIdentifiers

private struct PresetFocus: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    var presetRow: Bool? {
        get { self[PresetFocus.self] }
        set { self[PresetFocus.self] = newValue }
    }
}

/// Presets in their folders. A click applies one like any other edit, and Undo takes it back.
/// The arrow in front of a preset opens what it changes, adapts and skips, before or after using it.
struct PresetPanel: View {
    let lib: Library
    let scroll: ScrollViewProxy
    var session: PresetTrial?
    @FocusState private var focused: URL?
    @Environment(\.focusPhoto) private var focusPhoto
    @ViewState private var opened = Set<String>()
    @ViewState private var folded = Set<String>()
    @ViewState private var explained = Set<URL>()
    /// The row above the presets in Try, for the keyboard.
    private static let current = URL(filePath: "/Current")

    var body: some View {
        let empty = lib.personal.presets.isEmpty && lib.presets.isEmpty
        let failures = lib.personal.failures + lib.presetFailures
        let note = lib.active?.classicNote
        SidebarGroup("Presets", empty: empty && failures.isEmpty && note == nil) {
            LazyVStack(spacing: 0) {
                // A click must never change more photos than people expect.
                if let session {
                    SidebarRow(title: "Current", ringed: focused == Self.current, selected: session.pinned == nil) { lib.pinPreset(nil) }
                        .id(Self.current)
                        .focusable().focusEffectDisabled()
                        .focused($focused, equals: Self.current)
                        .focusedValue(\.presetRow, true)
                        .onKeyPress(keys: [.upArrow, .downArrow, .return]) { key in
                            switch key.key {
                            case .return: lib.pinPreset(nil)
                            case .downArrow: move(from: Self.current, by: 1)
                            default: break
                            }
                            return .handled
                        }
                    Text("Click a preset to keep it in view. Click a photo to leave it out.")
                        .font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                        .padding(.leading, Style.indent).padding(.vertical, 6)
                } else if lib.selected.count > 1, !empty {
                    Text(lib.autoSync ? "Applies to the selection" : "Applies to this photo only")
                        .lineLimit(1).font(.system(size: Style.body)).foregroundStyle(Color.quietInk)
                        .padding(.leading, Style.indent).frame(maxWidth: .infinity, alignment: .leading).frame(height: Style.row)
                }
                if let note, session == nil {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Lightroom import").font(.system(size: Style.body, weight: .medium))
                        PresetEffect(effect: note)
                    }
                    .padding(.leading, Style.indent).padding(.vertical, 6)
                }
                foldersView(lib.personal.presets, personal: true)
                if !lib.personal.presets.isEmpty && !lib.presets.isEmpty {
                    Text("Lightroom").font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                        .padding(.leading, Style.indent).frame(maxWidth: .infinity, alignment: .leading).frame(height: Style.row)
                }
                foldersView(lib.presets, personal: false)
                if !failures.isEmpty {
                    SidebarRow(title: "Some presets could not be read", symbol: "exclamationmark.triangle", tint: .warning) {
                        lib.error = failures.prefix(8).joined(separator: "\n")
                    }
                }
            }
        } actions: { _ in
            if session == nil {
                HeadingMenu(title: "Save or add presets", shown: true) { close in
                    Button("Save Preset…") { close(); lib.beginPreset() }.disabled(lib.current == nil || lib.draft != nil)
                    Button("Add Presets…") { close(); lib.choosePresets() }.disabled(lib.scanning)
                    Button("Read Presets Again") { close(); lib.loadPresets() }.disabled(lib.scanning)
                }
            }
        }
        .onAppear {
            guard let session else { return }
            let row = session.pinned?.id ?? Self.current
            if let preset = session.pinned { opened.insert(preset.group) }
            focused = row
            if session.pinned != nil { scroll.scrollTo(row) }
            // Before macOS 27 the photo gives up the keyboard in this same update, and then nobody has it.
            DispatchQueue.main.async { if focused == nil { focused = row } }
        }
        .onChange(of: lib.current) { focused = nil }
        .onChange(of: lib.active?.digest) { focused = nil }
        // The arrow keys go on from the preset that was clicked.
        .onChange(of: session?.pinned?.id) { _, id in if let id { focused = id } }
        .onChange(of: focused) { if focused == nil { lib.endKeyboardPreview() } }
        .onDisappear { lib.endPreview() }
        .onChange(of: lib.personal.presets.isEmpty) { _, empty in
            // Keep a previously flat group visible after the first save.
            if !empty, let group = lib.presets.first?.group, lib.presets.allSatisfy({ $0.group == group }) {
                opened.insert(group)
            }
        }
        .onChange(of: lib.savedFolder) {
            if let folder = lib.savedFolder { folded.remove(folder); lib.savedFolder = nil }
        }
    }

    private struct Folder {
        let name: String
        let items: [Preset]
        let flat, open: Bool
    }

    private func folders(_ presets: [Preset], personal: Bool) -> [Folder] {
        let groups = Dictionary(grouping: presets, by: \.group)
        let flat = !personal && groups.count == 1 && lib.personal.presets.isEmpty
        return groups.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { name, items in
            Folder(name: name, items: items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
                   flat: flat, open: flat || (personal ? !folded.contains(name) : opened.contains(name)))
        }
    }

    private func foldersView(_ presets: [Preset], personal: Bool) -> some View {
        ForEach(folders(presets, personal: personal), id: \.name) { folder in
            let name = folder.name, items = folder.items, open = folder.open
            if folder.flat {
                rows(items, inset: 0)
            } else {
                let toggle = {
                    if personal { folded.formSymmetricDifference([name]) }
                    else { opened.formSymmetricDifference([name]) }
                }
                SidebarRow(title: name, count: items.count, open: open, toggle: toggle, action: toggle)
                    .help(name).accessibilityValue((items.count == 1 ? "1 preset" : "\(items.count) presets") + (open ? ", open" : ", closed"))
                if open { rows(items, inset: Style.indent) }
            }
        }
    }

    private func rows(_ presets: [Preset], inset: CGFloat) -> some View {
        ForEach(presets) { preset in
            let usable = !preset.supported.isEmpty, open = explained.contains(preset.id), several = lib.selected.count
            let apply = {
                // Nothing here can be applied, so a click can only say why.
                guard usable, lib.current != nil else { explain(preset, true); return }
                if session != nil { lib.pinPreset(preset) } else { lib.apply(preset) }
                let effect = preset.effect(on: lib.active)
                if preset.adaptedProfile != nil || !effect.adapted.isEmpty || !effect.skipped.isEmpty { explain(preset, true) }
            }
            HStack(spacing: 0) {
                SidebarRow(title: preset.name, open: open, quiet: true, toggle: { explain(preset, !open) }, inset: inset, ringed: focused == preset.id,
                           selected: session.map { $0.pinned?.id == preset.id } ?? lib.inUse(preset), action: apply)
                .id(preset.id)
                .focusable().focusEffectDisabled()
                .focused($focused, equals: preset.id)
                .focusedValue(\.presetRow, true)
                .onKeyPress(keys: [.upArrow, .downArrow, .return, .escape]) { key in
                    switch key.key {
                    case .return: apply()
                    case .escape: lib.endPreview(); focusPhoto()
                    default: move(from: preset.id, by: key.key == .upArrow ? -1 : 1)
                    }
                    return .handled
                }
                .onHover { if usable { lib.hover(.preset(preset), inside: $0) } }
                .onDisappear { lib.hover(.preset(preset), inside: false) }
                .help(preset.name + (session == nil && several > 1 && !lib.autoSync ? "\nChanges this photo only. Control-click to apply it to all \(several)." : ""))
                .contextMenu {
                    if session == nil {
                        Button(several > 1 ? "Apply to This Photo" : "Apply") { if let id = lib.current { lib.apply(preset, to: [id]) } }.disabled(!usable || lib.current == nil)
                        if several > 1 { Button("Apply to \(several) Photos") { lib.apply(preset, to: lib.selected) }.disabled(!usable) }
                        Button(open ? "Hide What It Changes" : "Show What It Changes") { explain(preset, !open) }
                        if preset.saved != nil {
                            Divider()
                            Button("Rename or Move…") { lib.beginPreset(preset, rename: true) }
                            Button("Update with Current Settings…") { lib.beginPreset(preset) }.disabled(lib.current == nil || lib.draft != nil)
                            Button("Move to Trash", role: .destructive) { lib.deletePreset(preset) }
                        }
                    }
                }
                if session == nil, usable, several > 1 {
                    Button("Try") { lib.tryPreset(preset) }
                        .buttonStyle(ToolButtonStyle(word: true, width: 35))
                        .disabled(!lib.canTryPreset)
                        .help("Try on the selection")
                }
            }
            if open { PresetEffect(effect: preset.effect(on: lib.active), preset: preset).padding(.leading, Style.indent * 2 + inset).padding(.top, 2).padding(.bottom, 8) }
        }
    }

    private func move(from id: URL, by offset: Int) {
        let groups = folders(lib.personal.presets, personal: true) + folders(lib.presets, personal: false)
        let rows = groups.filter(\.open).flatMap(\.items)
        guard !rows.isEmpty, let index = id == Self.current ? -1 : rows.firstIndex(where: { $0.id == id }) else { return }
        if session != nil, index + offset < 0 {
            scroll.scrollTo(Self.current)
            focused = Self.current
            return lib.endPreview()
        }
        let next = rows[min(rows.count - 1, max(0, index + offset))]
        scroll.scrollTo(next.id)
        focused = next.id
        if next.supported.isEmpty { lib.endPreview() }
        else { lib.preview(.preset(next)) }
    }

    private func explain(_ preset: Preset, _ shown: Bool) {
        if shown { explained.insert(preset.id) } else { explained.remove(preset.id) }
    }
}

private struct PresetEffect: View {
    let effect: Preset.Effect
    var preset: Preset?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            line(preset == nil ? "Imported" : "Changes", effect.changes)
            line("Adapted", effect.adapted + [preset?.adaptedProfile].compactMap { $0 })
            line("Skipped", effect.skipped)
            if preset?.automaticWhiteBalance == true {
                Text("This preset asks for automatic white balance. Press ⇧⌘U to set it for this photo.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: Style.small)).foregroundStyle(Color.quietInk).textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func line(_ title: String, _ parts: [String]) -> some View {
        if !parts.isEmpty {
            (Text(title + "  ").foregroundStyle(Color.restInk) + Text(parts.joined(separator: ", ")))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Follows a preset through Undo and Redo. Once undone it stays dark, whatever is changed next.
struct AppliedPreset {
    let preset: URL, photo: Photo.ID
    let before: Edits
    private var after: Edits?
    private(set) var lit = false

    init(preset: URL, photo: Photo.ID, before: Edits) {
        (self.preset, self.photo, self.before) = (preset, photo, before)
    }

    mutating func follow(_ edits: Edits) {
        if edits == before { (after, lit) = (after ?? before, false) }
        else if after == nil || edits == after { (after, lit) = (edits, true) }
    }
}

extension Library {
    /// Without targets it reaches the same photos as a slider, so this one, or the selection while Auto Sync is on.
    func apply(_ preset: Preset, to targets: Set<Photo.ID>? = nil) {
        guard keepTool(), let photo = active else { return }
        endPreview()
        draft = nil
        before = false
        let sync = sg_sync_selection(workspace, selected.contains(photo.id))
        if !inUse(preset) { appliedPreset = AppliedPreset(preset: preset.id, photo: photo.id, before: photo.edits) }
        let ids = targets ?? (sync ? selected : [photo.id])
        if let saved = preset.saved {
            apply(saved.edits, raw: saved.raw, to: ids, groups: saved.groups, cropSize: saved.cropSize, preset: true)
            if let warning = saved.edits.masks?.maskWarning { status = warning }
        } else {
            change(ids, editsOnly: true) { preset.apply(to: &$0) }
        }
    }

    /// The last preset used on this photo, until Undo takes it back.
    func inUse(_ preset: Preset) -> Bool {
        guard let active, let appliedPreset else { return false }
        return appliedPreset.preset == preset.id && appliedPreset.photo == active.id && appliedPreset.lit
    }

    func choosePresets() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.title = "Choose develop presets or a catalogue preset folder"
        panel.canChooseFiles = true
        panel.allowedContentTypes = Preset.extensions.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK { loadPresets(adding: panel.urls) }
    }
}
