import AppKit
@testable import Flowstate
import Grain
import GrainZig

// Generated sequences of what someone does with the edits of a few photos, against rules instead of expected values.
// AppChecks sequences COUNT SEED. A failing one is cut down to the steps it needs.

enum EditStep: CaseIterable {
    case control, control2, control3, drag, resetGroup, reset, mono, glow, heal, preset, savedPreset, trial
    case openCrop, shape, angle, turnCrop, swapCrop, returnCrop, escape
    case newMask, addPart, maskSlider, maskStep, deleteMask
    case copy, paste, previous, sync, syncNow, autoSync, rotate
    case one, several, all, next, scope, grid, develop
    case version, snapshot, applySnapshot, deleteSnapshot, rate, flag, collection, renameCollection
    case stack, unstack, promote, toggleStack, remove
    case undo, undo2, redo, reopen, refuse
}

/// Single random steps seldom get anywhere, as most of them need another one first. One step of each group in turn.
private let phrases: [[[EditStep]]] = [
    [[.develop], [.openCrop], [.shape, .angle, .turnCrop, .swapCrop], [.angle, .shape, .undo, .refuse, .redo],
     [.returnCrop, .returnCrop, .escape, .next, .one, .scope, .control, .paste, .version, .remove, .reset, .preset, .flag, .grid, .reopen, .syncNow, .snapshot]],
    [[.several, .all], [.develop], [.autoSync], [.control, .drag, .glow, .newMask, .heal, .rotate, .openCrop], [.control2, .maskSlider, .addPart, .angle, .reset, .undo], [.autoSync, .returnCrop, .next]],
    [[.develop], [.newMask], [.addPart, .maskStep], [.maskSlider, .addPart, .refuse], [.maskStep, .deleteMask, .undo, .maskSlider], [.next, .copy, .grid, .escape]],
    [[.develop], [.control, .newMask, .glow, .preset, .heal], [.copy], [.several, .one, .all], [.paste, .refuse], [.paste, .undo]],
    [[.several, .all], [.sync, .syncNow, .refuse], [.syncNow, .undo, .sync]],
    [[.grid], [.several], [.stack], [.toggleStack], [.one, .next], [.promote, .refuse], [.promote, .rate, .remove, .version], [.unstack, .undo, .reopen, .toggleStack]],
    [[.develop], [.control, .preset], [.snapshot], [.control2, .reset], [.applySnapshot, .refuse], [.applySnapshot, .deleteSnapshot, .undo]],
    [[.several, .one], [.trial, .savedPreset, .refuse], [.undo, .trial, .previous]],
    [[.undo], [.undo2, .refuse], [.redo, .undo], [.control, .redo]],
    [[.version], [.control, .rate], [.remove, .undo, .collection], [.undo, .reopen]],
    [[.scope], [.flag, .collection, .rate, .renameCollection], [.next, .undo], [.scope]],
]

struct Broken: Error { let rule, detail: String }

@MainActor private final class EditRun {
    let root: URL, folder: URL, presets: [Preset]
    var lib: Library
    let undo = UndoManager()
    var states = [[Data]](), at = 0
    var collection = "Set"

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    init(_ root: URL, jpegs: [Data], presets: [Preset]) throws {
        self.root = root
        self.presets = presets
        folder = root.appending(path: "Project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var photos = [Photo]()
        for (i, size) in [(480, 320), (320, 480), (480, 320), (480, 320)].enumerated() {
            let url = root.appending(path: "\(i).jpg"), bytes = jpegs[i % 2] + [UInt8(i)]
            try bytes.write(to: url)
            var photo = try workspacePhoto(url, bytes: bytes, width: size.0, height: size.1)
            photo.albums = i < 2 ? ["Set"] : []
            photos.append(photo)
        }
        photos.append(photos[0].copyVersion())
        do { try Catalogue.fixture(at: folder).save(photos) }
        lib = try Library(catalogue: Catalogue.fixture(at: folder))
        try start()
    }

    private func start() throws {
        lib.personal = PersonalPresets(root: root.appending(path: "Presets"))
        lib.undo = undo
        lib.select(lib.photos[0])
        lib.send(.develop)
        turn()
        states = [try state()]
        at = 0
    }

    /// As a key does it.
    private func press(_ key: WorkspaceShortcut) { if !lib.send(key) { _ = lib.cull(key) } }

    func turn() {
        Watchdog.shared.moved()
        var reached = false
        DispatchQueue.main.async { DispatchQueue.main.async { reached = true } }
        while !reached || lib.catalogue.saves.running { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
        // Ends the Undo step of this event, as AppKit does.
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.001))
    }

