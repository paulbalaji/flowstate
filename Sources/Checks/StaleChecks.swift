import CoreGraphics
import Foundation
@testable import Grain
import GrainZig
import Metal

// Zig/stale.zig checks what the engine keeps for one open photo. The app keeps more around it: the masks it has read,
// the frame of the last drag, the photo's guide for limits, and the section, maps and pans of the original.
// After every step this compares an app that has been open all along with one that has just started. First come fixed
// steps, for what random ones meet too rarely, then random steps.
//
// These guards in CanvasFrame.swift can go without a pixel changing, so nothing here fails for them:
// - A selection with a brush or a limit isn't kept (maskInput), and a section declines a saved brush (section).
//   The engine refuses a brush without its coverage.
// - Only a patch goes into the last picture's texture (render). Every frame has copied its own before the next one starts.
// - A frame copies the last one only after a patch (CanvasFrame.init). Without that it draws all of it.
extension Checks {
    // Every kind of comparison. Declined is a drag that no kept section or map may answer.
    private enum Arm: String, CaseIterable { case fit, fitDrag, section, maps, declined, settled, tile }

    private struct Step {
        var photo = 0
        var groups = Set<EditGroup>()
        var exposure = 0.0
        var texture = 0.0
        // Colour noise reduction, which a section works out for itself while its slider moves.
        var chroma = 0.0
        var masks = 0
        // One repair, the same one moved, or none.
        var heal = 0
        // A slider is held. Limits on a mask are drawn from Fit until it is let go.
        var dragging = false
        var zoomed = true
        var rect = CGRect(x: 180, y: 120, width: 240, height: 160)
        // The filmstrip draws another photo meanwhile.
        var tile = false
        // Nothing moves for a moment, and the maps for the next drag get ready.
        var idle = false
        // A fixed step says what it is there for, and which comparison it has to make.
        var name = ""
        var makes: Arm?
    }

