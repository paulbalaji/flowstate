import Grain
import GrainZig
import SwiftUI
import UniformTypeIdentifiers

/// Presets in their folders. A click applies one like any other edit, and Undo takes it back.
/// The arrow in front of a preset opens what it changes, adapts and skips, before or after using it.
struct PresetPanel: View {
    let lib: Library
    @ViewState private var opened = Set<String>()
    @ViewState private var folded = Set<String>()
    @ViewState private var explained = Set<URL>()

    var body: some View {
        let empty = lib.personal.presets.isEmpty && lib.presets.isEmpty
        let failures = lib.personal.failures + lib.presetFailures
        SidebarGroup("Presets", empty: empty && failures.isEmpty) {
            LazyVStack(spacing: 0) {
                // A click must never change more photos than people expect.
                if lib.selected.count > 1, !empty {
                    Text(lib.autoSync ? "A click changes all \(lib.selected.count) photos" : "A click changes this photo only")
                        .lineLimit(1).font(.system(size: Style.body)).foregroundStyle(Color.quietInk)
                        .padding(.leading, Style.indent).frame(maxWidth: .infinity, alignment: .leading).frame(height: Style.row)
                }
                folders(lib.personal.presets, personal: true)
                if !lib.personal.presets.isEmpty && !lib.presets.isEmpty {
                    Text("Lightroom").font(.system(size: Style.small)).foregroundStyle(Color.quietInk)
                        .padding(.leading, Style.indent).frame(maxWidth: .infinity, alignment: .leading).frame(height: Style.row)
                }
                folders(lib.presets, personal: false)
                if !failures.isEmpty {
                    SidebarRow(title: "Some presets could not be read", symbol: "exclamationmark.triangle", tint: .warning) {
                        lib.error = failures.prefix(8).joined(separator: "\n")
                    }
                }
            }
        } actions: { _ in
            HeadingMenu(title: "Save or add presets", shown: true) { close in
                Button("Save Preset…") { close(); lib.beginPreset() }.disabled(lib.current == nil || lib.draft != nil)
                Button("Add Presets…") { close(); lib.choosePresets() }.disabled(lib.scanning)
                Button("Read Presets Again") { close(); lib.loadPresets() }.disabled(lib.scanning)
            }
        }
        .onChange(of: lib.savedFolder) {
            if let folder = lib.savedFolder { folded.remove(folder); lib.savedFolder = nil }
        }
    }

    private func folders(_ presets: [Preset], personal: Bool) -> some View {
        let groups = Dictionary(grouping: presets, by: \.group)
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        return ForEach(groups, id: \.key) { name, items in
            if !personal && groups.count == 1 && lib.personal.presets.isEmpty {
                rows(items, inset: 0)
            } else {
                let open = personal ? !folded.contains(name) : opened.contains(name)
                let toggle = {
                    if personal { folded.formSymmetricDifference([name]) }
                    else { opened.formSymmetricDifference([name]) }
                }
                SidebarRow(title: name, count: items.count, open: open, toggle: toggle, action: toggle)
                    .help(name).accessibilityValue("\(items.count) presets, " + (open ? "open" : "closed"))
                if open { rows(items, inset: Style.indent) }
            }
        }
    }

    private func rows(_ presets: [Preset], inset: CGFloat) -> some View {
        ForEach(presets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { preset in
            let usable = !preset.supported.isEmpty, open = explained.contains(preset.id), several = lib.selected.count
            SidebarRow(title: preset.name, open: open, quiet: true, toggle: { explain(preset, !open) }, inset: inset,
                       selected: lib.inUse(preset)) {
                // Nothing here can be applied, so a click can only say why.
                guard usable, lib.current != nil else { explain(preset, true); return }
                lib.apply(preset)
                let effect = preset.effect(on: lib.active)
                if preset.adaptedProfile != nil || !effect.adapted.isEmpty || !effect.skipped.isEmpty { explain(preset, true) }
            }
            .help(preset.name + (several > 1 && !lib.autoSync ? "\nChanges this photo only. Control-click to apply it to all \(several)." : ""))
            .contextMenu {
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
            if open { PresetEffect(preset: preset, photo: lib.active).padding(.leading, Style.indent * 2 + inset).padding(.top, 2).padding(.bottom, 8) }
        }
    }

    private func explain(_ preset: Preset, _ shown: Bool) {
        if shown { explained.insert(preset.id) } else { explained.remove(preset.id) }
    }
}

private struct PresetEffect: View {
    let preset: Preset
    let photo: Photo?

    var body: some View {
        let effect = preset.effect(on: photo)
        VStack(alignment: .leading, spacing: 4) {
            line("Changes", effect.changes)
            line("Adapted", effect.adapted + [preset.adaptedProfile].compactMap { $0 })
            line("Skipped", effect.skipped)
            if preset.automaticWhiteBalance {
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
        guard let photo = active else { return }
        draft = nil
        before = false
        let sync = sg_sync_selection(workspace, selected.contains(photo.id))
        if !inUse(preset) { appliedPreset = AppliedPreset(preset: preset.id, photo: photo.id, before: photo.edits) }
        let ids = targets ?? (sync ? selected : [photo.id])
        if let saved = preset.saved {
            apply(saved.edits, raw: saved.raw, to: ids, groups: saved.groups)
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