    func state() throws -> [Data] { try lib.photos.map(bytes) }
    private func saved() throws -> [Data] { try Catalogue.fixture(at: folder).load().map(bytes) }

    /// A set has no order of its own.
    private func bytes(_ photo: Photo) throws -> Data {
        var plain = photo
        plain.albums = []
        return try Self.encoder.encode(plain) + Data(photo.albums.sorted().joined(separator: "/").utf8)
    }

    /// The next write fails: the folder cannot be written to, or the disk is full.
    private func refusing(_ n: UInt32, _ body: () throws -> Void) throws {
        let file = folder.appending(path: "Shoot.flowstate")
        if n % 3 != 0 {
            guard chmod(folder.path, 0o555) == 0 else { throw Failure("Cannot refuse the write") }
            defer { chmod(folder.path, 0o755) }
            return try body()
        }
        signal(SIGXFSZ, SIG_IGN)
        var usual = rlimit()
        guard getrlimit(RLIMIT_FSIZE, &usual) == 0 else { throw Failure("No limit") }
        var tight = usual
        // A small edit still fits then, a longer one does not.
        tight.rlim_cur = rlim_t(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0)
        guard setrlimit(RLIMIT_FSIZE, &tight) == 0 else { throw Failure("Cannot limit file size") }
        defer { setrlimit(RLIMIT_FSIZE, &usual) }
        try body()
    }

    /// Every control that is not neutral, as path and value.
    static func flat(_ edits: Edits) throws -> [String: String] {
        func walk(_ value: Any, _ path: String, _ out: inout [String: String]) {
            switch value {
            case let items as [String: Any] where path != "framing" && path != "finishing/perspective" && path != "repairs":
                for (key, item) in items where !(path == "glow" && key == "version") { walk(item, path.isEmpty ? key : path + "/" + key, &out) }
            case let list as [[String: Any]] where path == "glow/entries":
                for item in list { walk(item, "glow/\(item["style"]!)", &out) }
            case let json as String where path == "masks":
                let set = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
                for mask in set?["masks"] as? [[String: Any]] ?? [] { walk(mask, "masks/\(mask["id"]!)", &out) }
            default:
                let data = try? JSONSerialization.data(withJSONObject: [value], options: .sortedKeys)
                out[path] = String(decoding: data ?? Data(), as: UTF8.self)
            }
        }
        var out = [String: String](), neutral = [String: String]()
        walk(try JSONSerialization.jsonObject(with: encoder.encode(edits)), "", &out)
        var plain = Edits()
        plain.basic = BasicEdits(); plain.colour = ColourEdits(); plain.curves = CurveEdits(); plain.finishing = FinishingEdits()
        walk(try JSONSerialization.jsonObject(with: encoder.encode(plain)), "", &neutral)
        return out.filter { key, value in
            neutral[key] != value && !(value == "[0]" && (key == "tint" || key == "vibrance" || key.hasPrefix("colour/")) && neutral[key] == nil)
        }
    }

    static func moved(_ a: Edits, _ b: Edits) throws -> Set<String> {
        let a = try flat(a), b = try flat(b)
        return Set(a.keys).union(b.keys).filter { a[$0] != b[$0] }
    }

