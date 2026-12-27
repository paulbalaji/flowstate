import AppKit
import Foundation
import Grain
import GrainZig

/// Try shows a preset on the selection. Only Apply may save, once, and only what the grid showed.
@MainActor func checkPresetTrial(_ root: URL, preset: Preset, saved: Preset) throws {
    let folder = root.appending(path: "Try")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try checkTrialExits(folder.appending(path: "Exits"), preset: preset, saved: saved)
    try checkTrialSave(folder.appending(path: "Save"), preset: preset, saved: saved)
    try checkTrialConflicts(folder.appending(path: "Conflicts"), preset: preset)
    try checkTrialMasks(folder.appending(path: "Masks"))
    try checkTrialCrop(folder.appending(path: "Crop"))
    try checkTrialWork(folder.appending(path: "Work"), preset: preset)
}

@MainActor private func trialLibrary(_ root: URL, count: Int, _ prepare: (inout [Photo]) throws -> Void = { _ in }) throws -> (Library, UndoManager) {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var items = try (0..<count).map { i in
        let url = root.appending(path: String(format: "%03d.jpg", i)), data = Data("\(i)".utf8)
        try data.write(to: url)
        return try workspacePhoto(url, bytes: data, width: 300, height: 200)
    }
    try prepare(&items)
    let catalogue = try Catalogue(at: root.appending(path: "Catalogue"))
    try catalogue.save(items)
    let lib = try Library(catalogue: catalogue), undo = UndoManager()
    undo.groupsByEvent = false
    lib.undo = undo
    lib.select(lib.visible[0])
    lib.selectAll()
    return (lib, undo)
}

@MainActor private func begin(_ lib: Library, _ preset: Preset) throws -> PresetTrial {
    lib.tryPreset(preset)
    guard let session = lib.presetTrial else { throw Failure("Could not try the selection") }
    try waitFor("The preset is not ready to apply") { session.summary.can_apply }
    return session
}

@MainActor private func grouped(_ undo: UndoManager, _ action: () throws -> Void) rethrows {
    undo.beginUndoGrouping()
    try action()
    undo.endUndoGrouping()
}

@MainActor private func edits(_ lib: Library) throws -> [Photo.ID: Edits] {
    try Dictionary(uniqueKeysWithValues: lib.catalogue.load().map { ($0.id, $0.edits) })
}

@MainActor private func checkTrialExits(_ root: URL, preset: Preset, saved: Preset) throws {
    let (lib, undo) = try trialLibrary(root, count: 3)
    let before = try edits(lib), selected = lib.selected, current = lib.current
    let projects = Projects(library: lib)
    let exits: [(String, Bool, () -> Void)] = [
        ("Escape", true, { lib.cancelPresentation() }),
        ("another collection", true, { lib.scope = .album("Set") }),
        ("closing the window", false, { lib.savePosition() }),
        ("quitting", false, { NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil) })
    ]
    for (name, closes, leave) in exits {
        for hovering in [false, true] {
            let session = try begin(lib, saved)
            if hovering { lib.preview(.preset(preset)) }
            leave()
            // Work still running must not reach the catalogue or the grid.
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            guard !undo.canUndo, try edits(lib) == before, lib.photos.allSatisfy({ before[$0.id] == $0.edits }) else {
                throw Failure("Leaving Try with \(name) saved an edit")
            }
            guard (lib.presetTrial == nil) == closes else { throw Failure("Try is still open after \(name)") }
            if closes {
                lib.applyTrial()
                guard !undo.canUndo, session.items.count == 3 else { throw Failure("A closed trial was applied") }
            } else {
                lib.cancelPresentation()
            }
            guard lib.selected == selected, lib.current == current else { throw Failure("\(name) lost the selection") }
            lib.scope = .all
            lib.selectAll()
        }
    }
    // Another project waits, like behind any other dialogue.
    _ = try begin(lib, saved)
    projects.open(nil)
    guard projects.library === lib, !projects.opening, lib.error != nil, try edits(lib) == before else { throw Failure("Try let another project open") }
    lib.cancelPresentation()
    lib.cancelPresentation()

    // The preset under the pointer is only a look, also for the shortcut.
    let session = try begin(lib, saved)
    lib.preview(.preset(preset))
    try waitFor("The preset under the pointer is not shown") { session.plan.first?.edits.exposure == 1 && session.showing?.id == preset.id }
    lib.applyTrial()
    guard !undo.canUndo, try edits(lib) == before, lib.presetTrial === session else { throw Failure("A preset under the pointer was applied") }
    lib.endPreview()
    guard session.showing?.id == saved.id, session.summary.can_apply else { throw Failure("The preset in view has to be prepared again") }
    lib.pinPreset(nil)
    guard !session.summary.can_apply, session.plan.isEmpty else { throw Failure("Current offers something to apply") }
    lib.cancelPresentation()
    withExtendedLifetime(projects) {}
}

