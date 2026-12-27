import Grain
import SwiftUI

// Every open catalogue sees saves immediately. A slow scan started before
// a write must never put the old list back.
@MainActor @Observable
final class PersonalPresets {
    static let shared = PersonalPresets(root: Projects.home.appending(path: "Presets"))
    private let root: URL
    var store: PresetStore {
        PresetStore(root: root) { [weak self] message in self?.retained.append(message) }
    }
    private var retained = [String]()
    private(set) var presets = [Preset]()
    private var unreadable = [String]()
    var failures: [String] { unreadable + retained }
    private var scan: Task<Void, Never>?

    init(root: URL) { self.root = root }

    func reload() {
        scan?.cancel()
        scan = Task {
            let result = await Task.detached(priority: .userInitiated) { [store] in store.scan() }.value
            guard !Task.isCancelled else { return }
            presets = result.presets
            unreadable = result.failures
        }
    }

    func changed(_ preset: Preset, deleted: Bool = false) {
        presets.removeAll { $0.id == preset.id }
        if !deleted { presets.append(preset) }
        reload()
    }
}

extension Library {
    func beginPreset(_ original: Preset? = nil, rename: Bool = false) {
        guard !presenting, WorkspaceKeys.finishEntry(), keepTool(), draft == nil, rename || active != nil,
              original == nil || original?.saved != nil else { return }
        editingPreset = original
        sheet = rename ? .renamePreset : .savePreset
    }

    /// The settings that Copy, Sync and Save Preset tick to begin with.
    var startingGroups: Set<EditGroup> {
        if let groups = editingPreset?.saved?.groups { return groups }
        return (sheet == .savePreset ? sheetSource?.presetGroups : sheetSource?.copyGroups) ?? []
    }

    func savePreset(name: String, folder: String, groups: Set<EditGroup>, replacing: Preset?) -> Preset? {
        guard sheet == .savePreset || sheet == .renamePreset, error == nil else { return nil }
        let source = sheet == .savePreset ? sheetSource : nil
        if let source, active?.id != source.id {
            sheet = nil
            error = "Another photo is open now. Review it and try again."
            return nil
        }
        if let source, source.needsOrientation, source.edits.framing != nil, groups.contains(.crop) {
            readOrientation(of: [source])
            error = "The original of \(source.name) hasn’t been read yet. Connect its drive or try again in a moment."
            return nil
        }
        do {
            let saved = try personal.store.save(name: name, folder: folder, edits: source?.edits, raw: source?.isRaw ?? false,
                                                groups: groups, cropSize: source?.cropSize, original: editingPreset, replacing: replacing)
            if let prior = editingPreset ?? replacing {
                undoPreset(saved, previous: prior, restoring: editingPreset == nil ? nil : replacing, removing: nil)
            }
            personal.changed(saved)
            if appliedPreset?.preset == saved.id { appliedPreset = nil }
            savedFolder = saved.group
            sheet = nil
        } catch let conflict as PresetConflict { return conflict.existing }
        catch { self.error = error.localizedDescription }
        return nil
    }

    private func undoPreset(_ current: Preset, previous: Preset, restoring: Preset?, removing: Preset?) {
        registerUndo { library in
            try library.personal.store.restore(previous, over: current, restoring: restoring, removing: removing)
            library.personal.changed(previous)
            if let restoring { library.personal.changed(restoring) }
            if let removing { library.personal.changed(removing, deleted: true) }
            library.appliedPreset = nil
            library.undoPreset(previous, previous: current, restoring: removing, removing: restoring)
        }
        undo?.setActionName("Replace Preset")
    }

    func deletePreset(_ preset: Preset, restoring: Bool = false) {
        do {
            if restoring { try personal.store.restore(preset) }
            else { try personal.store.trash(preset) }
            personal.changed(preset, deleted: !restoring)
            registerUndo { $0.deletePreset(preset, restoring: !restoring) }
            undo?.setActionName("Delete Preset")
        } catch { self.error = error.localizedDescription }
    }
}