    private static func change(_ edits: inout Edits, _ n: [UInt32]) {
        let neutral = n[1] % 6 == 0
        func value(_ low: Double, _ high: Double, _ usual: Double, digits: Double = 1) -> Double {
            neutral ? usual : ((low + (high - low) * Double(n[1] / 6 % 1001) / 1000) * digits).rounded() / digits
        }
        var basic = edits.basic ?? BasicEdits(), curves = edits.curves ?? CurveEdits()
        var colour = edits.colour ?? ColourEdits(), finish = edits.finishing ?? FinishingEdits()
        let paths: [WritableKeyPath<BasicEdits, Double>] = [\.highlights, \.shadows, \.whites, \.blacks, \.texture, \.clarity, \.dehaze]
        let regions: [WritableKeyPath<CurveEdits, Double>] = [\.shadows, \.darks, \.lights, \.highlights]
        let effects: [(WritableKeyPath<FinishingEdits, Double>, Double)] = [(\.sharpen, 0), (\.radius, 1), (\.masking, 0), (\.luminance, 0), (\.chroma, 0), (\.distortion, 0),
            (\.lensAmount, 0), (\.vertical, 0), (\.rotation, 0), (\.scale, 100), (\.offsetX, 0), (\.amount, 0), (\.feather, 50), (\.grain, 0), (\.size, 25)]
        switch n[0] % 16 {
        case 0: edits.exposure = value(-5, 5, 0, digits: 100)
        case 1: edits.contrast = 1 + value(-100, 100, 0) / 200
        case 2: edits.saturation = 1 + value(-100, 100, 0) / 100
        case 3: edits.vibrance = neutral ? nil : value(-100, 100, 0) / 100
        case 4: edits.warmth = value(-3000, 3000, 0)
        case 5: edits.tint = neutral ? nil : value(-100, 100, 0)
        case 6, 7: basic[keyPath: paths[Int(n[2]) % paths.count]] = value(-100, 100, 0)
        case 8: curves[keyPath: regions[Int(n[2]) % regions.count]] = value(-100, 100, 0)
        case 9: if neutral { curves.red = PointCurve() } else { curves.red.place(CurvePoint(value(5, 95, 0) / 100, 0.4)) }
        case 10:
            let axis: WritableKeyPath<ColourControl, Double> = n[2] / 8 % 2 == 0 ? \.hue : \.luminance
            colour.mixer[ColourEdits.names[Int(n[2] % 8)], default: .init()][keyPath: axis] = value(-100, 100, 0)
        case 11: colour.setGrayMixer(ColourEdits.names[Int(n[2] % 8)], value: value(-100, 100, 0))
        case 12: colour.grading[ColourEdits.zones[Int(n[2] % 4)], default: .init()].saturation = value(0, 100, 0)
        case 13: colour.primaries[ColourEdits.primaryNames[Int(n[2] % 3)], default: .init()].hue = value(-100, 100, 0)
        default:
            let (path, usual) = effects[Int(n[2]) % effects.count]
            finish[keyPath: path] = value(0, 100, usual)
        }
        edits.basic = basic == BasicEdits() ? nil : basic
        edits.curves = curves == CurveEdits() ? nil : curves
        edits.colour = colour == ColourEdits() ? nil : colour
        edits.finishing = finish == FinishingEdits() ? nil : finish
    }

