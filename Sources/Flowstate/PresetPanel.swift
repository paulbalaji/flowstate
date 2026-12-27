import Grain
import GrainZig
import SwiftUI
import UniformTypeIdentifiers

/// Presets in their folders. A click applies one like any other edit, and Undo takes it back.
/// The arrow in front of a preset opens what it changes, adapts and skips, before or after using it.
struct PresetPanel: View {
    let lib: Library
    @ViewState private var applied: URL?
    @ViewState private var opened = Set<String>()
    @ViewState private var explained = Set<URL>()

    var body: some View {
        let groups = Dictionary(grouping: lib.presets, by: \.group)
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        SidebarGroup("Presets", empty: lib.presets.isEmpty && lib.presetFailures.isEmpty) {
            LazyVStack(spacing: 0) {
                // A click must never change more photos than people expect.
                if lib.selected.count > 1, !lib.presets.isEmpty {
                    Text(lib.autoSync ? "A click changes all \(lib.selected.count) photos" : "A click changes this photo only")
                        .lineLimit(1).font(.system(size: Style.body)).foregroundStyle(Color.quietInk)
                        .padding(.leading, Style.indent).frame(maxWidth: .infinity, alignment: .leading).frame(height: Style.row)
                }
                ForEach(groups, id: \.key) { name, presets in
                    if groups.count == 1 {
                        rows(presets, inset: 0)
                    } else {
                        let open = opened.contains(name)
                        SidebarRow(title: name, count: presets.count, open: open, toggle: { flip(name) }) { flip(name) }
                            .help(name).accessibilityValue("\(presets.count) presets, " + (open ? "open" : "closed"))
                        if open { rows(presets, inset: Style.indent) }
                    }
                }
                if !lib.presetFailures.isEmpty {
                    SidebarRow(title: "Some presets could not be read", symbol: "exclamationmark.triangle", tint: .warning) {
                        lib.error = lib.presetFailures.prefix(8).joined(separator: "\n")
                    }
                }
            }
        } actions: { shown in
            HeadingMenu(title: "Add presets", shown: shown) { close in
                Button("Add presets…") { close(); lib.choosePresets() }.disabled(lib.scanning)
                Button("Read presets again") { close(); lib.loadPresets() }.disabled(lib.scanning)
            }
        }
        .onChange(of: lib.current) { applied = nil }
    }

    private func flip(_ group: String) {
        if !opened.insert(group).inserted { opened.remove(group) }
    }

    private func rows(_ presets: [Preset], inset: CGFloat) -> some View {
        ForEach(presets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { preset in
            let usable = !preset.supported.isEmpty, open = explained.contains(preset.id), several = lib.selected.count
            SidebarRow(title: preset.name, open: open, quiet: true, toggle: { explain(preset, !open) }, inset: inset,
                       selected: applied == preset.id) {
                // Nothing here can be applied, so a click can only say why.
                guard usable, lib.current != nil else { explain(preset, true); return }
                lib.apply(preset)
                applied = preset.id
                let effect = preset.effect(on: lib.active)
                if !effect.adapted.isEmpty || !effect.skipped.isEmpty { explain(preset, true) }
            }
            .help(preset.name + (several > 1 && !lib.autoSync ? "\nChanges this photo only. Control-click to apply it to all \(several)." : ""))
            .contextMenu {
                Button(several > 1 ? "Apply to this photo" : "Apply") { lib.apply(preset); applied = preset.id }.disabled(!usable || lib.current == nil)
                if several > 1 { Button("Apply to \(several) photos") { lib.apply(preset, everywhere: true); applied = preset.id }.disabled(!usable) }
                Button(open ? "Hide what it changes" : "Show what it changes") { explain(preset, !open) }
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
            line("Adapted", effect.adapted)
            line("Skipped", effect.skipped)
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

extension Library {
    /// Reaches the same photos as a slider: this one, or the selection while Auto Sync is on.
    func apply(_ preset: Preset, everywhere: Bool = false) {
        guard let photo = active else { return }
        draft = nil
        before = false
        let sync = everywhere || sg_sync_selection(workspace, selected.contains(photo.id))
        change(sync ? selected : [photo.id]) { preset.apply(to: &$0) }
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