    static func staleChecks() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            print("NOT RUN stale pixels, no Metal device")
            if ProcessInfo.processInfo.environment["CI"] != nil { throw Failure("FAIL stale pixels were not looked for. Metal does not start on this Mac") }
            return
        }
        try await apart { try await staleChecks($0, engine: $1) }
    }

    private static func staleChecks(_ folder: URL, engine: Imaging) async throws {
        var photos = [Photo]()
        var random = StaleRandom(seed: 1)
        // Two photos of the same size, so that only the pixels say which one is on show.
        for (name, pattern) in [("one", [0, 1, 1, 2]), ("two", [2, 1, 1, 0])] as [(String, [UInt8])] {
            let url = folder.appending(path: "\(name).dng")
            try syntheticDNG(model: name, at: url, pattern: pattern)
            var data = try Data(contentsOf: url)
            // Shot noise on a slope. Clipped pixels would hide most changes, and noise of any other kind isn't reduced.
            let start = data.count - 768 * 512 * 2
            for i in 0..<768 * 512 {
                let light = Double(200 + 6 * (i % 768) + 8 * (i / 768))
                let value = UInt16(512 + light + Double.random(in: -7...7, using: &random) * light.squareRoot())
                (data[start + 2 * i], data[start + 2 * i + 1]) = (UInt8(value & 255), UInt8(value >> 8))
            }
            try data.write(to: url)
            photos.append(try await engine.ingest(url))
        }
        let jpeg = folder.appending(path: "three.jpg")
        try fixture(at: jpeg, stripes: true)
        photos.append(try await engine.ingest(jpeg))
        for i in photos.indices { photos[i].edits = Edits() }
        let long = ProcessInfo.processInfo.environment["FLOWSTATE_STALE"].flatMap(Int.init)
        let total = long.map { max(1, $0 / 10) } ?? 24
        let start = ContinuousClock.now
        var counts = [Arm: Int]()
        if let found = try await replay(fixedSteps, "fixed steps", photos: photos, folder: folder, counts: &counts) {
            throw Failure("FAIL stale pixels: \(found.fault). Fixed step \(found.steps), \(fixedSteps[found.steps - 1].name)")
        }
        for arm in Arm.allCases where counts[arm] == nil { throw Failure("FAIL stale pixels: no fixed step makes the comparison \(arm)") }
        counts = [:]
        var made = 0
        while made < total {
            let seed = UInt64((long == nil ? 1 : 1000) + made)
            let steps = randomSteps(seed, count: min(36, total - made), photos: photos.count)
            if let found = try await replay(steps, "seed \(seed)", photos: photos, folder: folder, counts: &counts) {
                let text = "\(found.fault). Seed \(seed), step \(found.steps)"
                print("Stale pixels: \(text). These steps show it too:")
                for step in try await shorten(Array(steps.prefix(found.steps)), photos: photos, folder: folder) { print("  ", step) }
                throw Failure("FAIL stale pixels: \(text)")
            }
            made += steps.count
        }
        // The quick form is too short for random steps to make every comparison, too.
        for arm in Arm.allCases where long != nil && counts[arm] == nil { throw Failure("FAIL stale pixels: no random step made the comparison \(arm)") }
        let list = Arm.allCases.map { "\($0) \(counts[$0] ?? 0)" }.joined(separator: ", ")
        print("PASS \(fixedSteps.count) fixed and \(made) random steps on three photos show no stale pixel (\(list)), \(ContinuousClock.now - start)")
    }

    // Leave out what the fault does not need, for ten seconds at most.
    private static func shorten(_ steps: [Step], photos: [Photo], folder: URL) async throws -> [Step] {
        let end = ContinuousClock.now + .seconds(10)
        var fewer = steps, chunk = steps.count / 2, counts = [Arm: Int]()
        while chunk > 0 {
            var first = 0
            while first + chunk < fewer.count {
                if ContinuousClock.now >= end { return fewer }
                var attempt = fewer
                attempt.removeSubrange(first..<first + chunk)
                if let found = try await replay(attempt, "fewer steps", photos: photos, folder: folder, counts: &counts) { fewer = Array(attempt.prefix(found.steps)) } else { first += chunk }
            }
            chunk /= 2
        }
        return fewer
    }

    // Texture is held at 100% throughout unless a step says otherwise. Zig/stale.zig has steps of the same names.
    private static let fixedSteps: [Step] = {
        let there = CGRect(x: 220, y: 150, width: 240, height: 160)
        let maps: Set<EditGroup> = [.highlights, .shadows]
        return [
            Step(texture: 40, dragging: true, tile: true, name: "the first tile beside a held slider", makes: .tile),
            Step(texture: 40, dragging: true, rect: there, name: "the section in another place", makes: .section),
            Step(texture: 40, masks: 2, dragging: true, rect: there, name: "a gradient", makes: .section),
            Step(texture: 40, masks: 7, dragging: true, rect: there, name: "a gradient moves", makes: .section),
            Step(texture: 40, dragging: true, rect: there, name: "a mask is removed", makes: .section),
            Step(texture: 40, masks: 2, dragging: true, rect: there, name: "a gradient again", makes: .section),
            Step(texture: 40, masks: 4, dragging: true, rect: there, name: "a gradient gives way to one with a limit", makes: .fitDrag),
            Step(texture: 40, masks: 4, rect: there, name: "a limit is let go", makes: .settled),
            Step(texture: 40, masks: 2, dragging: true, rect: there, name: "a gradient after a limit", makes: .section),
            Step(texture: 40, masks: 6, dragging: true, rect: there, name: "a gradient gives way to a brush", makes: .declined),
            Step(texture: 40, chroma: 100, dragging: true, rect: there, name: "colour noise", makes: .section),
            Step(groups: [.highlights], dragging: true, idle: true, name: "maps for Highlights", makes: .maps),
            Step(groups: [.highlights], texture: 40, dragging: true, rect: there, name: "maps of another place", makes: .declined),
            Step(groups: maps, exposure: 0.7, dragging: true, rect: there, idle: true, name: "maps with Exposure", makes: .maps),
            Step(groups: maps, exposure: 0.7, rect: there, name: "a pan with maps", makes: .settled),
            Step(groups: maps, rect: there, name: "a pan with the maps of other edits", makes: .settled),
            Step(photo: 1, groups: maps, dragging: true, rect: there, name: "another photo", makes: .fitDrag),
            Step(groups: maps, dragging: true, rect: there, name: "back to the first photo", makes: .fitDrag),
            Step(texture: 40, chroma: 100, heal: 1, dragging: true, rect: CGRect(x: 60, y: 80, width: 240, height: 160), name: "colour noise with a repair in view", makes: .declined),
            Step(photo: 2, texture: 40, name: "a JPEG after a RAW", makes: .fit),
            Step(photo: 2, texture: 40, heal: 1, name: "a repair on the JPEG", makes: .fit),
            Step(photo: 2, texture: 40, heal: 2, name: "the repair moves", makes: .fit),
            Step(photo: 2, texture: 40, name: "the repair is removed", makes: .fit)
        ]
    }()

    private static func randomSteps(_ seed: UInt64, count: Int, photos: Int) -> [Step] {
        var random = StaleRandom(seed: seed)
        var steps = [Step(texture: 40, dragging: true, tile: true)]
        let groups = EditGroup.allCases.filter { ![.whiteBalance, .exposure, .texture, .heal, .masks].contains($0) }
        while steps.count < count {
            var step = steps[steps.count - 1]
            step.tile = Int.random(in: 0..<4, using: &random) == 0
            step.idle = Int.random(in: 0..<4, using: &random) == 0
            // Holding and letting go happen without any other change, too.
            let held = step.dragging
            step.dragging = Int.random(in: 0..<3, using: &random) > 0
            if held == step.dragging || Bool.random(using: &random) {
                switch Int.random(in: 0..<17, using: &random) {
                case 0, 1: step.photo = Int.random(in: 0..<photos, using: &random)
                case 2: step.zoomed.toggle()
                case 3, 11: step.rect.origin = CGPoint(x: Int.random(in: 0..<200, using: &random), y: Int.random(in: 0..<200, using: &random))
                case 4: // Undo.
                    let before = steps[max(0, steps.count - Int.random(in: 1...6, using: &random))]
                    (step.groups, step.exposure, step.texture, step.masks, step.heal) = (before.groups, before.exposure, before.texture, before.masks, before.heal)
                case 5: step.exposure = Double.random(in: -1.5...1.5, using: &random)
                case 6, 7: step.texture = Double(Int.random(in: -90...90, using: &random))
                case 8, 9, 10: step.masks = Int.random(in: 0..<8, using: &random)
                case 16: step.heal = Int.random(in: 0..<3, using: &random)
                default:
                    // Reset now and then. Most groups keep the section at 100% from answering.
                    if step.groups.count > 3 { step.groups = [] } else { step.groups.formSymmetricDifference([groups.randomElement(using: &random)!]) }
                }
            }
            steps.append(step)
        }
        return steps
    }

    private static func masks(_ index: Int, on photo: Photo) throws -> MaskRecord? {
        func record(_ limit: String?, _ masks: [(edits: String, start: String, end: String)]) -> MaskRecord {
            let list = masks.enumerated().map { i, mask in
                #"{"id":"\#(i)",\#(limit.map { #""limit":\#($0),"# } ?? "")"edits":{\#(mask.edits)},"components":[{"id":"a","shape":{"linear":{"start":[\#(mask.start)],"end":[\#(mask.end)]}}}]}"#
            }
            return MaskRecord(json: #"{"version":\#(limit == nil ? 1 : 2),"orientation":1,"masks":[\#(list.joined(separator: ","))]}"#)
        }
        let sky = (edits: #""exposure":-2"#, start: "0,0", end: "0,1")
        return switch index {
        case 1: record(nil, [sky])
        case 2: record(nil, [(sky.edits, "0.3,0", "0.9,1")])
        case 3: record(nil, [sky, (#""exposure":1,"texture":-80"#, "1,0", "0.2,0")])
        case 4: record(#"{"low":20,"high":86}"#, [sky])
        case 5: record(#"{"low":45,"high":70}"#, [sky])
        case 6: try paintedMask(photo, follow: false)
        // The second one moved, in as many characters.
        case 7: record(nil, [(sky.edits, "0.8,0", "0.2,1")])
        default: nil
        }
    }

    private static func replay(_ steps: [Step], _ label: String, photos: [Photo], folder: URL, counts: inout [Arm: Int]) async throws -> (fault: String, steps: Int)? {
        let own = folder.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: own) }
        // Neither may read the other's saved pictures.
        func start() throws -> Imaging {
            let previews = own.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
            return Imaging(previews: previews, memory: 16 << 30)
        }
        let kept = try start()
        for (index, step) in steps.enumerated() {
            let count = counts
            // A crash says nothing of the step. The last of these lines before it does.
            print("Looking for stale pixels, \(label), step \(index + 1)")
            fflush(stdout)
            do {
                // The canvas asks for the original once, when it zooms in. Later steps have to do with what is open.
                let before = index == 0 ? nil : steps[index - 1]
                let zooms = before?.photo != step.photo || before?.zoomed != true
                if let fault = try await compare(step, index, zooms: zooms, photos: photos, kept: kept, fresh: try start(), counts: &counts) { return (fault, index + 1) }
            } catch {
                // An error from macOS says neither what was drawn nor when.
                throw Failure("FAIL stale pixels: \(error.localizedDescription) \(label), step \(index + 1), \(step)")
            }
            if let arm = step.makes, counts[arm] == count[arm] { return ("not looked for, this step never made the comparison \(arm)", index + 1) }
        }
        return nil
    }

    private static func compare(_ step: Step, _ index: Int, zooms: Bool, photos: [Photo], kept: Imaging, fresh: Imaging, counts: inout [Arm: Int]) async throws -> String? {
        var photo = photos[step.photo]
        photo.edits = try editFixture(step.groups)
        photo.edits.exposure = step.exposure
        if step.texture != 0 {
            if photo.edits.basic == nil { photo.edits.basic = BasicEdits() }
            photo.edits.basic?.texture = step.texture
        }
        if step.chroma != 0 {
            if photo.edits.finishing == nil { photo.edits.finishing = FinishingEdits() }
            photo.edits.finishing?.chroma = step.chroma
        }
        photo.edits.masks = try masks(step.masks, on: photo)
        if step.heal > 0 {
            // Half a stripe of the JPEG to the side, or the repair would paint what is there already.
            let places = step.heal == 1 ? #""target":[0.2,0.3],"source":[0.5,0.6]"# : #""target":[0.6,0.7],"source":[0.3,0.4]"#
            photo.edits.repairs = try repairFixture(#"{"version":1,"orientation":1,"spots":[{"id":"a","mode":"clone",\#(places),"size":0.05}]}"#)
                .fitted(width: photo.width, height: photo.height)
        }
        func fault(_ arm: Arm, _ what: String, _ a: CanvasFrame?, _ b: CanvasFrame?, within: Int = 0) throws -> String? {
            guard let a, let b else { return a == nil && b == nil ? nil : what + " is missing on one side" }
            counts[arm, default: 0] += 1
            let worst = try furthest(a, b)
            return worst > within ? "\(what), up to \(worst) of 255 apart" : nil
        }
        // Other edits each time, so that no saved tile answers.
        var neighbour = photos[(step.photo + 1) % 2]
        neighbour.edits.exposure = 0.01 * Double(index + 1)
        if step.tile, !step.dragging { _ = try await kept.thumbnail(neighbour) }
        var fits = [CanvasFrame]()
        for viewer in [kept, fresh] {
            if step.dragging { viewer.trackBrushDrag(photo.digest) }
            fits.append(try await viewer.canvas(photo, revision: 0, scrubbing: step.dragging))
            // The settled photo can be asked for before the slider reports its release.
            if !step.dragging { viewer.trackBrushDrag(nil) }
        }
        if let found = try fault(step.dragging ? .fitDrag : .fit, step.dragging ? "Fit during a drag" : "Fit", fits[0], fits[1]) { return found }
        guard step.zoomed, let size = kept.engine.frame(photo)?.originalSize ?? Optional(CGSize(width: photo.width, height: photo.height)) else { return nil }
        let bounds = await kept.nativeSize(photo) ?? size
        guard CGRect(origin: .zero, size: bounds).contains(step.rect) else { return nil }
        let settled = try await fresh.detail(photo, rect: step.rect)
        guard step.dragging, photo.isRaw else {
            return try fault(.settled, "100%", await kept.detail(photo, rect: step.rect, pan: true), settled)
        }
        if zooms { try await kept.prepareOriginal(photo, rect: step.rect) }
        if step.idle { await kept.engine.prepareGuides(photo, rect: step.rect, scene: true) }
        // Nil falls back to Fit.
        guard let live = try await kept.engine.dragDetail(photo, rect: step.rect, over: fits[0]) else {
            counts[.declined, default: 0] += 1
            return nil
        }
        // Where the section cannot answer, the maps did. Both round differently from the finished picture.
        let arm = try photo.edits.withEngineSettings(edge: 0, raw: true) { sg_preview_local($0) } ? Arm.section : .maps
        if let found = try fault(arm, "100% during a drag", live, settled, within: 2) { return found }
        guard step.tile else { return nil }
        _ = try await kept.thumbnail(neighbour)
        let again = try await kept.engine.dragDetail(photo, rect: step.rect, over: fits[0])
        return try fault(.tile, "100% during a drag beside another photo's tile", again, live)
    }

    private static func furthest(_ a: CanvasFrame, _ b: CanvasFrame) throws -> Int {
        guard a.width == b.width, a.height == b.height, let p = try a.image().dataProvider?.data as Data?,
              let q = try b.image().dataProvider?.data as Data? else { return 255 }
        return p == q ? 0 : zip(p, q).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
    }
}

// The same steps for the same seed, on every Mac.
private struct StaleRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state &* 0x2545_F491_4F6C_DD1D
    }
}