    func play(_ kind: EditStep, _ n: [UInt32], refused: Bool) throws {
        let before = lib.photos, current = lib.current, selected = lib.selected, auto = lib.autoSync
        let together = auto && lib.develop && current.map(selected.contains) == true ? selected : Set([current].compactMap(\.self))
        let pending = lib.cropTool && lib.active.map { $0.edits != lib.cropEdits } == true ? lib.cropEdits : nil
        var allowed = Set<Photo.ID>(), wanted: Edits?, single = false, keepsCrop = true, marksOnly = false
        let was = try state()
        func edit(_ update: (inout Edits) throws -> Void) rethrows {
            guard let photo = lib.active else { return }
            var edits = photo.edits
            try update(&edits)
            (allowed, wanted, single) = (together, edits, true)
            lib.commit(photo, edits)
        }
        func pick<T>(_ list: [T], _ n: UInt32) -> T? { list.isEmpty ? nil : list[Int(n) % list.count] }
        let visible = Array(lib.visible)
        switch kind {
        case .control, .control2, .control3: edit { Self.change(&$0, n) }
        case .drag:
            // A slider that is let go of.
            guard let photo = lib.active else { break }
            _ = lib.beginSlider()
            var moving = photo
            Self.change(&moving.edits, n)
            lib.draft = moving
            (allowed, wanted, single) = (together, moving.edits, true)
            lib.finishAdjustment(on: photo.id)
            lib.keyboard.drag = nil
        case .resetGroup: allowed = together; lib.resetBasic(n[0] % 2 == 0 ? .tone : .presence)
        case .reset: (allowed, keepsCrop) = (together, false); if let photo = lib.active { lib.commit(photo, Edits(), reset: true) }
        case .mono: allowed = together; lib.monochrome(); single = true
        case .glow:
            edit { edits in
                var list = edits.glow?.value ?? sg_glow_list()
                let style = n[0] % 5
                if edits.glow?.glows.contains(where: { $0.style == style }) == true {
                    if n[1] % 3 == 0 { edits.glow = edits.glow?.setting(\.amount, to: Float(n[2] % 100), on: style); return }
                    _ = sg_glow_edit(&list, style, UInt32(n[1] % 3 == 1 ? SG_GLOW_REMOVE : SG_GLOW_TOGGLE), style)
                } else { _ = sg_glow_edit(&list, 0, UInt32(SG_GLOW_ADD), style) }
                edits.glow = list.count == 0 ? nil : GlowList(list)
            }
        case .heal:
            guard lib.develop, lib.active != nil else { break }
            allowed = Set([current].compactMap(\.self))
            try repair(lib, at: 0.3 + Double(n[0] % 40) / 100, mode: n[1] % 2 == 0 ? "heal" : "clone")
        case .preset: if let preset = pick(presets, n[0]) { (allowed, keepsCrop) = (together, false); lib.apply(preset) }
        case .savedPreset:
            guard lib.develop, let photo = lib.active else { break }
            let groups = Set(EditGroup.allCases.enumerated().filter { n[0] >> UInt32($0.offset) & 1 == 1 }.map(\.element)).subtracting([.heal])
            guard !groups.isEmpty else { break }
            let saved = try lib.personal.store.save(name: "Mine \(UUID().uuidString.prefix(8))", folder: "User Presets", edits: photo.edits, groups: groups, cropSize: photo.cropSize)
            if let next = pick(visible, n[1]) { lib.select(next) }
            allowed = lib.autoSync && lib.current.map(lib.selected.contains) == true ? lib.selected.union(together) : together.union([lib.current].compactMap(\.self))
            keepsCrop = false
            lib.apply(saved)
        case .trial:
            guard let preset = pick(presets, n[0]) else { break }
            lib.tryPreset(preset)
            guard let session = lib.presetTrial else { break }
            (allowed, keepsCrop) = (selected.union(together), false)
            let limit = ContinuousClock.now + .seconds(10)
            while !session.summary.can_apply, ContinuousClock.now < limit, n[1] % 4 != 0 { turn() }
            if n[1] % 4 == 0 { lib.cancelPresentation() } else { lib.applyTrial() }
            if lib.presetTrial != nil, lib.error == nil { lib.cancelPresentation() }
        case .openCrop: if lib.develop, !lib.cropTool { lib.send(.crop) }
        case .shape: if lib.cropTool { keepsCrop = false; lib.crop.shape = pick([.square, .classic, .portrait, .wide, .original], n[0])! }
        case .angle: if lib.cropTool { keepsCrop = false; lib.crop.angle = Double(n[0] % 60) - 30; lib.crop.finish() }
        case .turnCrop: if lib.cropTool { keepsCrop = false; lib.send(.rotate(n[0] % 2 == 0 ? 1 : -1)) }
        case .swapCrop: if lib.cropTool { keepsCrop = false; lib.send(.swapCropAspect) }
        case .returnCrop: if lib.cropTool { lib.send(.finishTool) }
        case .escape: keepsCrop = false; lib.send(.escape)
        case .newMask, .addPart, .maskSlider, .maskStep, .deleteMask:
            guard lib.develop, lib.active != nil else { break }
            allowed = together
            let staged = lib.active!.edits.masks
            if !lib.masking { lib.send(.mask) }
            let masks = lib.masks, mask = masks.items.isEmpty ? 0 : Int(n[0]) % masks.items.count
            guard lib.masking else { break }
            let photo = lib.active!, size = CGSize(width: 300, height: 300)
            masks.learnFrame(of: photo, portrait: photo.height > photo.width)
            func draw(_ part: MaskCombine?) {
                masks.arm(radial: n[1] % 2 == 1, part: part)
                let start = CGPoint(x: 90 + Double(n[1] % 100), y: 100)
                guard masks.press(at: start, in: size) else { return }
                masks.pull(to: CGPoint(x: start.x + 30, y: 190), in: size, shift: false)
                masks.release()
            }
            if kind != .newMask, masks.items.isEmpty { break }
            if !masks.items.isEmpty { masks.select(mask: masks.items[mask].id) }
            switch kind {
            case .newMask: draw(nil)
            case .addPart: draw(pick(MaskCombine.allCases, n[2])!)
            case .maskSlider:
                if n[2] % 5 == 0 { masks.setAmount(Double(n[1] % 201)) }
                else { masks.slide(Int(n[2] / 5) % MaskSlider.all.count, n[1] % 7 == 0 ? 0 : Double(n[1] % 400) / 100) }
                masks.finishSlider()
            case .maskStep:
                let part = Int(n[2]) % max(1, masks.items[mask].parts.count)
                masks.send(pick([.enable(mask: mask), .invert(mask: mask), .invertPart(mask: mask, part: part), .duplicate(mask: mask), .rename(mask: mask, "Sky \(n[2] % 9)"),
                                 .reset(mask: mask), .reorder(mask: mask, to: Int(n[2]) % masks.items.count), .deletePart(mask: mask, part: part)], n[1])!)
            default: lib.send(.deleteMask)
            }
            if lib.active?.edits.masks != staged { single = true }
        case .copy, .sync:
            lib.beginSettings(kind == .copy ? .copySettings : .syncSettings)
            guard lib.sheet != nil else { break }
            if n[3] % 8 == 0 { lib.sheet = nil; break }
            let groups = Set(EditGroup.allCases.enumerated().filter { n[0] >> UInt32($0.offset) & 1 == 1 }.map(\.element))
            if kind == .sync { (allowed, keepsCrop) = (selected, false) }
            lib.confirmSettings(groups)
            if lib.error == nil { lib.sheet = nil }
        case .paste: (allowed, keepsCrop) = (lib.develop ? together : selected.union(together), false); lib.paste()
        case .previous: (allowed, keepsCrop) = (together, false); lib.applyPrevious()
        case .syncNow: allowed = selected; lib.syncImmediately()
        case .autoSync: lib.autoSync.toggle()
        case .rotate:
            guard !lib.cropTool else { break }
            allowed = lib.editTargets
            lib.change(allowed, editsOnly: true) { $0.edits.turns = Int(sg_rotate(Int32($0.edits.turns), n[0] % 2 == 0 ? 1 : -1)) }
        case .one: if let photo = pick(visible, n[0]) { lib.select(photo) }
        case .several:
            let ids = Set(visible.enumerated().filter { n[0] >> UInt32($0.offset) & 1 == 1 }.map(\.element.id))
            if let first = pick(Array(visible.filter { ids.contains($0.id) }), n[1]) { lib.select(ids, current: first.id) }
        case .all: lib.selectAll()
        case .next: lib.step(n[0] % 2 == 0 ? 1 : -1)
        case .scope: lib.scope = pick([.all, .all, .album(collection), .picks], n[0])!
        case .grid: lib.send(.grid)
        case .develop: lib.send(.develop)
        case .version: lib.createCopy()
        case .snapshot: lib.beginSnapshot(); allowed = together; marksOnly = pending == nil; if lib.sheet == .snapshot { lib.saveSnapshot("") }
        case .applySnapshot: if let list = lib.active?.snapshots, let one = pick(list, n[0]) { (allowed, keepsCrop) = (together, false); lib.applySnapshot(one) }
        case .deleteSnapshot: if let list = lib.active?.snapshots, let one = pick(list, n[0]) { allowed = together; marksOnly = true; lib.deleteSnapshot(one) }
        case .rate: (allowed, marksOnly) = (lib.markTargets, true); press(.rate(Int(n[0] % 6), advance: n[1] % 3 == 0))
        case .flag: (allowed, marksOnly) = (lib.markTargets, true); press(.flag(pick([.pick, .reject, .none], n[0])!, advance: n[1] % 3 == 0))
        case .collection: (allowed, marksOnly) = (selected, true); lib.change { $0.albums.formSymmetricDifference([self.collection]) }
        case .renameCollection: (allowed, marksOnly) = (Set(before.map(\.id)), true);
            let next = n[0] % 3 == 0 ? nil : collection == "Set" ? "Place" : "Set"
            lib.replaceCollection(collection, with: next)
            if lib.error == nil, let next { collection = next }
        case .stack, .unstack, .promote, .toggleStack:
            (allowed, marksOnly) = (Set(before.map(\.id)), true)
            lib.send(kind == .stack ? .stack : kind == .unstack ? .unstack : kind == .promote ? .promote : .toggleStack)
        case .remove:
            guard lib.photos.count > 3 else { break }
            keepsCrop = false
            lib.askToRemove()
            if lib.sheet == .removePhoto { lib.confirmRemoval() }
        case .undo, .undo2, .redo, .reopen, .refuse: break
        }
        turn()
        // What a photo's own crop leaves behind when another photo or tool takes over.
        if pending != nil { allowed.formUnion(together) }

        refusalShown = lib.error != nil
        if let error = lib.error, lib.saveFailure == nil {
            guard refused else { throw Broken(rule: "an unexpected message", detail: "\(kind): \(error)") }
            lib.cancelPresentation()
            // Closing the message keeps a refused gesture for Try Again. A crop is saved again below.
            if lib.canRetryGesture, pending == nil { lib.discardGesture() }
            if lib.presetTrial != nil { lib.cancelPresentation() }
            if lib.sheet != nil { lib.sheet = nil }
            turn()
            if let pending, keepsCrop, let current { owed = (current, pending) }
            // An earlier step of the same command can be saved, never a part of one.
            let now = try state()
            if now != was, pending == nil { throw Broken(rule: "a refused write changed the photos", detail: "\(kind)") }
            wanted = nil
        } else {
            for photo in lib.photos {
                guard let old = before.first(where: { $0.id == photo.id }) else { continue }
                let same = try bytes(old) == bytes(photo)
                if !same, !allowed.contains(photo.id) { throw Broken(rule: "a photo nobody touched changed", detail: "\(kind) \(try Self.moved(old.edits, photo.edits))") }
                if marksOnly, pending == nil, old.edits != photo.edits { throw Broken(rule: "a mark changed edits", detail: "\(kind)") }
            }
            if let wanted, let photo = lib.photos.first(where: { $0.id == current }), lib.status == "Ready" || photo.edits != before.first(where: { $0.id == current })?.edits {
                let lost = try Self.moved(wanted, photo.edits).filter { $0 != "repairs" }
                if !lost.isEmpty { throw Broken(rule: "an edit vanished without a message", detail: "\(kind) \(lost.sorted())") }
            }
        }
        if single, lib.error == nil, together.count > 1, let old = before.first(where: { $0.id == current }), let new = lib.photos.first(where: { $0.id == current }) {
            let moved = try Self.moved(old.edits, new.edits)
            for photo in lib.photos where photo.id != current && together.contains(photo.id) {
                guard let mine = before.first(where: { $0.id == photo.id }) else { continue }
                let owned = try Self.flat(mine.edits)
                for path in try Self.moved(mine.edits, photo.edits).subtracting(moved) {
                    let head = path.split(separator: "/").prefix(2).joined(separator: "/")
                    // The first change to a glow or a mask that this photo lacks brings it along.
                    if head.hasPrefix("glow/"), owned[head + "/style"] == nil { continue }
                    if head.hasPrefix("masks/"), owned[head + "/id"] == nil || moved.contains(head + "/id") { continue }
                    throw Broken(rule: "Auto Sync changed another control", detail: "\(kind) moved \(moved.sorted()), other photo \(path)")
                }
            }
        }
        if let pending, keepsCrop, !refused, let photo = lib.photos.first(where: { $0.id == current }) {
            let open = lib.cropTool && lib.current == current
            var kept = photo.edits
            kept.apply(pending, groups: [.crop])
            guard kept == photo.edits || open && lib.cropEdits.framing == pending.framing && lib.cropEdits.turns == pending.turns else {
                throw Broken(rule: "an open crop was lost", detail: "\(kind)")
            }
        }
    }