@MainActor private func checkTrialSave(_ root: URL, preset: Preset, saved: Preset) throws {
    // Every tenth is offline, every tenth has the preset’s Exposure already, and some are virtual copies.
    let (lib, undo) = try trialLibrary(root, count: 390) { items in
        for i in items.indices {
            items[i].edits.contrast = Double(i) / 1000
            if i % 10 == 3 { try FileManager.default.removeItem(at: items[i].url) }
            if i % 10 == 4 { items[i].edits.exposure = 1 }
        }
        for i in 0..<10 {
            var copy = items[i * 10].copyVersion()
            copy.edits.exposure = -1
            items.append(copy)
        }
    }
    let before = try edits(lib)
    for chosen in [preset, saved] {
        let session = try begin(lib, chosen)
        guard session.items.count == 400 else { throw Failure("Try lost part of the selection") }
        let out = Set([0, 7, 395].map { session.items[$0].id })
        out.forEach(session.toggle)
        let shown = Dictionary(uniqueKeysWithValues: session.positions.map { (session.items[$0].id, session.plan[$0].edits) })
        guard session.count(.offline) == 39, session.count(.unchanged) == 39, session.summary.excluded == 3,
              shown.count == session.summary.included, shown.count + 39 + 39 + 3 == 400 else { throw Failure("Wrong counts in Try") }
        grouped(undo) { lib.applyTrial() }
        guard lib.presetTrial == nil, lib.status.contains("Skipped 39 photos because the originals are offline") else {
            throw Failure("Apply did not finish or explain what it skipped: \(lib.status)")
        }
        let after = try edits(lib)
        guard after == before.merging(shown, uniquingKeysWith: { $1 }), lib.photos.allSatisfy({ after[$0.id] == $0.edits }) else {
            throw Failure("Apply saved something else than Try showed")
        }
        undo.undo()
        guard !undo.canUndo, try edits(lib) == before else { throw Failure("One Undo did not restore the selection") }
        undo.removeAllActions()
    }
}

@MainActor private func checkTrialConflicts(_ root: URL, preset: Preset) throws {
    let changes: [(String, (Library, Photo) throws -> Void)] = [
        ("edited", { lib, photo in lib.change([photo.id]) { $0.edits.exposure = 3 } }),
        ("removed", { lib, _ in lib.undo?.undo() }),
        ("relinked", { lib, photo in
            let next = photo.url.deletingLastPathComponent().appending(path: "Moved.jpg")
            try FileManager.default.moveItem(at: photo.url, to: next)
            lib.applyRelinks([photo.url: try lib.catalogue.relink(photo, to: next)])
        }),
        ("disconnected", { _, photo in try FileManager.default.removeItem(at: photo.url) }),
        ("replaced", { _, photo in try Data("something else".utf8).write(to: photo.url) })
    ]
    for (name, change) in changes {
        let (lib, undo) = try trialLibrary(root.appending(path: name), count: 3)
        var target = lib.visible[1]
        if name == "removed" {
            lib.select(target)
            grouped(undo) { lib.createCopy() }
            guard let copy = lib.active, copy.virtualCopy != nil else { throw Failure("No virtual copy") }
            target = copy
            lib.selectAll()
        }
        let session = try begin(lib, preset), count = session.items.count
        if name == "removed" { try change(lib, target) } else { try grouped(undo) { try change(lib, target) } }
        let before = try edits(lib)
        undo.removeAllActions()
        lib.applyTrial()
        guard lib.presetTrial === session, session.message != nil, session.summary.included == count - 1, !undo.canUndo, try edits(lib) == before else {
            throw Failure("Apply went ahead although a photo was \(name)")
        }
        grouped(undo) { lib.applyTrial() }
        let after = try edits(lib)
        guard lib.presetTrial == nil, after.count == before.count, after.filter({ $1 != before[$0] }).count == count - 1,
              after[target.id] == before[target.id] else {
            throw Failure("Apply overwrote a photo that was \(name)")
        }
    }
}

