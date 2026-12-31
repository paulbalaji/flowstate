import CoreGraphics
import Foundation
@testable import Grain
import Metal

// Zig/stale.zig checks what the engine keeps for one open photo. The app keeps more around it: the masks it has read,
// the frame of the last drag, the photo's guide for limits, and the section, maps and pans of the original.
// After every random step this compares an app that has been open all along with one that has just started.
extension Checks {
    private struct Step {
        var photo = 0
        var groups = Set<EditGroup>()
        var exposure = 0.0
        var texture = 0.0
        var masks = 0
        // A slider is held. Limits on a mask are drawn from Fit until it is let go.
        var dragging = false
        var zoomed = true
        var rect = CGRect(x: 180, y: 120, width: 240, height: 160)
        // The filmstrip draws another photo meanwhile.
        var tile = false
        // Nothing moves for a moment, and the maps for the next drag get ready.
        var idle = false
    }

    static func staleChecks() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { print("SKIP no Metal device"); return }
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
            for i in stride(from: data.count - 768 * 512 * 2, to: data.count, by: 2) { data[i] = UInt8.random(in: 0...255, using: &random) }
            try data.write(to: url)
            photos.append(try await engine.ingest(url))
        }
        let jpeg = folder.appending(path: "three.jpg")
        try fixture(at: jpeg, stripes: true)
        photos.append(try await engine.ingest(jpeg))
        for i in photos.indices { photos[i].edits = Edits() }
        let long = ProcessInfo.processInfo.environment["FLOWSTATE_STALE"].flatMap(Int.init)
        let total = long.map { max(1, $0 / 10) } ?? 36
        let start = ContinuousClock.now
        var made = 0
        while made < total {
            let seed = UInt64((long == nil ? 1 : 1000) + made)
            let steps = staleSteps(seed, count: min(36, total - made), photos: photos.count)
            if let fault = try await replay(steps, photos: photos, folder: folder) {
                var fewer = Array(steps.prefix(fault.steps)), chunk = fewer.count / 2
                while chunk > 0 {
                    var first = 0
                    while first + chunk < fewer.count {
                        var attempt = fewer
                        attempt.removeSubrange(first..<first + chunk)
                        if let found = try await replay(attempt, photos: photos, folder: folder) { fewer = Array(attempt.prefix(found.steps)) } else { first += chunk }
                    }
                    chunk /= 2
                }
                for step in fewer { print("  ", step) }
                throw Failure("FAIL stale pixels: \(fault.what), up to \(fault.worst) of 255 apart. Seed \(seed), step \(fault.steps). The shortest way there is above")
            }
            made += steps.count
        }
        print("PASS \(made) random steps on three photos show no stale pixel, \(ContinuousClock.now - start)")
    }

    private static func staleSteps(_ seed: UInt64, count: Int, photos: Int) -> [Step] {
        var random = StaleRandom(seed: seed)
        // Too rare to wait for: a first tile beside a held slider, a limit let go, and maps and a pan with other edits.
        let there = CGRect(x: 220, y: 150, width: 240, height: 160)
        var steps = [
            Step(texture: 40, dragging: true, tile: true),
            Step(texture: 40, dragging: true, rect: there),
            Step(texture: 40, masks: 4, dragging: true),
            Step(texture: 40, masks: 4),
            Step(groups: [.highlights], dragging: true, idle: true),
            Step(groups: [.highlights], texture: 40, dragging: true, rect: there),
            Step(groups: [.highlights, .shadows], exposure: 0.7, rect: there),
            Step(groups: [.highlights, .shadows], rect: there),
            Step(photo: 1, groups: [.highlights, .shadows], dragging: true, rect: there),
            Step(groups: [.highlights, .shadows], dragging: true, rect: there)
        ]
        let groups = EditGroup.allCases.filter { ![.whiteBalance, .exposure, .texture, .masks].contains($0) }
        while steps.count < count {
            var step = steps[steps.count - 1]
            step.tile = Int.random(in: 0..<4, using: &random) == 0
            step.idle = Int.random(in: 0..<4, using: &random) == 0
            // Holding and letting go happen without any other change, too.
            let held = step.dragging
            step.dragging = Int.random(in: 0..<3, using: &random) > 0
            if held == step.dragging || Bool.random(using: &random) {
                switch Int.random(in: 0..<16, using: &random) {
                case 0, 1: step.photo = Int.random(in: 0..<photos, using: &random)
                case 2: step.zoomed.toggle()
                case 3, 11: step.rect.origin = CGPoint(x: Int.random(in: 0..<200, using: &random), y: Int.random(in: 0..<200, using: &random))
                case 4: // Undo.
                    let before = steps[max(0, steps.count - Int.random(in: 1...6, using: &random))]
                    (step.groups, step.exposure, step.texture, step.masks) = (before.groups, before.exposure, before.texture, before.masks)
                case 5: step.exposure = Double.random(in: -1.5...1.5, using: &random)
                case 6, 7: step.texture = Double(Int.random(in: -90...90, using: &random))
                case 8, 9, 10: step.masks = Int.random(in: 0..<7, using: &random)
                default: step.groups.formSymmetricDifference([groups.randomElement(using: &random)!])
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
        default: nil
        }
    }

    private static func replay(_ steps: [Step], photos: [Photo], folder: URL) async throws -> (what: String, worst: Int, steps: Int)? {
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
            var photo = photos[step.photo]
            photo.edits = try editFixture(step.groups)
            photo.edits.exposure = step.exposure
            if step.texture != 0 {
                if photo.edits.basic == nil { photo.edits.basic = BasicEdits() }
                photo.edits.basic?.texture = step.texture
            }
            photo.edits.masks = try masks(step.masks, on: photo)
            let fresh = try start()
            func fault(_ what: String, _ a: CanvasFrame?, _ b: CanvasFrame?, within: Int = 0) throws -> (what: String, worst: Int, steps: Int)? {
                guard let a, let b else { return a == nil && b == nil ? nil : (what + " is missing on one side", 255, index + 1) }
                let worst = try furthest(a, b)
                return worst > within ? (what, worst, index + 1) : nil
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
            if let found = try fault(step.dragging ? "Fit during a drag" : "Fit", fits[0], fits[1]) { return found }
            guard step.zoomed, let size = kept.engine.frame(photo)?.originalSize ?? Optional(CGSize(width: photo.width, height: photo.height)) else { continue }
            let bounds = await kept.nativeSize(photo) ?? size
            guard CGRect(origin: .zero, size: bounds).contains(step.rect) else { continue }
            let settled = try await fresh.detail(photo, rect: step.rect)
            if step.dragging, photo.isRaw {
                try await kept.prepareOriginal(photo, rect: step.rect)
                if step.idle { await kept.engine.prepareGuides(photo, rect: step.rect, scene: true) }
                // Nil falls back to Fit. A section and the maps round differently from the finished picture.
                if let live = try await kept.engine.dragDetail(photo, rect: step.rect, over: fits[0]) {
                    if let found = try fault("100% during a drag", live, settled, within: 2) { return found }
                    if step.tile { _ = try await kept.thumbnail(neighbour) }
                    let again = try await kept.engine.dragDetail(photo, rect: step.rect, over: fits[0])
                    if let found = try fault("100% during a drag beside another photo's tile", again, live) { return found }
                }
            } else if let found = try fault("100%", await kept.detail(photo, rect: step.rect, pan: true), settled) { return found }
        }
        return nil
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