    func step(_ kind: EditStep, _ n: [UInt32], refusing: UInt32?) throws {
        switch kind {
        case .undo, .undo2, .redo:
            if let refusing { try self.refusing(refusing) { try travel(redo: kind == .redo, refused: true) } } else { try travel(redo: kind == .redo) }
        case .reopen:
            try finishTools()
            try everything()
            let before = try state()
            undo.removeAllActions()
            lib = try Library(catalogue: Catalogue.fixture(at: folder))
            try start()
            guard states[0] == before else { throw Broken(rule: "a restart shows something else", detail: difference(before, states[0])) }
        default:
            if let refusing {
                let before = try state(), targets = lib.markTargets
                try self.refusing(refusing) { try play(kind, n, refused: true) }
                if let owed {
                    self.owed = nil
                    _ = lib.keepEverything()
                    turn()
                    var kept = lib.photos.first { $0.id == owed.photo }?.edits ?? owed.crop
                    let was = kept
                    kept.apply(owed.crop, groups: [.crop])
                    guard kept == was else { throw Broken(rule: "a refused crop cannot be saved again", detail: "\(kind)") }
                }
                if !refusalShown, try state() == before, ![.escape, .grid, .develop, .one, .several, .next, .scope].contains(kind) {
                    // An unchanged mark can still advance. Repeating the key would
                    // test a different photo. Check the original targets directly.
                    if (kind == .rate || kind == .flag), targets != lib.markTargets {
                        let flag = [Flag.pick, .reject, .none][Int(n[0] % 3)]
                        for photo in lib.photos where targets.contains(photo.id) {
                            guard kind == .rate ? photo.rating == Int(n[0] % 6) : photo.flag == flag else {
                                throw Broken(rule: "a refused mark said nothing", detail: "\(kind)")
                            }
                        }
                    } else {
                        let status = lib.status
                        try play(kind, n, refused: false)
                        guard try state() == before else { throw Broken(rule: "a refused write said nothing", detail: "\(kind): \(status)") }
                    }
                }
            } else { try play(kind, n, refused: false) }
            let now = try state()
            if now != states[at] {
                states.removeSubrange((at + 1)...)
                states.append(now)
                at += 1
            }
        }
        if let failure = lib.saveFailure {
            guard refusing != nil else { throw Broken(rule: "unexpected save failure", detail: failure) }
            let held = try state()
            lib.cancelPresentation()
            guard lib.saveFailure != nil else { throw Broken(rule: "Escape lost a failed save", detail: failure) }
            lib.retrySave()
            turn()
            guard lib.saveFailure == nil, try state() == held else { throw Broken(rule: "retry changed an edit", detail: lib.error ?? failure) }
        }
        let shown = try state(), stored = try saved()
        guard shown == stored else { throw Broken(rule: "what is saved is not what is shown", detail: "\(kind) " + difference(shown, stored)) }
        guard Set(lib.photos.map(\.id)).count == lib.photos.count else { throw Broken(rule: "a photo is there twice", detail: "\(kind)") }
    }