@MainActor private func checkTrialMasks(_ root: URL) throws {
    func gradient(_ name: String, _ y: Double) throws -> Preset {
        let xmp = """
        <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:Contrast2012="10">\
        <c:MaskGroupBasedCorrections><r:Seq><r:li c:What="Correction" c:CorrectionName="\(name)" c:LocalExposure2012="-0.25"><c:CorrectionMasks><r:Seq>\
        <r:li c:What="Mask/Gradient" c:ZeroX="0.5" c:ZeroY="\(y)" c:FullX="0.5" c:FullY="0.1"/></r:Seq></c:CorrectionMasks></r:li></r:Seq></c:MaskGroupBasedCorrections></r:Description></r:RDF>
        """
        return try Preset(url: root.appending(path: name + ".xmp"), data: Data(xmp.utf8), source: SG_XMP)
    }
    let sky = try gradient("Sky", 0.6), ground = try gradient("Ground", 0.9)
    let (lib, undo) = try trialLibrary(root, count: 2) { sky.apply(to: &$0[1]) }
    let personal = PersonalPresets(root: root.appending(path: "Presets"))
    lib.personal = personal
    var source = lib.visible[0]
    ground.apply(to: &source)
    let own = try personal.store.save(name: "Ground", folder: "Studio", edits: source.edits, raw: false, groups: [.masks, .contrast])
    for preset in [ground, own] {
        _ = try begin(lib, preset)
        grouped(undo) { lib.applyTrial() }
        let counts = try lib.visible.map { try $0.edits.masks.map { try MaskSet($0).items(width: 300, height: 200).count } ?? 0 }
        guard counts == [1, 2] else { throw Failure("A preset replaced the masks on the photo: \(counts)") }
        undo.undo()
        undo.removeAllActions()
    }
}

@MainActor private func checkTrialCrop(_ root: URL) throws {
    let (lib, undo) = try trialLibrary(root, count: 3) { items in
        let url = items[2].url
        items[2] = try workspacePhoto(url, bytes: Data(contentsOf: url), width: 300, height: 200, orientation: nil)
    }
    let personal = PersonalPresets(root: root.appending(path: "Presets"))
    var source = lib.visible[0]
    source.edits.contrast = 1.3
    source.edits.setCrop(CropFrame(photo: CGSize(width: 300, height: 200)).shaped(1))
    let own = try personal.store.save(name: "Square", folder: "Studio", edits: source.edits, raw: false, groups: [.crop, .contrast], cropSize: source.cropSize)
    let before = try edits(lib), session = try begin(lib, own), unread = lib.visible[2].id
    guard session.count(.unread) == 1, session.summary.included == 2 else { throw Failure("Try fits a crop to a photo that may be on its side") }
    grouped(undo) { lib.applyTrial() }
    guard lib.status.contains("Its original hasn’t been read yet") else { throw Failure("No reason for the skipped crop: \(lib.status)") }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    guard try edits(lib)[unread] == before[unread], lib.visible[2].edits == before[unread] else { throw Failure("Part of a preset reached a photo that was skipped") }
}

/// Photos that were scrolled past are never opened, and nothing stays in memory afterwards.
@MainActor private func checkTrialWork(_ root: URL, preset: Preset) throws {
    let (lib, _) = try trialLibrary(root, count: 40)
    weak var closed: PresetTrial?
    var opened = 0, passed = 0
    try autoreleasepool {
        let session = try begin(lib, preset)
        closed = session
        // These files are no pictures, so opening one fails in its own way.
        @MainActor func draw(_ photo: Photo) -> Task<Void, Never> {
            Task { @MainActor in
                do { _ = try await session.render(photo) } catch is CancellationError { passed += 1 } catch { opened += 1 }
            }
        }
        let tasks = session.items.map { draw($0) }
        tasks.dropFirst(2).forEach { $0.cancel() }
        try waitFor("Drawing in Try never ends") { opened + passed == 40 }
        guard opened == 2 else { throw Failure("Try opened \(opened - 2) photos that were no longer in view") }
        _ = draw(session.items[5])
        try waitFor("Try stopped drawing after a quick scroll") { opened == 3 }
        lib.cancelPresentation()
    }
    try waitFor("A closed trial stays in memory") { closed == nil }
}
