import AppKit
@testable import Flowstate
import Foundation
@testable import Grain
import GrainZig

/// Try shows a preset on the selection. Only Apply may save, once, and only what the grid showed.
@MainActor func checkPresetTrial(_ root: URL, preset: Preset, saved: Preset) throws {
    let folder = root.appending(path: "Try")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try checkTrialExits(folder.appending(path: "Exits"), preset: preset, saved: saved)
    try checkTrialSave(folder.appending(path: "Save"), preset: preset, saved: saved)
    try checkTrialConflicts(folder.appending(path: "Conflicts"), preset: preset, other: saved)
    try checkTrialMasks(folder.appending(path: "Masks"))
    try checkTrialTransform(folder.appending(path: "Transform"))
    try checkTrialCrop(folder.appending(path: "Crop"))
    try checkTrialMatches(folder.appending(path: "Same"))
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
    let project = try Project.fixture(at: root.appending(path: "Catalogue"))
    try project.save(items)
    let lib = try Library(project: project), undo = UndoManager()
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

/// Apply asks the drives first, apart from the window.
@MainActor func applyTrialAndWait(_ lib: Library) throws {
    let session = lib.presetTrial
    lib.applyTrial()
    try waitFor("Apply never answers") { session?.checking != true }
}

@MainActor private func edits(_ lib: Library) throws -> [Photo.ID: Edits] {
    try Dictionary(uniqueKeysWithValues: lib.project.savedPhotos().map { ($0.id, $0.edits) })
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
            // Work still running must not reach the project or the grid.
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
    // A held slider belongs to its photo until it is let go.
    lib.send(.develop)
    _ = lib.beginSlider()
    lib.tryPreset(saved)
    guard lib.presetTrial == nil, lib.keyboard.drag != nil else { throw Failure("Try opened during a drag") }
    lib.cancelSlider()
    lib.send(.grid)
    lib.selectAll()

    // Another project waits, like behind any other dialogue.
    _ = try begin(lib, saved)
    projects.open(root.appending(path: "Other.flowstate"))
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

    // Another program can write the file again before it is read.
    func read(_ exposure: String) throws -> Preset {
        let xmp = #"<r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:Exposure2012="\#(exposure)"/></r:RDF>"#
        return try Preset(url: root.appending(path: "Shared.xmp"), data: Data(xmp.utf8), source: SG_XMP)
    }
    lib.pinPreset(try read("+0.25"))
    try waitFor("The preset is not ready") { session.summary.can_apply }
    lib.pinPreset(try read("+2.00"))
    try waitFor("Try keeps the settings from before the preset was read again") { session.summary.can_apply && session.plan.first?.edits.exposure == 2 }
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
        guard session.count(.offline).files == 39, session.count(.unchanged).files == 39, session.summary.excluded == 3,
              shown.count == session.summary.included, shown.count + 39 + 39 + 3 == 400 else { throw Failure("Wrong counts in Try") }
        try grouped(undo) { try applyTrialAndWait(lib) }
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

@MainActor private func checkTrialConflicts(_ root: URL, preset: Preset, other: Preset) throws {
    let changes: [(String, (Library, Photo) throws -> Void)] = [
        ("edited", { lib, photo in lib.change([photo.id]) { $0.edits.exposure = 3 } }),
        ("removed", { lib, _ in lib.undo?.undo() }),
        ("relinked", { lib, photo in
            let next = photo.url.deletingLastPathComponent().appending(path: "Moved.jpg")
            try FileManager.default.moveItem(at: photo.url, to: next)
            lib.applyRelinks([photo.url: try lib.project.relinkForCheck(photo, to: next)])
        }),
        ("disconnected", { _, photo in try FileManager.default.removeItem(at: photo.url) }),
        ("replaced", { _, photo in try Data("something else".utf8).write(to: photo.url) }),
        ("replaced before another preset", { lib, photo in
            try Data("something else".utf8).write(to: photo.url)
            lib.pinPreset(other)
            try waitFor("The other preset is not ready") { lib.presetTrial?.summary.can_apply == true }
        })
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
        undo.disableUndoRegistration()
        try applyTrialAndWait(lib)
        undo.enableUndoRegistration()
        guard lib.presetTrial === session, session.message != nil, session.summary.included == count - 1, !undo.canUndo, try edits(lib) == before else {
            throw Failure("Apply went ahead although a photo was \(name)")
        }
        try grouped(undo) { try applyTrialAndWait(lib) }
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
        try grouped(undo) { try applyTrialAndWait(lib) }
        let counts = try lib.visible.map { try $0.edits.masks.map { try MaskSet($0).items(width: 300, height: 200).count } ?? 0 }
        guard counts == [1, 2] else { throw Failure("A preset replaced the masks on the photo: \(counts)") }
        undo.undo()
        undo.removeAllActions()
    }
}

private func transformPreset(_ root: URL, _ name: String, _ attributes: String) throws -> Preset {
    let xml = """
    <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:Exposure2012="1" \(attributes)/>
    </r:RDF>
    """
    return try Preset(url: root.appending(path: name + ".xmp"), data: Data(xml.utf8), source: SG_XMP)
}

@MainActor private func checkTrialTransform(_ root: URL) throws {
    let tilt = try transformPreset(root, "Tilt", #"c:PerspectiveRotate="4" c:PerspectiveScale="115" c:PerspectiveX="5""#)
    let (lib, undo) = try trialLibrary(root, count: 4) { photos in
        let jpeg = try workspaceJPEG()
        for i in photos.indices {
            let url = photos[i].url, data = jpeg + Data([UInt8(i)])
            try data.write(to: url)
            photos[i] = try workspacePhoto(url, bytes: data, width: 24, height: 16)
            photos[i].edits.turns = i
        }
    }
    let wider = try transformPreset(root, "Wider", #"c:PerspectiveScale="90""#)
    var sample = Edits()
    sample.finishing = FinishingEdits()
    sample.finishing?.scale = 90
    sample.exposure = 1
    let own = try PresetStore(root: root.appending(path: "Saved")).save(
        name: "Wider", folder: "Test", edits: sample, groups: [.transform, .exposure])
    for preset in [wider, own] {
        for var photo in lib.visible {
            photo.edits.framing = CropFraming(rect: [0.25, 0.25, 0.75, 0.75], angle: 0)
            let result = preset.applying(to: photo)
            guard result.omitted.isEmpty, result.edits.finishing?.scale == 90, result.edits.exposure == 1,
                  result.edits.framing == photo.edits.framing else { throw Failure("Scale 90 lost on turn \(photo.edits.turns)") }
            photo.edits = result.edits
            var whole = result.edits
            whole.framing = nil
            let reset = photo.receiving(whole)
            guard reset.omitted == ["Crop"], reset.edits == photo.edits else { throw Failure("Crop reset hid Scale 90") }
        }
    }
    let session = try begin(lib, tilt)
    guard let notice = session.partial, ["Rotate", "Scale", "X", "2 of 4 files · 001.jpg, 003.jpg"].allSatisfy(notice.contains) else {
        throw Failure("Try hid a Transform omission: \(session.partial ?? "none")")
    }
    try grouped(undo) { try applyTrialAndWait(lib) }
    let saved = try lib.project.savedPhotos()
    let scales = saved.map { $0.edits.finishing?.scale ?? 100 }, exposures = saved.map(\.edits.exposure)
    let result = "scales \(scales), exposures \(exposures), status “\(lib.status)”, checking \(session.checking)"
    guard lib.presetTrial == nil else { throw Failure("Transform Apply left Try open: \(result)") }
    guard scales == [115, 100, 115, 100] else { throw Failure("Wrong Transform scales: \(result)") }
    guard exposures.allSatisfy({ $0 == 1 }) else { throw Failure("Try missed Exposure +1: \(result)") }
    guard lib.status.contains(notice) else { throw Failure("Try lost “\(notice)”: \(result)") }

    guard hasSession else { return }
    // The same settings copied locally are already on display axes.
    // A quarter turn on the recipient must not silently increase Scale.
    undo.groupsByEvent = true
    let stage = try Stage(lib)
    defer { stage.close() }
    if !lib.develop { try stage.click("Develop") }
    for action in ["Sync…", "Copy…"] {
        lib.select(saved[0])
        lib.selectAll()
        try nextTurn("Source for \(action)")
        try stage.click(action)
        try stage.click("Modified")
        try stage.click(action == "Sync…" ? "Sync" : "Copy")
        if action == "Copy…" {
            lib.select(saved[1])
            try nextTurn("Paste recipient")
            try stage.click("Paste")
        }
        try nextTurn("Saved \(action)")
        guard try lib.project.savedPhotos().map(\.edits) == saved.map(\.edits), lib.status.contains("left out"),
              lib.status.contains("001.jpg"), lib.status.contains("003.jpg") == (action == "Sync…") else {
            throw Failure("\(action) on a turned photo: \(lib.status)")
        }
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
    guard session.count(.unread).files == 1, session.summary.included == 2 else { throw Failure("Try fits a crop to a photo that may be on its side") }
    try grouped(undo) { try applyTrialAndWait(lib) }
    guard lib.status.contains("Its original hasn’t been read yet") else { throw Failure("No reason for the skipped crop: \(lib.status)") }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    guard try edits(lib)[unread] == before[unread], lib.visible[2].edits == before[unread] else { throw Failure("Part of a preset reached a photo that was skipped") }
}

private let glowFields = #"c:Exposure2012="+0.40" c:Glow="35" c:GlowStyle="0""#

/// Try saves the same edits as Apply to 12 Photos, whatever the photos already have.
@MainActor private func checkTrialMatches(_ root: URL) throws {
    // Paint, a Subject, a repair, a crop, a white balance and a glow, as a photographer leaves them.
    let source = try localLibrary(root.appending(path: "Source"))
    try paint(source)
    try waitFor("brush") { !source.masks.brush.drawing }
    source.send(.finishTool)
    let painted = source.photos[0].edits.masks
    let subject = try [Float(1), 0, 1, 0].withUnsafeBufferPointer {
        try MaskSet.subject(painted, mask: nil, combine: .add, width: 2, height: 2, pixels: $0, stride: 2)
    }.record
    var halo = sg_glow_list()
    halo.count = 1
    (halo.entries.0.style, halo.entries.0.amount, halo.entries.0.enabled) = (1, 40, true)
    let glow = GlowList(halo)
    source.change([source.photos[0].id]) { photo in
        photo.edits.masks = subject
        photo.edits.exposure = 0.7
        photo.edits.warmth = 300
        photo.edits.setCrop(CropFrame(photo: CGSize(width: 480, height: 320)).shaped(1))
        photo.edits.glow = glow
    }
    try repair(source, at: 0.3, mode: "heal")
    guard let model = source.photos.first, model.edits.repairs != nil else { throw Failure("No repaired photo") }

    let folder = root.appending(path: "Photos"), data = try Data(contentsOf: model.url)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let items = try (0..<12).map { i in
        let raw = i % 3 == 2, url = folder.appending(path: "\(i)." + (raw ? "dng" : "jpg"))
        try (data + Data([UInt8(i)])).write(to: url)
        var photo = try workspacePhoto(url, bytes: data + Data([UInt8(i)]), width: i == 7 ? 320 : 480, height: i == 7 ? 480 : 320)
        if raw { photo.edits.white = WhiteBalance(4300, 7) } else { photo.edits.warmth = -200 }
        if i > 2 { photo.edits.repairs = model.edits.repairs }
        if i % 2 == 1 { photo.edits.masks = i > 6 ? model.edits.masks : painted }
        if i % 4 == 3 { photo.edits.glow = model.edits.glow; photo.edits.framing = model.edits.framing }
        return photo
    }
    let project = try Project.fixture(at: root.appending(path: "Catalogue"))
    try project.save(items)
    let lib = try Library(project: project), undo = UndoManager(), personal = PersonalPresets(root: root.appending(path: "Presets"))
    undo.groupsByEvent = false
    lib.undo = undo
    lib.personal = personal
    lib.select(lib.visible[0])
    lib.selectAll()
    let all = Set(EditGroup.allCases), size = model.cropSize
    var presets = [try personal.store.save(name: "Finished", folder: "Studio", edits: model.edits, raw: false, groups: all, cropSize: size)]
    var negative = model.edits
    negative.white = WhiteBalance(5200, 3)
    presets.append(try personal.store.save(name: "RAW", folder: "Studio", edits: negative, raw: true, groups: [.whiteBalance, .masks, .glow]))
    let xmp = """
    <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" \(glowFields)>\
    <c:MaskGroupBasedCorrections><r:Seq><r:li c:What="Correction" c:CorrectionName="Sky" c:LocalExposure2012="-0.25"><c:CorrectionMasks><r:Seq>\
    <r:li c:What="Mask/Gradient" c:ZeroX="0.5" c:ZeroY="0.6" c:FullX="0.5" c:FullY="0.1"/></r:Seq></c:CorrectionMasks></r:li></r:Seq></c:MaskGroupBasedCorrections></r:Description></r:RDF>
    """
    presets.append(try Preset(url: root.appending(path: "Sky.xmp"), data: Data(xmp.utf8), source: SG_XMP))
    for preset in presets {
        // The second round meets photos that have the preset already.
        for round in 1...2 {
            let before = try edits(lib)
            lib.tryPreset(preset)
            guard let session = lib.presetTrial else { throw Failure("Could not try \(preset.name)") }
            try waitFor("\(preset.name) is not ready") { !session.plan.isEmpty }
            guard session.plan.allSatisfy({ !$0.missing.contains("Masks") }) else { throw Failure("\(preset.name) says it leaves masks out, round \(round)") }
            guard round == 1 || !session.summary.can_apply && session.count(.unchanged).files == items.count else {
                throw Failure("\(preset.name) changes a photo that has it already")
            }
            try grouped(undo) { try applyTrialAndWait(lib) }
            let tried = try edits(lib)
            guard tried.allSatisfy({ $1.repairs == before[$0]?.repairs }) else { throw Failure("\(preset.name) changed a repair") }
            if round == 2 { lib.cancelPresentation(); break }
            undo.undo()
            guard try edits(lib) == before else { throw Failure("Undo after \(preset.name)") }
            grouped(undo) { lib.apply(preset, to: lib.selected) }
            let applied = try edits(lib)
            for photo in items where tried[photo.id] != applied[photo.id] {
                throw Failure("Try saves other edits than Apply for \(preset.name) on \(photo.name)")
            }
        }
        undo.undo()
        undo.removeAllActions()
    }
}

/// The way through Try with the mouse and the keyboard.
@MainActor func checkTrialScreen(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    guard let sample = Bundle.main.url(forResource: "howe-ridge", withExtension: "jpg") else { throw Failure("No sample photo") }
    let folder = root.appending(path: "Try screen"), data = try Data(contentsOf: sample)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let project = try Project.fixture(at: folder.appending(path: "Project"))
    let photos = try (0..<4).map { i in
        let url = folder.appending(path: "photo-\(i).jpg")
        try (data + Data([UInt8(i)])).write(to: url)
        return try workspacePhoto(url, bytes: data + Data([UInt8(i)]), width: 1600, height: 1067)
    }
    try project.save(photos)
    // An edited RAW whose drive is away. Only its unedited picture is saved.
    var away = try workspacePhoto(folder.appending(path: "away.dng"), bytes: Data([9]), width: 1600, height: 1067)
    away.edits = away.initialEdits
    let lib = try Library(project: project)
    guard let unedited = lib.viewer.engineProxy(away) else { throw Failure("Missing preview name") }
    try data.write(to: unedited)
    away.edits.exposure = 0.5
    away.edits.contrast = 1.2
    // A RAW that opens nowhere, with the picture from its camera.
    let noise = Data("no picture".utf8), damaged = folder.appending(path: "damaged.dng")
    try noise.write(to: damaged)
    var broken = try workspacePhoto(damaged, bytes: noise, width: 1600, height: 1067)
    broken.edits = broken.initialEdits
    guard let camera = lib.viewer.engineProxy(broken) else { throw Failure("Missing preview name") }
    try data.write(to: camera)
    try project.save([away, broken])
    let library = try Library(project: project), undo = UndoManager()
    library.personal = PersonalPresets(root: folder.appending(path: "Presets"))
    var lighter = Edits(), darker = Edits()
    (lighter.exposure, darker.exposure) = (0.5, -0.5)
    _ = try library.personal.store.save(name: "Dark", folder: "Studio", edits: darker, raw: false, groups: [.exposure])
    _ = try library.personal.store.save(name: "Light", folder: "Studio", edits: lighter, raw: false, groups: [.exposure])
    library.personal.reload()
    try waitFor("The presets were not read") { library.personal.presets.count == 2 }
    library.select(library.visible[0])
    library.selectAll()
    let stage = try Stage(library), window = stage.window, spoken = stage.spoken
    defer { stage.close() }
    library.undo = undo
    let before = try edits(library), chosen = library.selected, current = library.current
    let down = (UInt16(125), "\u{f701}"), up = (UInt16(126), "\u{f700}"), arrow: NSEvent.ModifierFlags = [.numericPad, .function]
    func untouched(_ what: String) throws {
        guard !undo.canUndo, try edits(library) == before else { throw Failure("\(what) saved an edit") }
    }
    func open() throws -> PresetTrial {
        try waitFor("There is no Try") { window.convertFromScreen(spoken.frame("Try")).width > 0 }
        try stage.click("Try")
        guard let session = library.presetTrial else { throw Failure("A click on Try does nothing") }
        try waitFor("The presets are not on screen") { spoken.contains("Current") }
        try stage.someoneHasKeys(after: "Try")
        return session
    }
    func closed(_ what: String) throws {
        guard library.presetTrial == nil, library.selected == chosen, library.current == current else { throw Failure("\(what) lost the selection or stays in Try") }
        try untouched(what)
    }

    // With a preset, and below without: the presets take the keyboard over from the photo.
    try stage.photoHasKeys(after: "The start")
    library.tryPreset(library.personal.presets.first { $0.name == "Dark" })
    guard let chosenFirst = library.presetTrial else { throw Failure("Try does not open with a preset") }
    try stage.someoneHasKeys(after: "Try with a preset")
    try stage.key(down.0, down.1, arrow)
    try waitFor("Down does not go on from the chosen preset: \(stage.state)") { chosenFirst.showing?.name == "Light" }
    try stage.key(53, "\u{1b}")
    try closed("Escape with a preset")

    // Down from Current, back up, and Escape.
    var session = try open()
    try stage.key(down.0, down.1, arrow)
    try waitFor("Down does not show the first preset: \(stage.state)") { session.showing?.name == "Dark" && !session.plan.isEmpty }
    guard session.pinned == nil, !session.summary.can_apply else { throw Failure("An arrow key already keeps the preset") }
    try stage.key(down.0, down.1, arrow)
    try waitFor("Down does not show the next preset") { session.showing?.name == "Light" && !session.plan.isEmpty }
    try stage.key(up.0, up.1, arrow)
    try stage.key(up.0, up.1, arrow)
    guard session.showing == nil else { throw Failure("Up does not go back to Current") }
    try stage.key(36, "\r", .command)
    try untouched("⌘Return without a preset")
    try stage.key(53, "\u{1b}")
    try closed("Escape")

    // Until the preset is drawn, the photo is dimmed. Its old look is not the preset’s.
    session = try open()
    /// The brightness of points in the photo's tile, which are given from the tile's place in the window.
    func light(_ photo: Photo, at points: (CGRect) -> [CGPoint]) throws -> [Double] {
        guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds),
              let tile = spoken.all().first(where: { spoken.label($0).hasPrefix(photo.name) }),
              let frame = (spoken.read(tile, "accessibilityFrame") as? NSValue)?.rectValue else { throw Failure("\(photo.name) is not on screen") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let place = window.convertFromScreen(frame), scale = Double(bitmap.pixelsWide) / view.bounds.width
        return points(place).compactMap { point in
            bitmap.colorAt(x: Int(point.x * scale), y: Int((view.bounds.height - point.y) * scale))?.usingColorSpace(.sRGB)
                .map { (colour: NSColor) -> Double in Double(colour.redComponent + colour.greenComponent + colour.blueComponent) / 3 }
        }
    }
    func brightness(_ photo: Photo) throws -> Double {
        let points = try light(photo) { place in
            (0..<100).map { CGPoint(x: place.minX + place.width * (0.1 + 0.02 * Double($0 % 10)), y: place.midY - place.height * 0.02 * Double($0 / 10 - 5)) }
        }
        return points.reduce(0, +) / Double(max(1, points.count))
    }
    /// Sample inside the 2 pt rim and on the mount beyond it. The Developed symbol sits on the mount.
    func marks(_ photo: Photo) throws -> (rim: Double, symbol: Double) {
        let edge = try light(photo) { place in
            [CGPoint(x: place.minX + 1, y: place.midY), CGPoint(x: place.minX + 4, y: place.midY)]
        }
        guard edge.count == 2 else { throw Failure("No rim or mount") }
        let symbol = try light(photo) { place in (0..<484).map { CGPoint(x: place.maxX - 17 + Double($0 % 22) / 2, y: place.minY + 6 + Double($0 / 22) / 2) } }
        return (edge[0], symbol.map { abs($0 - edge[1]) }.max() ?? 0)
    }
    try waitFor("Try does not show the photos as they are") {
        session.picture(broken) != nil || library.viewer.cachedPreview(broken, edge: 640) != nil
    }
    try nextTurn("The pictures are not on screen")
    let bright = try brightness(broken)
    var held = 0
    let holds = session.items.prefix(2).map { photo in
        Task { @MainActor in
            try await session.opening(photo.id) {
                held += 1
                while !Task.isCancelled { try await Task.sleep(for: .milliseconds(10)) }
            }
        }
    }
    defer { holds.forEach { $0.cancel() } }
    // While other photos are still being opened, these two have to wait, and the photo below would get in before them.
    try waitFor("Try did not start both opens") { held == 2 }
    try stage.click("Light")
    try waitFor("Nothing shows that the old look is not the preset yet") { (try? brightness(broken) < bright * 0.75) == true }
    holds.forEach { $0.cancel() }
    try waitFor("A photo stays dimmed after its turn") { (try? brightness(broken) > bright * 0.95) == true }
    try stage.click("Current")
    try waitFor("Current does not show the photos as they were") { session.pinned == nil && session.plan.isEmpty }

    // Return keeps a preset. Clicks leave photos out and take them back in.
    try stage.key(down.0, down.1, arrow)
    try stage.key(36, "\r")
    try waitFor("Return does not keep the preset") { session.pinned?.name == "Dark" && session.summary.can_apply }
    try stage.click("Light")
    try waitFor("A click does not keep the preset") { session.pinned?.name == "Light" && session.summary.can_apply }
    let tile = spoken.all().first { spoken.label($0).hasPrefix(library.visible[1].name) }
    guard let frame = tile.flatMap({ spoken.read($0, "accessibilityFrame") as? NSValue })?.rectValue else { throw Failure("The second photo is not on screen") }
    let place = window.convertFromScreen(frame), point = CGPoint(x: place.midX, y: place.midY)
    try window.click(point)
    try waitFor("A click does not leave the photo out") { session.excluded == [library.visible[1].id] }
    try window.click(point)
    try waitFor("A second click does not take the photo back in") { session.excluded.isEmpty }
    try window.click(point)
    try waitFor("A third click does not leave the photo out") { session.excluded == [library.visible[1].id] }
    guard session.reason(session.index[away.id] ?? 0) == "Offline" else { throw Failure("A photo without its drive is not called offline") }
    // It keeps the stand-in that Grid shows, and not an error.
    try waitFor("The disconnected photo has no picture") { session.picture(away)?.outdated == true || !session.failures.isEmpty }
    guard session.failures[away.id] == nil else { throw Failure("Try calls a disconnected photo broken: \(session.failures)") }

    // No photo stands out as the current one, and none is marked as developed.
    let looks = try [0, 2].map { try marks(library.visible[$0]) }
    guard library.current == library.visible[0].id, abs(looks[0].rim - looks[1].rim) < 0.01, looks.allSatisfy({ $0.symbol < 0.05 }) else {
        throw Failure("Try marks the current photo or the preset's edits: \(looks)")
    }

    // What can't be shown stays out, also after a look at another preset.
    guard let damagedIndex = session.index[broken.id] else { throw Failure("No damaged photo in Try") }
    func leftOut() -> Bool { session.reason(damagedIndex) == "Can’t be shown" && !session.positions.contains(damagedIndex) }
    try waitFor("A damaged RAW is not marked") { leftOut() }
    let included = session.summary.included
    guard let dark = library.personal.presets.first(where: { $0.name == "Dark" }) else { throw Failure("No other preset") }
    library.preview(.preset(dark))
    try waitFor("The other preset is not shown") { session.showing?.name == "Dark" && session.plan.first?.edits.exposure == -0.5 }
    guard leftOut() else { throw Failure("A damaged RAW joins the next preset") }
    library.endPreview()
    guard session.showing?.name == "Light", leftOut(), session.summary.included == included else { throw Failure("A damaged RAW joins again after a look at another preset") }

    // Another app in front, the menu keys and Quit save nothing.
    NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
    try nextTurn("Try did not notice another app")
    for (code, text) in [(UInt16(35), "p"), (23, "5"), (124, "\u{f703}"), (2, "d"), (5, "g"), (8, "c")] { try stage.key(code, text) }
    guard library.presetTrial === session, session.pinned?.name == "Light", library.current == current, !library.develop, library.comparison == nil,
          library.photos.allSatisfy({ $0.rating == 0 && $0.flag == .none }) else { throw Failure("A key left Try or marked a photo") }
    let quitting = Quitting(), projects = Projects(library: library)
    quitting.projects = projects
    guard quitting.applicationShouldTerminate(NSApplication.shared) == .terminateNow else { throw Failure("Try holds up Quit") }
    NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
    try untouched("Quitting")

    // ⌘Return applies what is on screen, once.
    try stage.key(36, "\r", .command)
    try waitFor("⌘Return does not apply") { library.presetTrial == nil }
    guard library.selected == chosen else { throw Failure("Apply changes the selection") }
    let after = try edits(library)
    guard after.filter({ $1 != before[$0] }).count == 3, after[library.visible[1].id] == before[library.visible[1].id], after[away.id] == before[away.id],
          after[broken.id] == before[broken.id], after[library.visible[0].id]?.exposure == 0.5 else { throw Failure("⌘Return applied something else than Try showed") }
    try waitFor("The Grid does not mark the current photo and its edits again") {
        guard let current = try? marks(library.visible[0]), let other = try? marks(library.visible[2]) else { return false }
        return current.rim > other.rim + 0.2 && current.symbol > 0.2 && other.symbol > 0.2
    }
    undo.undo()
    try untouched("One Undo after Apply")
    return true
}

/// A closed stack takes part with the photo that the grid shows, and nothing in Try opens or changes a stack.
@MainActor func checkTrialStacks(_ root: URL) throws -> Bool {
    guard hasSession else { return false }
    let base = root.resolvingSymlinksInPath().appending(path: "Try stacks", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: base.appending(path: "DCIM"), withIntermediateDirectories: true)
    let first = base.appending(path: "first.jpg")
    try workspaceJPEG().write(to: first)
    let files = try writeBurst(1...3, minute: 10, in: base) + writeBurst(1...3, minute: 20, in: base)
    let stage = try Stage(base.appending(path: "Project"), photo: first), lib = stage.lib, spoken = stage.spoken
    defer { stage.close() }
    lib.ingest(files, destination: nil, photographer: "")
    try waitFor("The bursts were not added") { lib.job == nil && !lib.checkingOriginals && lib.burstOffer != nil }
    lib.acceptBursts()
    lib.personal = PersonalPresets(root: base.appending(path: "Presets"))
    var lighter = Edits()
    lighter.exposure = 0.5
    _ = try lib.personal.store.save(name: "Light", folder: "Studio", edits: lighter, raw: false, groups: [.exposure])
    lib.personal.reload()
    try waitFor("The preset was not read") { lib.personal.presets.count == 1 }
    guard let open = lib.visible.first(where: { $0.name.hasPrefix("20-") }), let closed = lib.visible.first(where: { $0.name.hasPrefix("10-") }),
          lib.visible.count == 3 else { throw Failure("The bursts are not two closed stacks") }
    lib.select(open)
    try stage.photoHasKeys(after: "Stacking")
    try stage.key(1, "s")
    guard lib.stack(open.id)?.expanded == true, lib.visible.count == 5 else { throw Failure("S does not open the stack") }
    lib.selectAll()
    let undo = UndoManager()
    lib.undo = undo
    let before = try edits(lib), stacks = lib.photos.map(\.stack), names = Set(lib.visible.map(\.name))
    guard names.count == 5, names.isSuperset(of: ["first.jpg", closed.name, "20-01.jpg", "20-02.jpg", "20-03.jpg"]) else { throw Failure("Wrong selection: \(names.sorted())") }
    func same(_ what: String) throws {
        guard lib.presetTrial != nil, lib.stack(closed.id)?.expanded == false, lib.stack(open.id)?.expanded == true, lib.visible.count == 5,
              lib.photos.map(\.stack) == stacks, lib.selected.count == 5, !undo.canUndo else { throw Failure("\(what) changes a stack in Try") }
    }

    try stage.click("Try")
    try waitFor("The preset is not on screen") { spoken.contains("Light") }
    try stage.click("Light")
    guard let session = lib.presetTrial else { throw Failure("A click on Try does nothing") }
    try waitFor("The preset is not ready") { session.summary.can_apply }
    guard Set(session.items.map(\.name)) == names, session.summary.included == 5, session.hidden.photos == 2 else {
        throw Failure("Try takes \(session.items.map(\.name)) and calls \(session.hidden) hidden")
    }
    try waitFor("The count does not say what the closed stack hides: \(spoken.texts)") {
        spoken.texts.contains("5 photos") && spoken.texts.contains("2 hidden in stacks")
    }
    func tile(_ name: String) throws -> NSObject {
        guard let tile = spoken.all().first(where: { spoken.label($0).hasPrefix(name) }) else { throw Failure("\(name) is not on screen") }
        return tile
    }
    func says(_ name: String) throws -> String { try spoken.read(tile(name), "accessibilityValue") as? String ?? "" }
    guard try says(closed.name) == "Included, Top of a closed stack, 2 photos hidden", try says("20-02.jpg") == "Included" else {
        throw Failure("The tiles say \(try says(closed.name)) and \(try says("20-02.jpg"))")
    }

    // Neither the keys of the stacks nor a click on the badge.
    guard !lib.canStack else { throw Failure("The menu can change stacks in Try") }
    let keys: [(String, UInt16, String, NSEvent.ModifierFlags)] = [("S", 1, "s", []), ("⇧S", 1, "S", .shift), ("⌘G", 5, "g", .command), ("⇧⌘G", 5, "G", [.command, .shift])]
    for (name, code, text, flags) in keys {
        try stage.key(code, text, flags)
        try same(name)
    }
    guard let frame = (spoken.read(try tile(closed.name), "accessibilityFrame") as? NSValue)?.rectValue else { throw Failure("The closed stack has no place") }
    let place = stage.window.convertFromScreen(frame), badge = CGPoint(x: place.minX + 20, y: place.minY + 23 + 14)
    for left in [Set([closed.id]), []] {
        try stage.window.click(badge)
        try waitFor("A click on the badge does not belong to the photo") { session.excluded == left }
        try same("A click on the badge")
    }

    // One photo of the open stack stays out. The hidden ones were never in.
    guard let out = session.items.first(where: { $0.name == "20-02.jpg" }) else { throw Failure("No second shot") }
    session.toggle(out.id)
    try stage.key(36, "\r", .command)
    try waitFor("⌘Return does not apply") { lib.presetTrial == nil }
    let after = try edits(lib), changed = Set(lib.photos.filter { after[$0.id] != before[$0.id] }.map(\.name))
    guard changed == names.subtracting(["20-02.jpg"]), lib.photos.map(\.stack) == stacks, lib.visible.count == 5 else {
        throw Failure("Apply changes \(changed.sorted())")
    }
    undo.undo()
    guard !undo.canUndo, try edits(lib) == before, lib.photos.map(\.stack) == stacks else { throw Failure("One Undo does not take back Apply on stacks") }
    return true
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

/// Runs in the app that `checkAppMenu` starts, with its real menu. A window behind others gets no keys from macOS,
/// so each goes to the workspace and then to the menu, as it does in front.
@MainActor func checkTrialMenu(_ lib: Library, _ wait: @MainActor (String, @MainActor () -> Bool) async throws -> Void) async throws {
    @MainActor func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width >= WorkspaceLayout.minimum.width }),
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                  windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
        else { throw Failure("No key event") }
        if lib.keyboard.view?.handle?(event) == true { return }
        _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
    }
    let xmp = #"<r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:Exposure2012="+0.50"/></r:RDF>"#
    let preset = try Preset(url: Projects.home.appending(path: "Light.xmp"), data: Data(xmp.utf8), source: SG_XMP)
    guard lib.visible.count == 3, let undo = lib.undo else { throw Failure("No photos to try a preset on") }
    lib.select(lib.visible[0])
    lib.change([lib.visible[0].id]) { $0.rating = 3 }
    lib.selectAll()
    // Every click and key ends an Undo step. Nothing comes from the mouse here, so an empty event does.
    guard let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) else { throw Failure("No event") }
    NSApp.postEvent(event, atStart: false)
    try await wait("No Undo before Try") { undo.canUndo && undo.groupingLevel == 0 }
    try await lib.project.saves.drain()
    let before = try edits(lib)

    // In Try, Undo would take back what came before it.
    lib.tryPreset(preset)
    try await wait("The preset is not ready") { lib.presetTrial?.summary.can_apply == true }
    try press(6, "z", .command)
    try press(53, "\u{1b}")
    try await wait("Escape does not leave Try") { lib.presetTrial == nil }
    try await lib.project.saves.drain()
    guard lib.visible[0].rating == 3, undo.canUndo, try edits(lib) == before else { throw Failure("⌘Z in Try took back an earlier change") }

    // ⌘Z right after Apply takes it back, whole and alone.
    lib.tryPreset(preset)
    try await wait("The preset is not ready again") { lib.presetTrial?.summary.can_apply == true }
    try press(36, "\r", .command)
    try await wait("⌘Return does not apply") { lib.presetTrial == nil }
    guard lib.visible.allSatisfy({ $0.edits.exposure == 0.5 }) else { throw Failure("⌘Return applies something else") }
    var stale = lib.status == "Applied Light to 3 photos." ? [String]() : ["Apply says " + lib.status]
    try press(6, "z", .command)
    if lib.status != "Ready" { stale.append(lib.status) }
    let after = lib.visible.map { "\($0.edits.exposure) \($0.rating)" }
    try await lib.project.saves.drain()
    guard after == ["0.0 3", "0.0 0", "0.0 0"], undo.canUndo, undo.canRedo, try edits(lib) == before else {
        throw Failure("⌘Z after Apply does not take back Apply alone: \(after), Undo \(undo.canUndo), Redo \(undo.canRedo), \(lib.error ?? lib.projectWait ?? "")")
    }
    // The menu follows, for the mouse and for later.
    try await wait("The menu stays without its Undo after Try") {
        let menus = NSApp.mainMenu?.items.compactMap(\.submenu) ?? []
        menus.forEach { $0.delegate?.menuNeedsUpdate?($0) }
        return menus.flatMap(\.items).contains { $0.keyEquivalent == "z" && $0.action == Selector(("undo:")) }
    }

    // The status line says nothing about a change that Undo or Redo has taken back.
    @MainActor func step(_ says: String, _ keys: () throws -> Void) async throws {
        try keys()
        try await wait("The key does not say “\(says)” but “\(lib.status)”") { lib.status == says }
        NSApp.postEvent(event, atStart: false)
        try await wait("The step stays open") { undo.canUndo && undo.groupingLevel == 0 }
    }
    @MainActor func take(back name: String, _ flags: NSEvent.ModifierFlags = .command, leaves: String = "Ready") async throws {
        let revision = lib.historyRevision
        try press(6, flags.contains(.shift) ? "Z" : "z", flags)
        // Behind other apps macOS finds no window for the menu's own Undo and Redo.
        if lib.historyRevision == revision { if flags.contains(.shift) { undo.redo() } else { undo.undo() } }
        guard lib.historyRevision != revision else { throw Failure("Nothing to take back: \(name)") }
        if lib.status != leaves { stale.append("\(name): \(lib.status)") }
        NSApp.postEvent(event, atStart: false)
        try await wait("The step stays open") { undo.groupingLevel == 0 }
    }
    // B asks for a target once, and no longer than it takes to set one.
    let hint = "Right-click a collection and choose Set as Target Collection"
    try press(11, "b")
    if lib.status != hint { stale.append("B without a target: \(lib.status)") }
    lib.targetCollection = "Keep"
    if lib.status != "Ready" { stale.append("A new target: \(lib.status)") }
    try await step("Added 3 of 3 to Keep") { try press(11, "b") }
    try await take(back: "B")
    guard lib.visible.allSatisfy({ !$0.albums.contains("Keep") }) else { throw Failure("⌘Z does not take back B") }
    let selected = lib.selected
    try await step("3 shots in 1 stack") { try press(5, "g", .command) }
    try await take(back: "⌘G")
    guard lib.activeStack == nil else { throw Failure("⌘Z does not take back ⌘G") }
    lib.select(selected)
    try await step("3 shots in 1 stack") { try press(5, "g", .command) }
    try await step("3 shots") { try press(1, "s") }
    try await take(back: "S")
    guard lib.activeStack == nil else { throw Failure("⌘Z does not take back ⌘G after S") }
    try await take(back: "Redo", [.command, .shift])
    try await take(back: "Undo after Redo")

    // What an export says stays, also if the change came while it ran. This stands in for one that takes its time.
    lib.select(selected)
    var exporting = true
    lib.run { lib.status = "Exporting 1 of 3"; while exporting { try await Task.sleep(for: .milliseconds(10)) } }
    try await wait("Nothing is exported") { lib.status == "Exporting 1 of 3" }
    lib.targetCollection = nil
    try press(11, "b")
    if lib.status != hint { stale.append("B without a target during an export: \(lib.status)") }
    lib.targetCollection = "Keep"
    if lib.status != "Exporting 1 of 3" { stale.append("A new target during an export: \(lib.status)") }
    try await step("Added 3 of 3 to Keep") { try press(11, "b") }
    try await take(back: "B during an export", leaves: "Exporting 1 of 3")
    try await take(back: "an earlier change during an export", leaves: "Exporting 1 of 3")
    exporting = false
    try await wait("The export does not end") { lib.job == nil }
    lib.status = "Last check · 1 unavailable"
    try await take(back: "Redo after the check of originals", [.command, .shift], leaves: "Last check · 1 unavailable")
    guard stale.isEmpty else { throw Failure("The status line is wrong after Undo: " + stale.joined(separator: ", ")) }
}

/// The same recipients through every command. Check the saved edits,
/// the crop in photo pixels and whether Transform needs any extra zoom.
enum TransformCase: Int, CaseIterable {
    case turned, tilted, level, mirrored, cropped, tiltedCrop
    var tilted: Bool { self == .tilted || self == .tiltedCrop }
    var cropped: Bool { self == .cropped || self == .tiltedCrop }
}

func mirroredJPEG(_ jpeg: Data) throws -> Data {
    let data = NSMutableData()
    guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
          let out = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { throw Failure("No mirror") }
    CGImageDestinationAddImageFromSource(out, source, 0, [kCGImagePropertyOrientation: 2] as CFDictionary)
    guard CGImageDestinationFinalize(out) else { throw Failure("Could not save mirror") }
    return data as Data
}

enum TransformRun: String {
    case settings = "Transform settings", presets = "Transform presets", versions = "Transform versions"
}

@MainActor func checkTransformTransfers(_ projects: Projects, _ run: TransformRun) throws {
    try waitFor("No workspace") { !projects.busy && projects.library?.keyboard.view?.window != nil }
    let window = projects.library?.keyboard.view?.window
    window?.close()
    window?.contentView = nil
    let stage = try Stage(projects: projects)
    defer { stage.close() }
    let lib = stage.lib, photos = lib.visible
    guard photos.count == TransformCase.allCases.count + 1 else { throw Failure("Missing Transform recipients") }
    let source = photos[0], targets = Array(photos.dropFirst())
    let root = Projects.home
    let full = try transformPreset(root, "Tilt", #"c:PerspectiveRotate="-4.2" c:PerspectiveScale="116" c:PerspectiveX="-5.4""#)
    let partial = try transformPreset(root, "Scale only", #"c:PerspectiveScale="100""#)
    var tilt = Edits(), finish = FinishingEdits()
    finish.rotation = -4.2
    finish.scale = 116
    finish.offsetX = -5.4 * 0.45 * hypot(3, 2) / 2
    tilt.finishing = finish
    tilt.exposure = 1
    var portrait = Edits()
    portrait.turns = 1
    portrait.framing = CropFraming(rect: [0.125, 0.25, 0.875, 0.75], angle: 0)
    let store = PresetStore(root: root.appending(path: "Saved"))
    let crop = try store.save(name: "Portrait crop", folder: full.group, edits: portrait, groups: [.crop],
                              cropSize: CGSize(width: 1200, height: 1800))
    let own = try store.save(name: "Saved tilt", folder: full.group, edits: tilt, groups: [.rotation, .transform, .exposure])
    func menuItems() -> [NSMenuItem] {
        let menus = NSApp.mainMenu?.items.compactMap(\.submenu) ?? []
        for menu in menus { menu.delegate?.menuNeedsUpdate?(menu) }
        return menus.flatMap(\.items)
    }
    func menu(_ name: String) throws {
        guard let item = menuItems().first(where: { $0.title == name }), let owner = item.menu, item.isEnabled else {
            throw Failure("No \(name) command")
        }
        owner.performActionForItem(at: owner.index(of: item))
        try nextTurn(name)
    }
    func undo() throws {
        let event = try stage.keyEvent(6, "z", .command)
        if try stage.window.handles(event, in: lib) { return }
        // Behind other apps the Edit menu has no key window to target.
        guard let item = menuItems().first(where: { $0.action == Selector(("undo:")) }), let menu = item.menu else {
            throw Failure("No Undo command")
        }
        let target = item.target
        defer { item.target = target }
        item.target = stage.window
        guard menu.performKeyEquivalent(with: event) else { throw Failure("Undo did not receive ⌘Z") }
    }
    var problems = [String]()
    func rectangle(_ edits: Edits) throws -> CropFrame {
        let size = edits.turns % 2 == 0 ? CGSize(width: 1800, height: 1200) : CGSize(width: 1200, height: 1800)
        let fits = try edits.withEngineSettings(edge: 0, geometryOnly: true) { sg_manual_fits(size.width, size.height, $0) }
        if !fits { problems.append("Would zoom in at turn \(edits.turns) with Scale \(edits.finishing?.scale ?? 100)") }
        return edits.cropFrame(photo: size)
    }
    lib.select(source)
    // These transfers use the left sidebar and the Sync controls. Leave the
    // strip and unrelated sliders out of each change of selection.
    if lib.workspace.strip { lib.send(.strip) }
    for name in ["Basic", "Grain"] { lib.panels.open[name] = false }
    if !lib.develop { try stage.click("Develop") }
    menuStep("Open Presets")
    // The opening scan replaces this list when it finishes.
    try waitFor("Presets did not finish loading") { !lib.scanning }
    lib.presets = [full, partial, own, crop]
    try nextTurn("Presets")
    if !stage.spoken.contains(full.name) { try stage.click("Presets") }
    try waitFor("No tilt preset") { stage.spoken.contains(full.name) }
    enum Route: CaseIterable {
        case saved, scale, xmp, paste, sync, menu, previous, crop, savedTrial, trial, cropTrial, turn, turnInCrop
        case snapshot, copy, autoSync, catalogue

        var run: TransformRun {
            switch self {
            case .scale, .paste, .sync, .menu: .settings
            case .saved, .xmp, .crop, .savedTrial, .trial, .cropTrial: .presets
            case .previous, .turn, .turnInCrop, .snapshot, .copy, .autoSync, .catalogue: .versions
            }
        }
    }
    let states = TransformCase.allCases
    var compared = [Route: [Edits]]()
    func initial(_ state: TransformCase) -> Edits {
        var value = Edits()
        if state == .turned { value.turns = 1 }
        if state.tilted { value.finishing = finish }
        if state.cropped { value.framing = CropFraming(rect: [0.2, 0.25, 0.8, 0.75], angle: 0) }
        return value
    }
    for route in Route.allCases where route.run == run {
        menuStep("Transform · \(route)")
        lib.autoSync = false
        lib.status = "Ready"
        lib.select(source)
        lib.selectAll()
        let turning = route == .turn || route == .turnInCrop
        lib.change { photo in
            let state = targets.firstIndex(where: { $0.id == photo.id }).map { states[$0] }
            photo.edits = state.map(initial) ?? (turning ? Edits() : tilt)
            if route == .autoSync && state?.tilted != true {
                var zoom = FinishingEdits()
                zoom.scale = 116
                photo.edits.finishing = zoom
            }
            if route == .snapshot, let state {
                photo.snapshots = [.init(name: "Restore \(state)", edits: photo.edits)]
                photo.edits = Edits()
                photo.edits.exposure = -1
            }
        }
        try nextTurn("Set up \(route)")
        // This loop runs inside one app event. Undo must not include fixture setup.
        lib.undo?.removeAllActions()
        let before = try edits(lib)
        let ids = Set(targets.map(\.id))
        switch route {
        case .paste, .sync, .menu:
            if route == .menu { try menu("Copy Settings…") }
            else { try stage.click(route == .sync ? "Sync…" : "Copy…") }
            try stage.click("Modified")
            try stage.click(route == .sync ? "Sync" : "Copy")
            if route != .sync {
                _ = lib.select(ids)
                try nextTurn("Paste recipients")
                try stage.click("Auto Sync")
                if route == .menu { try menu("Paste Settings") } else { try stage.click("Paste") }
            }
        case .previous:
            for target in targets {
                lib.select(source)
                lib.select(target)
                try nextTurn("Previous recipient")
                try stage.key(9, "v", [.command, .option])
            }
        case .snapshot, .copy:
            for (state, target) in zip(states, targets) {
                lib.select(target)
                try nextTurn("Version \(state)")
                if route == .copy {
                    guard let original = lib.active, original.id == target.id, original.edits == initial(state) else {
                        throw Failure("Wrong source for \(state): \(stage.state), \(lib.active?.edits.turns ?? -1)")
                    }
                    try menu("Create Virtual Copy")
                    guard let copy = lib.active, copy.virtualCopy != nil, copy.url == target.url,
                          let actual = try edits(lib)[copy.id], actual == original.edits,
                          try rectangle(actual) == rectangle(original.edits) else {
                        throw Failure("Wrong virtual copy of \(state): \(stage.state), \(lib.active?.edits.turns ?? -1), \(lib.error ?? "")")
                    }
                    try undo()
                    try nextTurn("Undo virtual copy")
                    guard try edits(lib) == before else { throw Failure("Undo changed the originals or kept a copy of \(state)") }
                } else {
                    let name = "Restore \(state)"
                    if !stage.spoken.contains(name) { try stage.click("Snapshots") }
                    try waitFor("No \(name)") { stage.spoken.contains(name) }
                    try stage.click(name)
                }
            }
        case .turn, .turnInCrop:
            try stage.click("Auto Sync")
            if route == .turnInCrop { try stage.key(15, "r") }
            try stage.key(30, "]", .command)
            if route == .turnInCrop { try stage.key(36, "\r") }
            guard lib.active?.edits.turns == 1 else { throw Failure("Turn missed the active photo") }
        case .catalogue:
            let folder = root.appending(path: "Import")
            var sql = ""
            for state in states {
                let id = state.rawValue + 1
                let orientation = state == .turned ? "BC" : state == .mirrored ? "BA" : "AB"
                let axis = state == .turned ? "Y" : "X"
                let transform = state.tilted || state == .turned ? ", PerspectiveRotate=-4.2, PerspectiveScale=116, Perspective\(axis)=-5.4" : ""
                // Binary fractions keep the comparison exact through the catalogue's sensor conversion.
                let frame = switch state {
                case .cropped: ", HasCrop=true, CropLeft=0.1875, CropRight=0.8125, CropBottom=0.75"
                case .tiltedCrop: ", HasCrop=true, CropLeft=0.1875, CropTop=0.25, CropRight=0.8125"
                default: ""
                }
                sql += """
                  UPDATE Adobe_images SET orientation='\(orientation)' WHERE id_local=\(id);
                  INSERT INTO Adobe_imageDevelopSettings VALUES
                    (1,NULL,0,0,NULL,\(id),'s={ProcessVersion="15.4", Exposure2012=1\(transform)\(frame)}');
                  """
            }
            let classic = try classicFixture(folder, count: states.count, edits: sql)
            let mirror = folder.appending(path: "DCIM/10-0\(TransformCase.mirrored.rawValue + 1).jpg")
            try mirroredJPEG(Data(contentsOf: mirror)).write(to: mirror)
            try stage.importClassic(classic, "Import \(states.count) photos")
        case .trial, .savedTrial, .cropTrial:
            _ = lib.select(ids)
            try nextTurn("Try recipients")
            try stage.click("Try")
            try waitFor("No Try") { stage.spoken.contains("Current") && lib.presetTrial != nil }
            try stage.click(route == .trial ? full.name : route == .cropTrial ? crop.name : own.name)
            try waitFor("No Apply") { lib.presetTrial?.summary.can_apply == true }
            guard let notice = lib.presetTrial?.partial else { throw Failure("No warning before Apply") }
            try stage.key(36, "\r", .command)
            try waitFor("Try stayed open") { lib.presetTrial == nil }
            menuStep("After Apply · \(lib.status)")
            try waitFor("Apply hid “\(notice)” behind “\(lib.status)”") { stage.spoken.texts.contains(notice) }
        case .autoSync:
            // Reset just Scale on the active photo. Only one recipient
            // needs its existing Scale to keep its rotation and offset.
            try stage.click("Auto Sync")
            lib.panels.open["Transform"] = true
            try waitFor("Transform did not open") { stage.spoken.contains("Guides…") }
            // Reset in the footer would reset every edit. Click the
            // button in the same row as Guides.
            let guides = stage.spoken.frame("Guides…")
            let frames = stage.spoken.all().filter { stage.spoken.label($0) == "Reset" }.compactMap {
                (stage.spoken.read($0, "accessibilityFrame") as? NSValue)?.rectValue
            }
            guard let reset = frames.first(where: { abs($0.midY - guides.midY) < 2 }) else {
                throw Failure("No Transform reset beside \(guides): \(frames)")
            }
            let frame = stage.window.convertFromScreen(reset)
            try stage.window.click(CGPoint(x: frame.midX, y: frame.midY))
            guard lib.autoSync, lib.active?.id == source.id, (lib.active?.edits.finishing?.scale ?? 100) == 100 else {
                throw Failure("Transform reset at \(frame) missed: \(stage.state)")
            }
        case .xmp, .saved, .scale, .crop:
            _ = lib.select(ids)
            try nextTurn("Preset recipients")
            try stage.click("Auto Sync")
            let preset = route == .saved ? own.name : route == .scale ? partial.name : route == .crop ? crop.name : full.name
            try waitFor("No \(preset) after Auto Sync") { lib.autoSync && stage.spoken.frame(preset).width > 0 }
            try stage.click(preset)
        }
        try nextTurn("Save \(route)")
        let saved = try edits(lib)
        menuStep("\(route) · \(lib.status)")
        let recipients = route == .catalogue ? lib.photos.filter { $0.classicNote != nil }.sorted { $0.name < $1.name } : targets
        guard recipients.count == states.count else { throw Failure("Missing \(route) recipients") }
        var results = [Edits]()
        for (state, target) in zip(states, recipients) {
            var expected = initial(state)
            switch route {
            case .previous: expected = tilt
            case .snapshot, .copy, .autoSync: break
            case .turn, .turnInCrop:
                if !state.tilted { expected.turns += 1 }
            case .crop, .cropTrial:
                if !state.tilted {
                    expected.turns = 1
                    expected.framing = CropFraming(rect: [0.25, 0.125, 0.75, 0.875], angle: 0, sensorOrientation: 1)
                }
            case .scale, .catalogue:
                expected.exposure = 1
                if route == .catalogue && state.cropped {
                    let box = state == .cropped ? [0.1875, 0, 0.8125, 0.75] : [0.1875, 0.25, 0.8125, 1]
                    expected.framing = CropFraming(rect: box, angle: 0, sensorOrientation: 1)
                }
            default:
                expected.exposure = 1
                if state != .turned {
                    expected.finishing = finish
                    if state == .mirrored && [.xmp, .trial].contains(route) {
                        expected.finishing?.rotation = 4.2
                        expected.finishing?.offsetX = -finish.offsetX
                    }
                }
            }
            guard let actual = saved[target.id] else { throw Failure("Missing \(route) \(state)") }
            results.append(actual)
            let actualBox = try rectangle(actual), expectedBox = try rectangle(expected)
            if actual != expected || actualBox != expectedBox {
                let difference = "\(route) \(state): \(actual.turns), \(actual.framing?.rect ?? []), \(actualBox), \(lib.status)"
                menuStep(difference)
                problems.append(difference)
            }
        }
        compared[route] = results
        let names = route == .scale || route == .autoSync ? ["Scale"] :
            turning || route == .crop || route == .cropTrial ? ["Crop"] : ["Rotate", "Scale", "X"]
        if route == .catalogue {
            let skipped = recipients[0].classicNote?.skipped ?? []
            if !["Rotate", "Scale", "Y"].allSatisfy(skipped.contains) { problems.append("Classic omission: \(skipped)") }
        } else if ![.previous, .snapshot, .copy].contains(route) && !names.allSatisfy(lib.status.contains) {
            problems.append("\(route) omission: \(lib.status)")
        }
        if turning {
            let missed = zip(states, targets).filter { $0.0.tilted }.map { $0.1.name }
            if !lib.status.contains("2 of 6 files") || !missed.allSatisfy(lib.status.contains) {
                problems.append("\(route) recipients: \(lib.status)")
            }
        }
        if turning || [.crop, .cropTrial, .trial, .savedTrial].contains(route) {
            try undo()
            try nextTurn("Undo \(route)")
            if try edits(lib) != before { problems.append("One Undo did not restore \(route)") }
        }
    }
    for (direct, other) in [(Route.saved, Route.savedTrial), (.xmp, .trial), (.crop, .cropTrial), (.turn, .turnInCrop)] where direct.run == run {
        if compared[direct] != compared[other] { problems.append("\(direct) and \(other) disagree") }
    }
    if !problems.isEmpty { throw Failure(problems.joined(separator: "\n")) }
}