    private func difference(_ a: [Data], _ b: [Data]) -> String {
        guard a.count == b.count else { return "\(a.count) photos and \(b.count)" }
        for (i, pair) in zip(a, b).enumerated() where pair.0 != pair.1 {
            let left = [UInt8](pair.0), right = [UInt8](pair.1)
            let at = max(0, zip(left, right).prefix { $0 == $1 }.count - 40)
            return "photo \(i): \(String(decoding: left.dropFirst(at).prefix(110), as: UTF8.self)) | \(String(decoding: right.dropFirst(at).prefix(110), as: UTF8.self))"
        }
        return "nothing"
    }

    private func travel(redo: Bool, refused: Bool = false) throws {
        guard redo ? undo.canRedo : undo.canUndo else { return }
        let frame = lib.cropTool ? lib.cropEdits : nil, was = try state()
        if redo { undo.redo() } else { undo.undo() }
        turn()
        let word = redo ? "Redo" : "Undo"
        if let error = lib.error, lib.saveFailure == nil {
            guard refused else { throw Broken(rule: "\(word) fails", detail: error) }
            lib.cancelPresentation()
            turn()
            guard try state() == was else { throw Broken(rule: "a refused \(word) changed the photos", detail: difference(was, try state())) }
            return
        }
        let now = try state()
        if now == was {
            // Within an open crop a step moves only the frame.
            if frame == (lib.cropTool ? lib.cropEdits : nil) { throw Broken(rule: "\(word) does nothing", detail: "unchanged photos") }
            return
        }
        let next = at + (redo ? 1 : -1)
        if states.indices.contains(next), states[next] == now { at = next; return }
        // One command can finish a tool first, which is a step of its own.
        if redo { states.insert(now, at: next); at = next }
        else if at > 0 { states.insert(now, at: at) }
        else { states.insert(contentsOf: [states[0], now], at: 0); at = 1 } // A crop kept and reset in one go.
        extra += 1
        guard extra < 8 else { throw Broken(rule: "\(word) goes somewhere new", detail: difference(states[max(0, min(next, states.count - 1))], now)) }
    }
    private var extra = 0
    private var refusalShown = false
    private var owed: (photo: Photo.ID, crop: Edits)?

