import Foundation
@testable import Flowstate
import Grain
import SwiftUI

/// Masking from the pointer to the catalogue: what each drag, key and copy saves.
@MainActor func checkMasks(_ root: URL) throws {
    try checkMaskCorners()
    try checkLimitGestures(root)
    let catalogue = try Catalogue.fixture(at: root.appending(path: "Masks"))
    var photos = try (0..<3).map { try workspacePhoto(root.appending(path: "mask-\($0).jpg"), bytes: Data([UInt8($0 + 40)]), width: 600, height: 400) }
    let exposure = MaskSlider.all.first { $0.name == "Exposure" }!.id, contrast = MaskSlider.all.first { $0.name == "Contrast" }!.id
    let newer = MaskRecord(json: #"{"version":9,"made":"later"}"#)
    photos[2].edits.masks = newer
    var copy = photos[0]
    copy.virtualCopy = "proof"
    photos.append(copy)
    try catalogue.save(photos)
    let lib = try Library(catalogue: catalogue)
    let undo = UndoManager(), session = lib.masks, size = CGSize(width: 600, height: 400)
    undo.groupsByEvent = false
    lib.undo = undo
    for photo in photos { session.learnFrame(of: photo, portrait: false) }
    lib.select(photos[0])
    func fail(_ step: String) -> Failure { Failure("Masks: \(step)") }
    func masks(_ index: Int) throws -> MaskRecord? { try catalogue.savedPhotos().first { $0.id == photos[index].id }?.edits.masks }
    func items(_ index: Int) throws -> [MaskItem] { try masks(index).map { try MaskSet($0).items(width: 600, height: 400) } ?? [] }
    func key(_ input: String, _ modifiers: NSEvent.ModifierFlags = []) throws {
        guard let action = WorkspaceShortcut.resolve(input, modifiers: modifiers, develop: lib.develop, single: true,
                                                     cropping: lib.cropTool, masking: lib.masking) else { throw fail("key \(input)") }
        undo.beginUndoGrouping()
        _ = lib.send(action)
        undo.endUndoGrouping()
    }
    func group(_ body: () -> Void) {
        undo.beginUndoGrouping()
        body()
        undo.endUndoGrouping()
    }
    func drag(_ from: CGPoint, _ to: CGPoint, release: Bool = true) throws {
        guard session.press(at: from, in: size) else { throw fail("press") }
        for step in 1...5 {
            let t = CGFloat(step) / 5
            session.pull(to: CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), in: size, shift: false)
        }
        if release { group { session.release() } }
    }

    // Straight from the Library, as with R and W.
    try key("m")
    guard lib.develop, lib.masking, session.pending?.radial == false else { throw fail("M opens Masking") }
    guard session.press(at: CGPoint(x: 9, y: 9), in: size) else { throw fail("press") }
    session.release()
    guard try masks(0) == nil, session.pending != nil else { throw fail("a click drew a gradient") }
    try drag(CGPoint(x: 300, y: 40), CGPoint(x: 300, y: 200), release: false)
    guard session.overlayShown, try masks(0) == nil else { throw fail("a drag saved before it ended") }
    _ = lib.send(.escape)
    guard lib.masking, session.items.isEmpty, session.pending != nil, lib.draft == nil else { throw fail("Escape during a drag") }
    try drag(CGPoint(x: 300, y: 40), CGPoint(x: 300, y: 200), release: false)
    guard session.cancelDrag(), !session.cancelDrag(), lib.draft == nil else { throw fail("calling off a drag") }
    // A drag belongs to the photo it started on.
    try drag(CGPoint(x: 300, y: 40), CGPoint(x: 300, y: 200), release: false)
    group { lib.select(photos[1]) }
    guard lib.draft == nil else { throw fail("a drag followed the next photo") }
    session.pull(to: CGPoint(x: 100, y: 100), in: size, shift: false)
    session.release()
    guard lib.draft == nil, try masks(0) != nil, try masks(1) == nil else { throw fail("a drag moved to another photo") }
    undo.undo()
    lib.select(photos[0])
    session.arm(radial: false)
    try drag(CGPoint(x: 300, y: 40), CGPoint(x: 300, y: 200))
    guard try items(0).count == 1, session.pending == nil else { throw fail("drawing a linear gradient") }
    let drawn = try masks(0)
    session.arm(radial: true, part: .subtract)
    try drag(CGPoint(x: 450, y: 300), CGPoint(x: 520, y: 360))
    guard try items(0)[0].parts.map(\.combine) == [.add, .subtract], session.selectedPartIndex == 1 else { throw fail("subtracting a radial gradient") }
    undo.undo()
    guard try masks(0) == drawn else { throw fail("one Undo step per gradient") }
    undo.redo()

    // A slider hides the overlay and is one step however often it reports.
    session.slide(exposure, 0.4)
    session.slide(exposure, 1.2)
    guard !session.overlayShown else { throw fail("the overlay covers the photo while a slider moves") }
    group { session.finishSlider() }
    guard try items(0)[0].values[exposure] == 1.2, session.selectedPartIndex == 1 else { throw fail("slider") }
    undo.undo()
    guard try items(0)[0].values[exposure] == 0, session.items[0].parts.count == 2 else { throw fail("slider Undo") }
    undo.redo()

    // + and − move the mask's slider, never one of the hidden panels.
    let hidden = AdjustmentTarget(name: "Basic/Exposure", value: .constant(0), scale: SliderScale(-5...5, digits: 2))
    let shown = AdjustmentTarget(name: "Masking/Contrast", value: Binding(get: { session.selected?.values[contrast] ?? 0 }, set: { session.slide(contrast, $0) }),
                                 scale: SliderScale(-100...100, digits: 0))
    guard hidden.available(in: lib) == nil, let shown = shown.available(in: lib) else { throw fail("+ and − reach a hidden slider") }
    group { shown.step(1, coarse: false, fine: false, in: lib) }
    session.toggleOverlay()
    guard try items(0)[0].values[contrast] > 0, session.overlayShown else { throw fail("+ on a mask slider") }
    session.toggleOverlay()
    undo.undo()

    // Delete takes the selected gradient, never the photo's rating or place in the Library.
    try key("'")
    guard try items(0)[0].parts[1].invert else { throw fail("invert key") }
    try key("\u{7f}")
    guard try items(0)[0].parts.count == 1 else { throw fail("Delete key") }
    try key("\u{f700}")
    group { session.send(.duplicate(mask: 0)) }
    try key("\u{f700}", .option)
    guard try items(0).map(\.name) == ["Mask 1 copy", "Mask 1"], session.selectedIndex == 0 else { throw fail("reorder key") }
    try key("\u{f701}")
    guard session.selectedIndex == 1, lib.current == photos[0].id else { throw fail("Down key") }
    try key("\r")
    guard session.renaming == session.selected?.id else { throw fail("rename key") }
    session.renaming = nil
    let source = try masks(0)

    // Copy, Sync and Previous carry masks, except onto a record from a newer version.
    guard lib.active?.copyGroups.contains(.masks) == false else { throw fail("masks copy without being chosen") }
    lib.beginSettings(.copySettings)
    lib.confirmSettings([.masks])
    for index in [1, 2] {
        lib.select(photos[index])
        group { lib.paste() }
    }
    guard try masks(1) == source, try masks(2) == newer else { throw fail("Paste") }
    lib.select(photos[0])
    lib.select(photos[2])
    group { lib.applyPrevious() }
    guard try masks(2) == newer else { throw fail("Previous") }
    // Reset takes every mask with it, and one Undo brings back the same bytes.
    for index in [2, 0] {
        lib.select(photos[index])
        let before = try masks(index)
        guard let photo = lib.active, photo.id == photos[index].id else { throw fail("Reset") }
        group { lib.commit(photo, Edits(), reset: true) }
        guard before != nil, try masks(index) == nil else { throw fail("Reset") }
        undo.undo()
        guard try masks(index)?.json == before?.json else { throw fail("Undo after Reset") }
    }
    lib.select(photos[2])
    guard session.newer, session.items.isEmpty else { throw fail("a newer record offered for editing") }
    session.arm(radial: false)
    guard session.pending == nil else { throw fail("a newer record accepted a gradient") }

    // Auto Sync sends the one slider, not the other photo's own changes.
    lib.select(photos[1])
    group { session.send(.enable(mask: 0)) }
    lib.select(photos[0])
    lib.selected = Set(photos.map(\.id))
    lib.autoSync = true
    session.select(mask: session.items[0].id)
    session.slide(contrast, 30)
    group { session.finishSlider() }
    guard try items(0)[0].values[contrast] == 30, try items(1)[0].values[contrast] == 30, try !items(1)[0].enabled, try items(0)[0].enabled,
          try masks(2) == newer else { throw fail("Auto Sync") }
    undo.undo()
    guard try items(1)[0].values[contrast] == 0 else { throw fail("Auto Sync Undo") }
    lib.autoSync = false

    // A virtual copy shares the original, never its masks.
    let master = try masks(0)
    lib.select(photos[3])
    guard master != nil, session.items.isEmpty else { throw fail("a virtual copy shows its master's masks") }
    session.arm(radial: true)
    try drag(CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 160))
    let proof = try masks(3)
    guard try items(3).count == 1, try masks(0) == master else { throw fail("drawing on a virtual copy") }
    lib.select(photos[0])
    try key("\u{7f}")
    guard try masks(0) != master, try masks(3) == proof else { throw fail("deleting on the master of a virtual copy") }
    undo.undo()

    // A preset's masks join the drawn ones, and one Undo takes them away again.
    let file = root.appending(path: "Masks.xmp")
    try Data(#"""
    <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><r:Description xmlns:c="http://ns.adobe.com/camera-raw-settings/1.0/" c:Exposure2012="0.5">
      <c:MaskGroupBasedCorrections><r:Seq><r:li c:What="Correction" c:CorrectionName="Sky" c:LocalExposure2012="-0.25"><c:CorrectionMasks><r:Seq>
        <r:li c:What="Mask/Gradient" c:ZeroX="0.5" c:ZeroY="0.6" c:FullX="0.5" c:FullY="0.1"/></r:Seq></c:CorrectionMasks></r:li></r:Seq></c:MaskGroupBasedCorrections>
    </r:Description></r:RDF>
    """#.utf8).write(to: file)
    guard let preset = Preset.discover(in: [file]).presets.first else { throw fail("reading a preset") }
    let own = try items(0).map(\.name), edits = lib.active?.edits
    group { lib.change { preset.apply(to: &$0) } }
    guard try items(0).map(\.name) == own + ["Sky"], lib.active?.edits.exposure == 0.5 else { throw fail("a preset on a photo with masks") }
    undo.undo()
    guard try masks(0) == master, lib.active?.edits == edits else { throw fail("Undo after a preset") }

    // A photo stored on its side, as a Lightroom catalogue brings it in, next to one that is not. After a
    // preset, Auto Sync, Sync and Paste the shared masks are in the same place on both as you see them.
    var mixed = try (0..<2).map { try workspacePhoto(root.appending(path: "mixed-\($0).jpg"), bytes: Data([UInt8($0 + 60)]), width: 600, height: 400) }
    let side = MaskRecord(json: #"{"version":1,"orientation":6,"masks":[{"id":"own","name":"Own","components":[{"id":"a","shape":{"linear":{"start":[0.1,0.5],"end":[0.4,0.5]}}}]}]}"#)
    mixed[1].edits.masks = side
    try catalogue.afterSaves().save(mixed)
    let pair = try Library(catalogue: catalogue)
    for photo in mixed { pair.masks.learnFrame(of: photo, portrait: false) }
    /// Where each mask's gradient starts and ends on the picture you see.
    func places(_ index: Int) throws -> [String: [CGPoint]] {
        guard let photo = try catalogue.savedPhotos().first(where: { $0.id == mixed[index].id }), let record = photo.edits.masks else { return [:] }
        return Dictionary(uniqueKeysWithValues: try MaskSet(record).items(width: 600, height: 400).map { item in
            guard let gradient = item.parts.first?.gradient, let marks = MaskFrame(photo).marks(gradient, in: size) else { throw fail("reading a place") }
            return (item.name, marks.ends)
        })
    }
    func together(_ step: String, _ names: [String], own: Bool) throws {
        let flat = try places(0), turned = try places(1)
        guard flat.keys.sorted() == names, turned.keys.sorted() == (own ? names + ["Own"] : names).sorted(),
              names.allSatisfy({ zip(flat[$0]!, turned[$0]!).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) < 0.01 } }) else {
            throw fail("\(step) between a turned photo and another: \(flat) and \(turned)")
        }
    }
    func move(_ from: CGPoint, _ to: CGPoint) throws {
        guard pair.masks.press(at: from, in: size) else { throw fail("press") }
        for t in [0.5, 1] { pair.masks.pull(to: CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), in: size, shift: false) }
        pair.masks.release()
    }
    let ownPlace = try places(1)["Own"]!
    pair.select(mixed[0])
    guard let open = WorkspaceShortcut.resolve("m", modifiers: [], develop: pair.develop, single: true, cropping: false, masking: false) else { throw fail("M") }
    _ = pair.send(open)
    pair.selected = Set(mixed.map(\.id))
    pair.change { preset.apply(to: &$0) }
    try together("a preset", ["Sky"], own: true)
    pair.autoSync = true
    pair.masks.arm(radial: false)
    try move(CGPoint(x: 120, y: 120), CGPoint(x: 420, y: 240))
    try together("drawing with Auto Sync", ["Mask 1", "Sky"], own: true)
    let sky = try places(0)["Sky"]!
    pair.masks.select(mask: pair.masks.items.first { $0.name == "Sky" }!.id)
    try move(CGPoint(x: (sky[0].x + sky[1].x) / 2, y: (sky[0].y + sky[1].y) / 2), CGPoint(x: 200, y: 300))
    guard try places(0)["Sky"] != sky, try places(1)["Own"] == ownPlace else { throw fail("Auto Sync moved the wrong mask") }
    try together("moving with Auto Sync", ["Mask 1", "Sky"], own: true)
    pair.autoSync = false
    pair.beginSettings(.syncSettings)
    pair.confirmSettings([.masks])
    try together("Sync", ["Mask 1", "Sky"], own: true)
    pair.select(mixed[1])
    pair.change { $0.edits.masks = side }
    pair.beginSettings(.copySettings)
    pair.confirmSettings([.masks])
    pair.select(mixed[0])
    pair.paste()
    let pasted = try places(0), kept = try places(1)
    guard pasted["Own"] == ownPlace, pasted.count == 3, kept == ["Own": ownPlace] else { throw fail("Paste from a turned photo: \(pasted) and \(kept), not \(ownPlace) \(pair.error ?? "")") }

    // Moving to another photo finishes a drag on the original. The late release is inert.
    lib.select(photos[0])
    let before = try [masks(0), masks(1)]
    session.arm(radial: true)
    try drag(CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 160), release: false)
    group { lib.select(photos[1]) }
    session.pull(to: CGPoint(x: 220, y: 180), in: size, shift: false)
    group { session.release() }
    guard try masks(0) != before[0], try masks(1) == before[1] else { throw fail("a drag reached another photo") }
    try key("\u{1b}")
    if lib.masking { try key("\u{1b}") }
    guard lib.develop, !lib.masking else { throw fail("Escape") }

    // Undo and History decode JSON records. The selection itself is stored
    // separately in the project and must still be usable after restoring.
    lib.select(photos[0])
    let subject = try [Float(1), 0, 1, 0].withUnsafeBufferPointer {
        try MaskSet.subject(nil, mask: nil, combine: .add, width: 2, height: 2, pixels: $0, stride: 2).record
    }
    group { lib.change { $0.edits.masks = subject } }
    undo.undo()
    undo.redo()
    guard lib.error == nil, lib.active?.edits.masks?.hasSubject == true else { throw fail("Redo lost the Subject selection") }
    group { lib.change { $0.edits.masks = nil } }
    guard let step = lib.history(photos[0].id)?.first, let active = lib.active else { throw fail("missing History") }
    group { lib.restoreStep(step, on: active) }
    guard lib.active?.edits.masks?.hasSubject == true, try masks(0) == subject else { throw fail("History lost Subject") }
    let unchanged = try masks(1)
    lib.selected = [photos[0].id, photos[1].id]
    lib.beginSettings(.syncSettings)
    group { lib.confirmSettings([.masks]) }
    guard try masks(1) == unchanged else { throw fail("Sync replaced another photo’s selection with Subject") }
    lib.beginSettings(.copySettings)
    lib.confirmSettings([.masks])
    lib.select(photos[1])
    group { lib.paste() }
    guard try masks(1) == unchanged else { throw fail("Paste replaced another photo’s selection with Subject") }
}

/// A zero-sample Colour is a pending pick. Until the first sample the
/// catalogue still holds Off (or the previous Brightness), even on Escape.
@MainActor private func checkLimitGestures(_ root: URL) throws {
    let mask = MaskRecord(json: #"{"version":1,"masks":[{"id":"shared","components":[]}]}"#)
    let red: [Float] = [207, 35, 21], blue: [Float] = [25, 19, 201]
    func colour(_ picks: [[Float]], _ width: Double = 50) -> MaskLimit {
        var value = MaskLimit()
        value.picks = picks
        value.width = width
        return value
    }
    let one = colour([red]), pair = colour([red, blue]), own = colour([blue], 72)
    let full = colour([blue, red, blue, red, blue], 72), fewer = colour([blue, blue, red, blue], 72)
    var light = MaskLimit()
    light.low = 24
    let bright = MaskLimit(), added = colour([blue, red], 72)
    // Off, Brightness, pending Colour (0), one, five, matching last, missing mask.
    let initial: [MaskLimit?] = [nil, light, nil, own, full, one, nil]
    let first: [MaskLimit?] = [one, one, one, added, full, colour([red, red]), nil]
    let removed: [MaskLimit?] = [nil, light, nil, own, fewer, one, nil]
    let steps: [(String, MaskLimit?, MaskLimit?, [MaskLimit?])] = [
        ("Colour from Off", nil, one, first),
        ("Colour from Brightness", light, one, first),
        ("pick", colour([blue]), colour([blue, red]), [nil, light, nil, added, full, colour([red, red]), nil]),
        ("remove", pair, colour([blue]), removed),
        ("remove last", one, nil, removed),
        ("Off", one, nil, Array(repeating: nil, count: initial.count)),
        ("Brightness", one, bright, [bright, light, bright, bright, bright, bright, nil]),
    ]
    for (step, before, after, expected) in steps {
        let db = try Catalogue.fixture(at: root.appending(path: step))
        let photos = try ([before] + initial).enumerated().map { i, limit in
            var p = try workspacePhoto(root.appending(path: "sample-\(i).jpg"), bytes: Data([UInt8(i)]))
            if i < initial.count { p.edits.masks = try MaskSet.apply(.limit(mask: 0, limit), to: mask).record }
            return p
        }
        try db.save(photos)
        let library = try Library(catalogue: db), undo = UndoManager()
        undo.groupsByEvent = false
        library.undo = undo
        library.select(photos[0])
        library.send(.develop)
        library.selected = Set(photos.map(\.id))
        library.autoSync = true
        func saved() throws -> [MaskRecord?] {
            let rows = try db.savedPhotos()
            return photos.map { p in rows.first { $0.id == p.id }?.edits.masks }
        }
        let prior = try saved()
        var edit = photos[0].edits
        edit.masks = try MaskSet.apply(.limit(mask: 0, after), to: mask).record
        undo.beginUndoGrouping()
        library.saveGesture(photos[0], edit, removingLastSample: step == "remove last")
        undo.endUndoGrouping()
        let result = try saved()
        for (i, wanted) in ([after] + expected).enumerated() {
            let items = try result[i].map { try MaskSet($0).items(width: 1, height: 1) } ?? []
            guard items.map(\.limit) == (i == initial.count ? [] : [wanted]) else {
                throw Failure("Auto Sync \(step), photo \(i) changed the wrong samples")
            }
        }
        undo.undo()
        guard try saved() == prior else { throw Failure("Undo Auto Sync \(step)") }
        undo.redo()
        guard try saved() == result else { throw Failure("Redo Auto Sync \(step)") }
    }
}

@MainActor private func checkMaskCorners() throws {
    let stage = CGSize(width: 776, height: 636)
    let divider = WorkspaceLayout(size: WorkspaceLayout.defaultSize, leftVisible: true, rightVisible: true).gap
    for mode in WorkspaceAppearance.allCases {
        let frame = mode.frame
        let horizontal = frame.photoInset.width - max(0, frame.gap - divider)
        let vertical = frame.photoInset.height - frame.gap / 2
        for size in [CGSize(width: 242, height: 141), CGSize(width: 81, height: 75)] {
            for left in [false, true] {
                for bottom in [false, true] {
                    let place = WorkspaceLayout.Floating(stage: stage, panel: size, right: left ? stage.width : 0,
                                                         top: bottom ? stage.height : 0, margin: mode.maskGap)
                    let x = left ? stage.width - size.width - place.right : place.right
                    let y = bottom ? stage.height - size.height - place.top : place.top
                    guard x == y, x > 0, x <= horizontal, y <= vertical else {
                        throw Failure("A strip of the Fit photo shows beside Masks in \(mode.rawValue), gap \(x) × \(y)")
                    }
                }
            }
        }
    }
}