    func finishTools() throws {
        guard lib.keepEverything() else { throw Broken(rule: "an open tool cannot be saved", detail: lib.error ?? "") }
        turn()
        let now = try state()
        if now != states[at] {
            states.removeSubrange((at + 1)...)
            states.append(now)
            at += 1
        }
    }

    /// Undo to the start and Redo to the end, byte for byte.
    func everything() throws {
        while undo.canRedo { try travel(redo: true) }
        try finishTools()
        let end = try state(), first = states[0]
        extra = 0
        var count = 0
        while undo.canUndo, count < 300 { try travel(redo: false); count += 1 }
        guard !undo.canUndo else { throw Broken(rule: "Undo never ends", detail: "300 steps") }
        count = 0
        let start = try state()
        guard start == first else { throw Broken(rule: "Undo to the start is not the start", detail: difference(first, start)) }
        guard try saved() == first else { throw Broken(rule: "Undo to the start is not saved", detail: difference(first, try saved())) }
        extra = 0
        while undo.canRedo, count < 300 { try travel(redo: true); count += 1 }
        guard try state() == end else { throw Broken(rule: "Redo to the end is not the end", detail: difference(end, try state())) }
        extra = 0
    }
}

@MainActor private func editSequence(_ steps: [(EditStep, [UInt32])], in root: URL, jpegs: [Data], presets: [Preset]) throws -> Broken? {
    let place = root.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: place) }
    let run = try EditRun(place, jpegs: jpegs, presets: presets)
    defer { run.undo.removeAllActions() }
    do {
        var refusing: UInt32?
        for (kind, n) in steps {
            if kind == .refuse { refusing = n[0]; continue }
            try run.step(kind, n, refusing: refusing)
            refusing = nil
        }
        try run.finishTools()
        try run.everything()
    } catch let broken as Broken { return broken }
    return nil
}

@MainActor func runEditSequences(count: Int, seed first: UInt64, length: Int = 30) throws -> Int {
    let root = FileManager.default.temporaryDirectory.appending(path: "sequences-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let jpegs = try [(480, 320), (320, 480)].map { width, height in
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let jpeg = bitmap.representation(using: .jpeg, properties: [:]) else { throw Failure("No JPEG") }
        return jpeg
    }
    let mask = """
        <c:MaskGroupBasedCorrections><r:Seq><r:li r:parseType="Resource"><c:What>Correction</c:What><c:CorrectionAmount>1</c:CorrectionAmount>
        <c:CorrectionActive>true</c:CorrectionActive><c:CorrectionName>Top</c:CorrectionName><c:CorrectionSyncID>B28354B543375BFA94DABAEDA722927F</c:CorrectionSyncID>
        <c:LocalExposure2012>0.25</c:LocalExposure2012><c:CorrectionMasks><r:Seq><r:li r:parseType="Resource"><c:What>Mask/Gradient</c:What>
        <c:MaskValue>1</c:MaskValue><c:ZeroX>0.5</c:ZeroX><c:ZeroY>0.6</c:ZeroY><c:FullX>0.5</c:FullX><c:FullY>0.1</c:FullY></r:li></r:Seq></c:CorrectionMasks>
        </r:li></r:Seq></c:MaskGroupBasedCorrections>
        """
    var files = [URL]()
    for (i, (fields, inside)) in [("c:Exposure2012=\"2\" c:Contrast2012=\"0\"", ""), ("c:Shadows2012=\"40\" c:HueAdjustmentRed=\"12\" c:Tint=\"0\"", mask),
                                  ("c:ConvertToGrayscale=\"True\" c:GrayMixerRed=\"-20\" c:GrainAmount=\"30\"", "")].enumerated() {
        files.append(root.appending(path: "Preset \(i).xmp"))
        try Data("<r:RDF xmlns:r=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><r:Description xmlns:c=\"http://ns.adobe.com/camera-raw-settings/1.0/\" \(fields)>\(inside)</r:Description></r:RDF>".utf8).write(to: files[i])
    }
    let presets = Preset.discover(in: files).presets
    guard presets.count == 3 else { throw Failure("Missing presets") }
    return try generated(count, first, width: 4, make: { pick in
        var steps = [(EditStep, [UInt32])]()
        while steps.count < length {
            let phrase = pick() % 4 == 0 ? [EditStep.allCases] : phrases[Int(pick()) % phrases.count]
            for group in phrase { steps.append((group[Int(pick()) % group.count], [pick(), pick(), pick(), pick()])) }
        }
        return steps
    }, run: { try editSequence($0, in: root, jpegs: jpegs, presets: presets) })
}

// Replay a printed example or cut the first failure of each kind to its reproducible steps.
@MainActor func generated<Step: CaseIterable>(_ count: Int, _ first: UInt64, width: Int, attempts: Int = 1,
    make: (() -> UInt32) -> [(Step, [UInt32])], run: ([(Step, [UInt32])]) throws -> Broken?) throws -> Int {
    if let file = ProcessInfo.processInfo.environment["REPLAY"] {
        let steps = try String(contentsOfFile: file, encoding: .utf8).split(separator: "\n").compactMap { line -> (Step, [UInt32])? in
            let words = line.split(whereSeparator: { " [],".contains($0) })
            guard let name = words.first, let kind = Step.allCases.first(where: { "\($0)" == name }) else { return nil }
            let values = words.dropFirst().compactMap { UInt32($0) }
            guard values.count == width else { throw Failure("Incomplete step: \(line)") }
            return (kind, values)
        }
        guard !steps.isEmpty else { throw Failure("No steps to replay") }
        var failed = 0
        for _ in 0..<max(1, count) {
            if let found = try run(steps) { failed += 1; print("\(found.rule) · \(found.detail)") }
        }
        print("\(steps.count) steps, \(failed) of \(max(1, count)) failed")
        return failed
    }
    var rules = [String: Int]()
    for seed in first..<first + UInt64(count) {
        var random = seed &* 0x9E3779B97F4A7C15
        var steps = make {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return UInt32(truncatingIfNeeded: random >> 32)
        }
        guard var found = try run(steps) else { continue }
        rules[found.rule, default: 0] += 1
        guard rules[found.rule] == 1 else { continue }
        var size = steps.count / 2
        while size > 0 {
            var i = 0
            while i + size <= steps.count {
                var fewer = steps
                fewer.removeSubrange(i..<i + size)
                var again: Broken?
                for _ in 0..<attempts where again == nil {
                    if let next = try run(fewer), next.rule == found.rule { again = next }
                }
                if let again { (steps, found) = (fewer, again) } else { i += size }
            }
            size /= 2
        }
        print("FOUND seed \(seed) · \(found.rule) · \(found.detail)")
        for (kind, n) in steps { print("  \(kind) \(n)") }
    }
    print("\(count) \(Step.self) sequences, \(rules.values.reduce(0, +)) failed, rules \(rules)")
    return rules.count
}
